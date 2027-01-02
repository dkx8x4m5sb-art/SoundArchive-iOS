/// MDR v2 表一。功能码与命令字分属不同命名空间。
/// 这里只读取 GATT 和 SAR 优化状态，不启动校准，也不把设置响应当作运动帧。
struct MDRMotionAudit {
    private let functions: Set<UInt8>
    private(set) var available: Bool?
    private(set) var enabled: Bool?
    private(set) var optimizationAvailable: Bool?
    private(set) var optimized: Bool?
    private(set) var sarServices: [UInt8]?

    init(functions: Set<UInt8>) { self.functions = functions }

    private var calibration: UInt8? {
        if functions.contains(0xB6) { return 0x21 }
        if functions.contains(0xB3) { return 0x20 }
        return nil
    }

    var queries: [[UInt8]] {
        var list: [[UInt8]] = []
        if functions.contains(0xB2) { list += [[0xB2, 0x10], [0xB6, 0x10]] }
        if let calibration { list.append([0xB2, calibration]) }
        if functions.contains(0xB0) { list.append([0xB0, 0x00]) }
        return list
    }

    mutating func receive(_ payload: [UInt8]) {
        if payload.count >= 3, payload[0] == 0xB1, payload[1] == 0, functions.contains(0xB0) {
            guard payload.count == 3 + Int(payload[2]) else { return }
            sarServices = Array(payload.dropFirst(3))
            return
        }
        guard payload.count >= 3, payload[2] <= 1 else { return }
        let status = payload[0] == 0xB3 || payload[0] == 0xB5
        if payload[1] == 0x10, functions.contains(0xB2), payload.count == 3 {
            if status { available = payload[2] == 0 }
            if payload[0] == 0xB7 || payload[0] == 0xB9 { enabled = payload[2] == 0 }
        } else if status, let calibration, payload[1] == calibration,
                  payload.count == 4, payload[3] <= 1 {
            optimizationAvailable = payload[2] == 0
            optimized = payload[3] == 1
        }
    }

    var summary: String {
        var rows: [String] = []
        if functions.contains(0xB5) { rows.append("MDR 头追 · 罗盘与加速度计型（B5）") }
        else if functions.contains(0xB7) { rows.append("MDR 头追 · 加速度计型（B7）") }
        else { rows.append("MDR 未声明 B5 或 B7 头追能力") }
        if functions.contains(0xB2) {
            let setting = enabled.map { $0 ? "开" : "关" } ?? "未回复"
            let state = available.map { $0 ? "可用" : "不可用" } ?? "未回复"
            rows.append("Sony GATT · 开关 " + setting + " · 状态 " + state)
        }
        if calibration != nil {
            let state = optimizationAvailable.map { $0 ? "可用" : "不可用" } ?? "未回复"
            let value = optimized.map { $0 ? "已优化" : "未优化" } ?? "未知"
            rows.append("SAR 传感器优化 · " + state + " · " + value)
        }
        if functions.contains(0xB0) {
            if let sarServices {
                let names = sarServices.map { code in
                    switch code {
                    case 0: "LOCA_APP"
                    case 1: "SSCP"
                    default: "其他（\(code)）"
                    }
                }
                rows.append("SAR 服务 · " + (names.isEmpty ? "无" : names.joined(separator: "、")))
            } else { rows.append("SAR 服务 · 未回复") }
        }
        rows.append("以上为耳机功能与设置，连续姿态以实际帧数为准。")
        return rows.joined(separator: "\n")
    }
}

/// 用户确认后才允许一次设置请求。ACK 只表示传输成功，最终状态必须由参数回读确认。
struct SonyGATTControl {
    private(set) var available: Bool?
    private(set) var enabled: Bool?
    private(set) var pending: Bool?
    private(set) var sent = false
    private(set) var message = ""

    private(set) var reading = false
    private(set) var replies = [Bool]()
    private var waitingForParameter = false
    private var confirmedTarget: Bool?
    private(set) var needsHelp = false
    var busy: Bool { reading || pending != nil }
    var canChange: Bool { available == true && enabled != nil && !busy }

    mutating func startReading() {
        guard !busy else { return }
        self = SonyGATTControl()
        reading = true
        message = "正在通过耳机控制通道读取…"
    }

    mutating func receive(_ payload: [UInt8]) {
        guard payload.count == 3, payload[1] == 0x10, payload[2] <= 1 else { return }
        let value = payload[2] == 0
        switch payload[0] {
        case 0xB3, 0xB5:
            available = value
        case 0xB7, 0xB9:
            enabled = value
            if let target = pending, sent {
                guard payload[0] == 0xB7, waitingForParameter else { return }
                waitingForParameter = false
                replies.append(value)
                if replies.count >= 2 && replies.suffix(2).allSatisfy({ $0 == target }) {
                    confirmedTarget = target
                    message = target ? "已连续确认 GATT 开启。" : "已连续确认 GATT 关闭。"
                    pending = nil
                    sent = false
                } else {
                    message = "第 \(replies.count) 次回读为\(value ? "开" : "关")，正在复核…"
                }
            } else if let confirmedTarget, confirmedTarget != value {
                self.confirmedTarget = nil
                needsHelp = value
                message = value ? "耳机又报告 GATT 开启，请检查服务链接设置。" : "耳机已报告 GATT 关闭。"
            } else if needsHelp && !value {
                needsHelp = false
                message = "耳机当前报告 GATT 关闭。"
            }
        default: return
        }
        if reading, let available, enabled != nil {
            reading = false
            message = available ? "" : "耳机当前不允许更改 GATT。"
        }
    }

    mutating func request(_ target: Bool) -> [UInt8]? {
        guard canChange, enabled != target else { return nil }
        pending = target
        replies.removeAll()
        confirmedTarget = nil
        needsHelp = false
        waitingForParameter = false
        message = "等待耳机回读…"
        return [0xB8, 0x10, target ? 0 : 1]
    }

    mutating func beginWrite(_ payload: [UInt8]) -> Bool {
        guard let pending, !sent, available == true, enabled != pending,
              payload == [0xB8, 0x10, pending ? 0 : 1] else { return false }
        sent = true
        return true
    }

    // 在读取请求真正出队时开启接收窗口，通知和重复响应不计入确认。
    mutating func beginReadback() {
        if pending != nil && sent { waitingForParameter = true }
    }

    mutating func expire() {
        guard busy else { return }
        let target = pending
        reading = false
        pending = nil
        sent = false
        waitingForParameter = false
        if let target, let last = replies.last, last != target, enabled == last {
            needsHelp = !target
            message = target ? "耳机仍报告关闭，未确认开启。" : "耳机仍报告开启，未确认关闭。请检查 Sony 服务链接。"
        } else {
            enabled = nil
            message = "未获得稳定的 GATT 回读，请重新读取状态。"
        }
    }
}

struct ServiceComparison {
    private var previous: Set<String> = []
    private var output = ""

    mutating func compare(route: String, services: [String]) -> String {
        guard !route.isEmpty, !services.isEmpty else { return "" }
        let current = Set(services)
        defer { previous = current; output = route }
        guard route == output else { return "" }
        let added = current.subtracting(previous).sorted()
        let removed = previous.subtracting(current).sorted()
        var lines = [String]()
        if !added.isEmpty { lines.append("新增服务 · " + added.joined(separator: "、")) }
        if !removed.isEmpty { lines.append("消失服务 · " + removed.joined(separator: "、")) }
        return lines.isEmpty ? "与上次相比，公开服务未变化。" : lines.joined(separator: "\n")
    }
}
