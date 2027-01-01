/// MDR v2 表一。功能码与命令字分属不同命名空间。
/// 这里只读取 GATT 和 SAR 优化状态，不启动校准，也不把设置响应当作运动帧。
struct MDRMotionAudit {
    private let functions: Set<UInt8>
    private(set) var available: Bool?
    private(set) var enabled: Bool?
    private(set) var optimizationAvailable: Bool?
    private(set) var optimized: Bool?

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
        return list
    }

    mutating func receive(_ payload: [UInt8]) {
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
        rows.append("以上为耳机功能与设置，连续姿态以实际帧数为准。")
        return rows.joined(separator: "\n")
    }
}
