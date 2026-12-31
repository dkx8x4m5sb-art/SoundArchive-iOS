/// WF-1000XM5 的 6 个值按 Clear Bass、400 Hz、1 kHz、2.5 kHz、6.3 kHz、16 kHz 排列。
/// 用户看到的是有正负号的档位。设备线上使用 0...20，中点为 10。
struct EqualizerCurve: Equatable, Sendable {
    static let labels = ["重低音", "400 Hz", "1 kHz", "2.5 kHz", "6.3 kHz", "16 kHz"]
    static let groups = ["低音", "中音", "高音"]
    static let range = -10...10
    static let flat = EqualizerCurve()
    private(set) var gains = Array(repeating: 0, count: 6)

    init() {}

    init?(steps: [UInt8]) {
        guard steps.count == 6, steps.allSatisfy({ $0 <= 20 }) else { return nil }
        gains = steps.map { Int($0) - 10 }
    }

    var steps: [UInt8] { gains.map { UInt8($0 + 10) } }

    mutating func setBand(_ index: Int, to value: Int) {
        guard gains.indices.contains(index) else { return }
        gains[index] = max(-10, min(10, value))
    }

    func group(_ index: Int) -> Int {
        guard Self.groups.indices.contains(index) else { return 0 }
        return Int((Double(gains[index * 2] + gains[index * 2 + 1]) / 2).rounded())
    }

    /// 简易调音将同组两个频段设为相同档位，不改变其他组的精调。
    mutating func setGroup(_ index: Int, to value: Int) {
        guard Self.groups.indices.contains(index) else { return }
        setBand(index * 2, to: value)
        setBand(index * 2 + 1, to: value)
    }
}

extension MDRMessage {
    static func setCustomEqualizer(_ curve: EqualizerCurve) -> [UInt8] {
        [0x58, 0x00, 0xA0, 0x06] + curve.steps
    }
}
