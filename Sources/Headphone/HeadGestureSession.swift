// Sony MDR v2, table 1, HEAD_GESTURE_TRAINING (0x10).
// Discrete actions only. Never feed these into the attitude estimator.
struct HeadGestureSession {
    enum Phase { case idle, waiting, listening, stopping, finished, uncertain }
    static let start: [UInt8] = [0xf4, 0x10, 0]
    static let finish: [UInt8] = [0xf4, 0x10, 1]
    private(set) var phase = Phase.idle
    private(set) var nods = 0
    private(set) var shakes = 0
    private(set) var lastAction = ""
    private(set) var entered = false
    private(set) var remaining = 0
    var busy: Bool { phase == .waiting || phase == .listening || phase == .stopping }

    var status: String {
        switch phase {
        case .idle: return "尚未测试"
        case .waiting: return "等待耳机回复，请尝试点头 · \(remaining) 秒"
        case .listening: return "请交替点头和摇头 · \(remaining) 秒"
        case .stopping: return "正在请求结束测试…"
        case .finished: return "耳机已退出测试模式"
        case .uncertain: return "未确认退出。如耳机操作异常，请将双耳放回充电盒后重新连接。"
        }
    }

    var report: String {
        "WF-1000XM5 · MDR 头部动作测试\n进入确认 · \(entered ? "有" : "无")\n点头 \(nods) 次 · 摇头 \(shakes) 次\n\(status)"
    }

    mutating func begin() {
        guard !busy else { return }
        self = Self()
        phase = .waiting
        remaining = 20
    }

    mutating func receive(_ bytes: [UInt8]) {
        guard busy else { return }
        if bytes.count == 4, bytes.starts(with: [0xf5, 0x10]), bytes[3] <= 1 {
            if bytes[2] == 1 {
                phase = .finished
            } else if bytes[2] == 0 {
                entered = true
                if phase != .stopping { phase = .listening }
            }
        } else if phase != .stopping, bytes.count == 3, bytes.starts(with: [0xf9, 0x10]) {
            switch bytes[2] {
            case 0: nods += 1; lastAction = "点头"
            case 1: shakes += 1; lastAction = "摇头"
            default: return
            }
            phase = .listening
        }
    }

    mutating func requestEnd() -> Bool {
        guard phase == .waiting || phase == .listening else { return false }
        phase = .stopping
        remaining = 4
        return true
    }

    mutating func disconnect() {
        if busy { phase = .uncertain }
    }

    /// True once when the caller should send FINISH, even if START went unconfirmed.
    mutating func tick() -> Bool {
        guard busy else { return false }
        remaining -= 1
        guard remaining == 0 else { return false }
        if phase == .stopping { disconnect(); return false }
        return requestEnd()
    }
}
