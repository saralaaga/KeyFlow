import Foundation
import IOKit.hid
import os

struct BatteryReading: Equatable, Sendable {
    /// 校准换算后的显示百分比（0–100）。
    let percent: Int
    let isCharging: Bool
    /// 厂商原始上报的电量字节（校准前），用于排查与校准。
    let rawPercent: Int
    /// 电压（毫伏）。已知协议没有暴露电压寄存器；此字段为校准数据
    /// 确认电压字节位置后启用显示的挂点，当前恒为 nil。
    let voltageMillivolts: Int?
    let source: Source

    enum Source: String, Sendable {
        /// 主动查询 0xB3/0x06 得到的 base-info 回包（主路径）。
        case baseInfo
        /// 固件主动推送的 0xE2 monitor 事件（兜底路径）。
        case monitorEvent
    }
}

enum BatteryReadError: LocalizedError {
    case noReceiver
    case open(IOReturn)
    case send(IOReturn)
    case timeout
    case snifferNotReady

    var errorDescription: String? {
        switch self {
        case .noReceiver: "未找到 JZ M5 2.4G 接收器。"
        case .open(let result): "打开电量接口失败：\(String(format: "0x%08X", result))。"
        case .send(let result): "发送电量查询失败：\(String(format: "0x%08X", result))。"
        case .timeout: "电量查询超时，请关闭网页驱动后重试。"
        case .snifferNotReady: "电量接口未就绪（需输入监控权限）。"
        }
    }
}

// MARK: - 校准曲线

/// 电量换算曲线：把厂商 report 里的原始电量字节换算为精确百分比。
///
/// 已知协议（wukong.jd.com 8k launcher 家族，参考 wukong-driver 逆向文档）里
/// 电量只有两个来源，都是厂商换算好的百分比字节：
/// - base-info 回包 payload[19]（低 7 位百分比，bit 7 充电）；
/// - 异步 monitor 事件 0xE2 的 payload[3]/payload[4]（状态/百分比）。
/// 协议未文档化电压寄存器。真机固件上报的百分比粒度（1% 还是 10% 档）
/// 需要用真机采样确认：电量查询会把原始字节以 hex 打进 os_log
/// （subsystem `app.keyflow`，category `battery`），拿到数据后把控制点写入
/// UserDefaults 即完成校准，无需改代码。
enum BatteryCalibration {
    /// 控制点，UserDefaults 键。格式 `[[raw, percent], ...]`，raw 升序，
    /// 例如量化为 10% 档时可用 `[[0,0],[20,18],[40,37],[60,58],[80,79],[100,100]]`
    /// 把档位映射到线性内插的精确百分比。默认恒等映射。
    static let pointsKey = "batteryCalibrationPoints"
    /// 校准日志开关，默认开启（true）。
    static let loggingKey = "batteryCalibrationLog"

    struct ControlPoint: Sendable {
        let raw: Double
        let percent: Double
    }

    static let identity: [ControlPoint] = [
        ControlPoint(raw: 0, percent: 0),
        ControlPoint(raw: 100, percent: 100)
    ]

    static func controlPoints() -> [ControlPoint] {
        guard let data = UserDefaults.standard.data(forKey: pointsKey),
              let raw = try? JSONDecoder().decode([[Double]].self, from: data) else { return identity }
        let points = raw.compactMap { pair -> ControlPoint? in
            guard pair.count == 2 else { return nil }
            return ControlPoint(raw: pair[0], percent: pair[1])
        }
        guard points.count >= 2 else { return identity }
        return points.sorted { $0.raw < $1.raw }
    }

    static var calibrationLogEnabled: Bool {
        UserDefaults.standard.object(forKey: loggingKey) as? Bool ?? true
    }

    /// 分段线性插值，输入输出都夹在 0…100。
    static func calibratedPercent(raw: Int) -> Int {
        let points = controlPoints()
        let x = min(max(Double(raw), 0), 100)
        guard let last = points.last, let first = points.first else { return min(max(raw, 0), 100) }
        if x <= first.raw { return clamped(first.percent) }
        if x >= last.raw { return clamped(last.percent) }
        for (a, b) in zip(points, points.dropFirst()) where x >= a.raw && x <= b.raw {
            let span = b.raw - a.raw
            let t = span > 0 ? (x - a.raw) / span : 0
            return clamped(a.percent + t * (b.percent - a.percent))
        }
        return clamped(x)
    }

    private static func clamped(_ value: Double) -> Int {
        Int(min(max(value, 0), 100).rounded())
    }
}

