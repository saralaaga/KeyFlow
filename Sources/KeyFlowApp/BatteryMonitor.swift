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

    var errorDescription: String? {
        switch self {
        case .noReceiver: "未找到 JZ M5 2.4G 接收器。"
        case .open(let result): "打开电量接口失败：\(String(format: "0x%08X", result))。"
        case .send(let result): "发送电量查询失败：\(String(format: "0x%08X", result))。"
        case .timeout: "电量查询超时，请关闭网页驱动后重试。"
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

    static func readBattery() throws -> BatteryReading {
        let manager = IOHIDManagerCreate(kCFAllocatorDefault, IOOptionBits(kIOHIDOptionsTypeNone))
        IOHIDManagerSetDeviceMatching(manager, [
            kIOHIDVendorIDKey: 0x362D,
            kIOHIDProductIDKey: 0xD107
        ] as CFDictionary)
        let managerResult = IOHIDManagerOpen(manager, IOOptionBits(kIOHIDOptionsTypeNone))
        guard managerResult == kIOReturnSuccess else { throw BatteryReadError.open(managerResult) }
        defer { IOHIDManagerClose(manager, IOOptionBits(kIOHIDOptionsTypeNone)) }

        guard let devices = IOHIDManagerCopyDevices(manager) as? Set<IOHIDDevice>,
              let receiver = devices.first(where: {
                  hidNumber($0, kIOHIDPrimaryUsagePageKey) == 0x008C &&
                  hidNumber($0, kIOHIDPrimaryUsageKey) == 0x0001
              }) else { throw BatteryReadError.noReceiver }
        let openResult = IOHIDDeviceOpen(receiver, IOOptionBits(kIOHIDOptionsTypeNone))
        guard openResult == kIOReturnSuccess else { throw BatteryReadError.open(openResult) }
        defer { IOHIDDeviceClose(receiver, IOOptionBits(kIOHIDOptionsTypeNone)) }

        let state = BatteryQueryState()
        let retained = Unmanaged.passRetained(state)
        defer { retained.release() }
        IOHIDDeviceRegisterInputReportCallback(receiver, state.buffer, 256, batteryInputCallback, retained.toOpaque())
        IOHIDDeviceScheduleWithRunLoop(receiver, CFRunLoopGetCurrent(), CFRunLoopMode.defaultMode.rawValue)
        defer { IOHIDDeviceUnscheduleFromRunLoop(receiver, CFRunLoopGetCurrent(), CFRunLoopMode.defaultMode.rawValue) }

        // 首次发送失败按错误上报；后续重试失败只记日志，继续等回包。
        let firstSend = sendQuery(receiver)
        guard firstSend == kIOReturnSuccess else { throw BatteryReadError.send(firstSend) }
        var sentAttempts = 1
        var nextRetry = Date().addingTimeInterval(attemptTimeout)
        let deadline = Date().addingTimeInterval(attemptTimeout * Double(attempts))

        while state.reading == nil && Date() < deadline {
            RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.05))
            if state.reading == nil, sentAttempts < attempts, Date() >= nextRetry {
                sentAttempts += 1
                nextRetry = Date().addingTimeInterval(attemptTimeout)
                if sendQuery(receiver) != kIOReturnSuccess {
                    logBatteryLine("retry #\(sentAttempts) send failed")
                }
            }
        }
        guard let reading = state.reading else {
            logBatteryLine("timeout after \(sentAttempts) attempt(s); sawReport=\(state.sawReport)")
            throw BatteryReadError.timeout
        }
        return reading
    }

    @discardableResult
    private static func sendQuery(_ receiver: IOHIDDevice) -> IOReturn {
        var request = [UInt8](repeating: 0, count: 64)
        request[0] = 0xB3
        request[1] = 0x06
        let result = request.withUnsafeBytes {
            IOHIDDeviceSetReport(receiver, kIOHIDReportTypeOutput, 0xB3, $0.baseAddress!, request.count)
        }
        if result == kIOReturnSuccess {
            logBatteryLine("query sent B3/06 (base-info)")
        }
        return result
    }

    private static func hidNumber(_ device: IOHIDDevice, _ key: String) -> Int? {
        IOHIDDeviceGetProperty(device, key as CFString) as? Int
    }
}

private final class BatteryQueryState {
    let buffer = UnsafeMutablePointer<UInt8>.allocate(capacity: 256)
    var reading: BatteryReading?
    var sawReport = false

    init() { buffer.initialize(repeating: 0, count: 256) }
    deinit { buffer.deinitialize(count: 256); buffer.deallocate() }
}

private let batteryInputCallback: IOHIDReportCallback = { context, _, _, _, reportID, report, length in
    guard length > 0, let context else { return }
    let state = Unmanaged<BatteryQueryState>.fromOpaque(context).takeUnretainedValue()
    state.sawReport = true
    var payload = Array(UnsafeBufferPointer(start: report, count: length))
    // macOS 回调可能把 Report ID 也放在缓冲区第 0 字节（WebHID 则不带）。
    if payload.first == UInt8(truncatingIfNeeded: reportID) { payload.removeFirst() }
    logBatteryReport(reportID: reportID, payload: payload)
    guard let command = payload.first else { return }
    switch command {
    case 0x06:
        // base-info：payload[19] 低 7 位百分比，bit 7 充电（主路径）。
        guard payload.count > 19 else { return }
        let reading = makeReading(
            raw: Int(payload[19] & 0x7F),
            charging: payload[19] & 0x80 != 0,
            source: .baseInfo
        )
        state.reading = reading
        logBatteryReading(reading)
    case 0xE2:
        // monitor base 事件：payload[3] 电源状态，payload[4] 百分比（兜底路径）。
        guard payload.count > 4, state.reading?.source != .baseInfo else { return }
        let reading = makeReading(
            raw: Int(payload[4]),
            charging: payload[3] != 0,
            source: .monitorEvent
        )
        state.reading = reading
        logBatteryReading(reading)
    default:
        break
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
        refresh()
        DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [weak self] in
            guard let self, self.reading == nil else { return }
            self.refresh()
        }
        timer = Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.refresh() }
        }
    }

    func refresh() {
        guard !isRefreshing else { return }
        isRefreshing = true
        Task {
            let result = await Task.detached {
                Result { try JZM5BatteryProtocol.readBattery() }
            }.value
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