// MARK: - 校准日志

private let batteryLog = Logger(subsystem: "app.keyflow", category: "battery")

private func logBatteryLine(_ message: String) {
    guard BatteryCalibration.calibrationLogEnabled else { return }
    batteryLog.log("\(message, privacy: .public)")
}

private func hexString(_ bytes: [UInt8]) -> String {
    bytes.map { String(format: "%02x", $0) }.joined(separator: " ")
}

/// 把电量相关的 HID 原始报文以 hex 记入 os_log，供真机数据校准换算曲线。
private func logBatteryReport(reportID: UInt32, payload: [UInt8]) {
    logBatteryLine("in report=0x\(String(format: "%02X", reportID)) len=\(payload.count) data=\(hexString(payload))")
}

private func logBatteryReading(_ reading: BatteryReading) {
    logBatteryLine("parsed source=\(reading.source.rawValue) rawPercent=\(reading.rawPercent) percent=\(reading.percent) charging=\(reading.isCharging)")
}

// MARK: - 协议查询

enum JZM5BatteryProtocol {
    /// 官方 launcher 在 2.4G 模式下对每条命令重试 3 次、每次超时 1 秒，
    /// 这里对电量查询采用同样的节奏。
    private static let attempts = 3
    private static let attemptTimeout: TimeInterval = 1

    /// 诊断版：不再自开设备（避免与嗅探器争用接口），统一走 VendorSniffer
    /// 的常驻句柄发送；每次刷新先发一条 B5/02 版本 canary（短通道应答探针），
    /// 再交替用布局 A/B 发 B3/06，用于区分哪一种写法被接收器应答。
    /// 读取改为轮询嗅探状态里「本轮开始之后」新存入的读数。
    static func readBattery() throws -> BatteryReading {
        guard let state = VendorSniffer.state else {
            throw BatteryReadError.snifferNotReady
        }
        let start = Date()
        let startCount = state.reportCount()

        // canary：B5/02 版本查询（正确格式：report id B5 + payload [02, ...]）。
        let canary = VendorSniffer.send(reportID: 0xB5, payload: [0x02] + [UInt8](repeating: 0, count: 62), includeIDInBuffer: false)
        logBatteryLine("canary B5/02 setReport=0x\(String(format: "%08X", canary))")

        var sentAttempts = 0
        let deadline = Date().addingTimeInterval(attemptTimeout * Double(attempts) + 0.8)
        while Date() < deadline {
            if let reading = state.latestReading(after: start) { return reading }
            if sentAttempts < attempts, sentAttempts == 0 || Date().timeIntervalSince(start) > Double(sentAttempts) * (attemptTimeout + 0.1) {
                sentAttempts += 1
                // 布局 A（奇数次）：缓冲区带 report id（64B）；布局 B（偶数次）：不带（63B）。
                let useA = sentAttempts % 2 == 1
                var payload = [UInt8](repeating: 0, count: 63)
                payload[0] = 0x06
                let result = VendorSniffer.send(reportID: 0xB3, payload: payload, includeIDInBuffer: useA)
                logBatteryLine("attempt \(sentAttempts)/\(attempts) layout=\(useA ? "A(buffer首字节=report id)" : "B(不带id)") setReport=0x\(String(format: "%08X", result))")
            }
            Thread.sleep(forTimeInterval: 0.05)
        }
        if let reading = state.latestReading(after: start) { return reading }
        logBatteryLine("timeout after \(sentAttempts) attempt(s); reports since start=\(state.reportCount() - startCount)")
        throw BatteryReadError.timeout
    }
}

private func makeReading(raw: Int, charging: Bool, source: BatteryReading.Source) -> BatteryReading {
    let clampedRaw = min(max(raw, 0), 100)
    return BatteryReading(
        percent: BatteryCalibration.calibratedPercent(raw: clampedRaw),
        isCharging: charging,
        rawPercent: clampedRaw,
        voltageMillivolts: nil,
        source: source
    )
}

// MARK: - 界面状态

@MainActor
final class BatteryMonitor: ObservableObject {
    @Published private(set) var reading: BatteryReading?
    @Published private(set) var lastUpdated: Date?
    @Published private(set) var lastError: String?
    @Published private(set) var isRefreshing = false

    private var timer: Timer?
    private var lastPoke = Date.distantPast

    var menuTitle: String {
        guard let reading else { return "鼠标电量：--" }
        var title = "鼠标电量：\(reading.percent)%"
        if reading.isCharging { title += " · 充电中" }
        if let millivolts = reading.voltageMillivolts {
            title += " · \(String(format: "%.2f", Double(millivolts) / 1000))V"
        }
        return title
    }

    var menuDetail: String {
        var parts: [String] = []
        if let lastUpdated { parts.append("更新于 \(lastUpdated.formatted(date: .omitted, time: .shortened))") }
        if let reading, reading.rawPercent != reading.percent {
            parts.append("原始 \(reading.rawPercent)% → 显示 \(reading.percent)%")
        } else if let reading, let millivolts = reading.voltageMillivolts {
            parts.append("电压 \(String(format: "%.2f", Double(millivolts) / 1000))V")
        }
        if let lastError { parts.append(lastError) }
        return parts.isEmpty ? "JZ M5 2.4G 电量" : parts.joined(separator: " · ")
    }

    func start() {
        VendorSniffer.start()
        refresh()
        DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [weak self] in
            guard let self, self.reading == nil else { return }
            self.refresh()
        }
        timer = Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.refresh() }
        }
    }

    /// 鼠标有输入时触发：无线链路必然唤醒，立即补一次电量查询。
    func poke() {
        guard reading == nil || Date().timeIntervalSince(lastPoke) > 8 else { return }
        lastPoke = Date()
        refresh()
    }

    func refresh() {
        guard !isRefreshing else { return }
        isRefreshing = true
        Task {
            let result = await Task.detached {
                Result { try JZM5BatteryProtocol.readBattery() }
            }.value
            if case .failure = result, let sniffed = VendorSniffer.latestReading() {
                self.apply(.success(sniffed))
                return
            }
            self.apply(result)
        }
    }

    private func apply(_ result: Result<BatteryReading, Error>) {
        switch result {
        case .success(let reading):
            self.reading = reading
            lastUpdated = Date()
            lastError = nil
        case .failure(let error):
            if case BatteryReadError.noReceiver = error {
                reading = nil
                lastUpdated = nil
            }
            lastError = error.localizedDescription
        }
        isRefreshing = false
    }
}

// MARK: - 常驻厂商接口嗅探（真机诊断 + 0xE2 兜底数据源）

private func hidNum(_ device: IOHIDDevice, _ key: String) -> Int? {
    IOHIDDeviceGetProperty(device, key as CFString) as? Int
}

fileprivate final class VendorSniffState {
    let buffer: UnsafeMutablePointer<UInt8>
    private let lock = NSLock()
    private var _latest: BatteryReading?
    private var _latestAt: Date?
    private var _reportCount = 0

    init() {
        buffer = UnsafeMutablePointer<UInt8>.allocate(capacity: 256)
        buffer.initialize(repeating: 0, count: 256)
    }
    deinit {
        buffer.deinitialize(count: 256)
        buffer.deallocate()
    }
    /// 记录收到的任意输入报文（计数用，诊断日志里看通道是否活跃）。回调线程调用。
    func bumpReport() {
        lock.lock(); _reportCount += 1; lock.unlock()
    }
    func reportCount() -> Int {
        lock.lock(); defer { lock.unlock() }; return _reportCount
    }
    /// 存入新读数（0xff 占位读数在回调里已过滤，不会到这里）。
    func store(_ reading: BatteryReading) {
        lock.lock(); _latest = reading; _latestAt = Date(); lock.unlock()
    }
    /// 返回 after 之后存入的读数（本轮刷新的新鲜读数）。
    func latestReading(after: Date) -> BatteryReading? {
        lock.lock(); defer { lock.unlock() }
        guard let at = _latestAt, at > after else { return nil }
        return _latest
    }
    func latest() -> BatteryReading? {
        lock.lock(); defer { lock.unlock() }; return _latest
    }
}

nonisolated(unsafe) private var vendorSniffState: VendorSniffState?
nonisolated(unsafe) private var vendorSniffDevice: IOHIDDevice?

private let vendorSniffCallback: IOHIDReportCallback = { context, _, _, _, reportID, report, length in
    guard length > 0, let context else { return }
    let state = Unmanaged<VendorSniffState>.fromOpaque(context).takeUnretainedValue()
    state.bumpReport()
    var payload = Array(UnsafeBufferPointer(start: report, count: length))
    if payload.first == UInt8(truncatingIfNeeded: reportID) { payload.removeFirst() }
    logBatteryReport(reportID: reportID, payload: payload)
    guard let command = payload.first else { return }
    switch command {
    case 0x06:
        // base-info：payload[19] 低 7 位百分比，bit 7 充电。0xff 为空占位，丢弃。
        guard payload.count > 19, payload[19] != 0xFF else {
            logBatteryLine("placeholder 0x06 report (battery byte 0xff), ignored")
            return
        }
        let reading = makeReading(raw: Int(payload[19] & 0x7F), charging: payload[19] & 0x80 != 0, source: .baseInfo)
        state.store(reading)
        logBatteryReading(reading)
    case 0xE2:
        // monitor base 事件：payload[3] 电源状态，payload[4] 百分比。
        // 拔插后链路建立推送的 0xE2 事件电量字段为 0xff 空占位（曾显示为假 100%），丢弃。
        guard payload.count > 4, payload[4] != 0xFF, payload[3] != 0xFF else {
            logBatteryLine("placeholder 0xE2 event (fields 0xff), ignored")
            return
        }
        let reading = makeReading(raw: Int(payload[4]), charging: payload[3] != 0, source: .monitorEvent)
        state.store(reading)
        logBatteryReading(reading)
    default:
        break
    }
}

enum VendorSniffer {
    /// 在独立线程上打开 0x8C 厂商接口并常驻监听输入报告，全程 hex 记入 os_log。
    static func start() {
        Thread.detachNewThread {
            let manager = IOHIDManagerCreate(kCFAllocatorDefault, IOOptionBits(kIOHIDOptionsTypeNone))
            IOHIDManagerSetDeviceMatching(manager, [kIOHIDVendorIDKey: 0x362D, kIOHIDProductIDKey: 0xD107] as CFDictionary)
            let managerResult = IOHIDManagerOpen(manager, IOOptionBits(kIOHIDOptionsTypeNone))
            guard managerResult == kIOReturnSuccess else {
                logBatteryLine("sniffer manager open failed 0x\(String(format: "%08X", managerResult))")
                return
            }
            let devices = (IOHIDManagerCopyDevices(manager) as? Set<IOHIDDevice>) ?? []
            guard let receiver = devices.first(where: {
                hidNum($0, kIOHIDPrimaryUsagePageKey) == 0x008C &&
                hidNum($0, kIOHIDPrimaryUsageKey) == 0x0001
            }) else {
                let summary = devices.map {
                    "u\(hidNum($0, kIOHIDPrimaryUsagePageKey) ?? 0)/\(hidNum($0, kIOHIDPrimaryUsageKey) ?? 0)"
                }.joined(separator: ",")
                logBatteryLine("sniffer: no 0x8C/1 interface; devices=\(devices.count) [\(summary)]")
                return
            }
            let openResult = IOHIDDeviceOpen(receiver, IOOptionBits(kIOHIDOptionsTypeNone))
            guard openResult == kIOReturnSuccess else {
                logBatteryLine("sniffer device open failed 0x\(String(format: "%08X", openResult)) (Input Monitoring 权限未授予?)")
                return
            }
            let state = VendorSniffState()
            vendorSniffState = state
            vendorSniffDevice = receiver
            let retained = Unmanaged.passRetained(state)
            IOHIDDeviceRegisterInputReportCallback(receiver, state.buffer, 256, vendorSniffCallback, retained.toOpaque())
            IOHIDDeviceScheduleWithRunLoop(receiver, CFRunLoopGetCurrent(), CFRunLoopMode.defaultMode.rawValue)
            logBatteryLine("sniffer attached on 0x8C interface, listening for vendor reports")
            RunLoop.current.run()
        }
    }

    fileprivate static var state: VendorSniffState? { vendorSniffState }

    fileprivate static var deviceRef: IOHIDDevice? { vendorSniffDevice }

    /// 通过嗅探器常驻句柄发送输出报告。includeIDInBuffer=true 时缓冲区首字节补 report id
    /// （布局 A，旧实现写法）；false 时纯 payload（布局 B，hidapi/macOS 语义）。
    /// 注意：IOHIDDeviceSetReport 的 report id 走参数（CFIndex/Int），两种布局都传同一 id。
    @discardableResult
    static func send(reportID: Int, payload: [UInt8], includeIDInBuffer: Bool) -> IOReturn {
        guard let device = vendorSniffDevice else { return kIOReturnNotFound }
        var buffer = payload
        if includeIDInBuffer { buffer.insert(UInt8(reportID), at: 0) }
        return buffer.withUnsafeBytes {
            IOHIDDeviceSetReport(device, kIOHIDReportTypeOutput, CFIndex(reportID), $0.baseAddress!, buffer.count)
        }
    }

    static func latestReading() -> BatteryReading? { vendorSniffState?.latest() }
}
