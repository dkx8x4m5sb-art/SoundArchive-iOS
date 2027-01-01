import Foundation
import AVFAudio
import Accelerate

enum ListeningRoom: String, CaseIterable, Sendable {
    case studio = "录音棚", hall = "音乐厅", live = "演唱会", cinema = "私人影院"
    var preset: (width: Double, wet: Float, decay: Float, dampingHz: Float) {
        switch self {
        case .studio: (65, 0.20, 0.30, 8100)
        case .hall: (125, 0.76, 1.65, 5300)
        case .live: (160, 0.58, 1.08, 6900)
        case .cinema: (105, 0.42, 0.62, 4400)
        }
    }
}

/// 角度以百分之一度存入单次原子更新的低 32 位，左右与前后交界均保持连续。
struct EarDirection: Equatable, Sendable {
    let bits: UInt32
    init(bits: UInt32) { self.bits = bits }
    init(_ point: AVAudio3DPoint) {
        let yaw = atan2f(point.x, -point.z) * 180 / .pi
        let pitch = asinf(min(1, max(-1, point.y))) * 180 / .pi
        let a = UInt32((min(180, max(-180, yaw)) * 100).rounded() + 18000)
        let e = UInt32((min(90, max(-40, pitch)) * 100).rounded() + 4000)
        bits = (e == 13000 ? 18000 : a) | (e << 16)
    }

    var horizontal: Float { Float(Int(min(36000, bits & 65535)) - 18000) / 100 }
    var row: Float { Float(min(13000, bits >> 16)) / 1000 }
}

/// 不在音频线程上分配或释放工作区。
final class FloatBlock {
    let p: UnsafeMutablePointer<Float>
    let count: Int

    init(_ count: Int) {
        self.count = count
        p = .allocate(capacity: count)
        p.initialize(repeating: 0, count: count)
    }
    func clear() { p.update(repeating: 0, count: count) }
    deinit { p.deinitialize(count: count); p.deallocate() }
}

/// MIT KEMAR，Gardner 与 Martin（1994）。核与双耳时差分开插值，避免相邻方向相消。
final class KEMAR: Sendable {
    let rate: Double
    let taps: Int
    let table: [Float]
    private let delays: [Float]
    private let delayCenter: Int
    private let fractions: [Float]
    private static let radius = 6
    private static let phases = 256
    static let block = 512
    var length: Int { taps + 2 * delayCenter + 2 }
    var referenceDelay: Int { delayCenter + Int((8 * rate / 44100).rounded()) }

    static func direction(_ point: AVAudio3DPoint) -> Int {
        let d = EarDirection(point)
        let column = Int((abs(d.horizontal) / 5).rounded())
        return (Int(d.row.rounded()) * 37 + column) * 2 + (d.horizontal < 0 ? 1 : 0)
    }

    convenience init(rate: Double) throws {
        guard let url = Bundle.main.url(forResource: "KEMAR", withExtension: "bin"),
              let data = try? Data(contentsOf: url) else { throw LabError.playback }
        try self.init(rate: rate, data: data)
    }

    init(rate: Double, data: Data) throws {
        let cells = 14 * 37
        let order = 128
        guard (8000...96000).contains(rate),
              data.count == 8 + cells * (order * 2 + 1) * 2,
              data.prefix(8).elementsEqual("SAHRIR02".utf8) else { throw LabError.playback }
        self.rate = rate
        let ratio = rate / 44100
        let n = Int(ceil(Double(order) * ratio))
        taps = n
        delayCenter = Int(ceil(rate * 0.0005)) + Self.radius
        let encoded = data.withUnsafeBytes { bytes in
            (0..<(cells * (order * 2 + 1))).map { bytes.loadUnaligned(fromByteOffset: 8 + 2 * $0, as: Int16.self) }
        }
        let source = encoded.prefix(cells * 2 * order).map { Float(Int16(littleEndian: $0)) / 16384 }
        let residuals = encoded.suffix(cells).map { Float(Int16(littleEndian: $0)) / 256 }
        guard residuals.allSatisfy({ abs($0) <= 36 }) else { throw LabError.playback }
        delays = residuals.map { $0 * Float(ratio) * 0.5 }
        table = rate == 44100 ? source : Self.resample(source, size: n, ratio: ratio)
        var polyphase = [Float]()
        for phase in 0...Self.phases {
            let fraction = Double(phase) / Double(Self.phases)
            let values = (-Self.radius...Self.radius).map { i in
                Self.windowedSinc(Double(i) - fraction, radius: Double(Self.radius))
            }
            let norm = values.reduce(0, +)
            polyphase.append(contentsOf: values.map { Float($0 / norm) })
        }
        fractions = polyphase
    }

    private static func windowedSinc(_ x: Double, radius: Double) -> Double {
        if abs(x) < 1e-9 { return 1 }
        if abs(x) >= radius { return 0 }
        let a = x * Double.pi
        return sin(a) / a * (0.5 + 0.5 * cos(a / radius))
    }

    /// 按时间重采样脉冲响应，每个输入抽头的分配系数和为一，保持直流增益。
    private static func resample(_ source: [Float], size: Int, ratio: Double) -> [Float] {
        let stride = max(1, ratio)
        let pairs = source.count / 128
        var result = [Float](repeating: 0, count: pairs * size)
        for i in 0..<128 {
            let center = Double(i) * ratio
            let begin = max(0, Int(floor(center - 10 * stride)))
            let end = min(size, Int(ceil(center + 10 * stride)) + 1)
            let weights = (begin..<end).map { windowedSinc((Double($0) - center) / stride, radius: 10) }
            let norm = weights.reduce(0, +)
            guard abs(norm) > 1e-8 else { continue }
            for (j, value) in weights.enumerated() {
                let w = Float(value / norm)
                for k in 0..<pairs { result[k * size + begin + j] += source[k * 128 + i] * w }
            }
        }
        return result
    }

    /// 仅在方向或双耳时差比例发生改变时，重建两耳 FIR。每个核使用双线性插值。
    func fill(_ direction: EarDirection, scale: Float, into kernels: UnsafeMutablePointer<Float>,
              scratch: UnsafeMutablePointer<Float>) {
        let x = abs(direction.horizontal) / 5
        let y = direction.row
        let col = min(35, Int(x)), row = min(12, Int(y))
        let u = x - Float(col), v = y - Float(row)
        let a = row * 37 + col, b = a + 1, c = a + 37, d = c + 1
        let wa = (1-u)*(1-v), wb = u*(1-v), wc = (1-u)*v, wd = u*v
        let offset = delays[a]*wa + delays[b]*wb + delays[c]*wc + delays[d]*wd
        let halfDelay = offset * min(1.18, max(0.82, scale))
        let count = length
        kernels.update(repeating: 0, count: count * 2)
        for ear in 0...1 {
            let side = direction.horizontal < 0 ? 1 - ear : ear
            let start = Int(side) * taps
            let aa = a * 2 * taps + start, bb = b * 2 * taps + start
            let cc = c * 2 * taps + start, dd = d * 2 * taps + start
            for i in 0..<taps {
                let upper = table[aa+i]*wa + table[bb+i]*wb
                let lower = table[cc+i]*wc + table[dd+i]*wd
                scratch[i] = upper + lower
            }
            let delay = Float(delayCenter) + (side == 0 ? halfDelay : -halfDelay)
            let k = Int(delay)
            let phase = Int(((delay - Float(k)) * Float(Self.phases)).rounded())
            let radius = Self.radius
            let dest = kernels + ear * count + k - radius
            let pos = phase * (2 * radius + 1)
            for j in 0...(2 * radius) {
                let w = fractions[pos + j]
                if abs(w) < 0.000001 { continue }
                for i in 0..<taps { dest[i + j] += scratch[i] * w }
            }
        }
    }
}

/// 输入历史只来自已经播放的帧。新文件和跳转后补零，禁止从文件尾取样。
final class EarFilter {
    let bank: KEMAR
    private let history: FloatBlock
    private var current: FloatBlock
    private var previous: FloatBlock
    private let scratch: FloatBlock
    private let prior = FloatBlock(KEMAR.block)
    let left = FloatBlock(KEMAR.block)
    let right = FloatBlock(KEMAR.block)
    private var direction: EarDirection?
    private var scale: Float = 1
    private let fadeLength: Int
    private var remaining = 0

    init(_ bank: KEMAR) {
        self.bank = bank
        history = FloatBlock(bank.length + KEMAR.block + 16)
        current = FloatBlock(bank.length * 2)
        previous = FloatBlock(bank.length * 2)
        scratch = FloatBlock(bank.taps)
        fadeLength = max(1, Int(bank.rate * 0.005))
    }

    func reset() {
        history.clear()
        direction = nil
        remaining = 0
    }

    func render(_ data: UnsafePointer<Float>?, count: Int, direction next: EarDirection, scale newScale: Float) {
        let taps = bank.length
        guard count > 0, count <= KEMAR.block else { return }
        if direction != next || scale != newScale {
            if direction != nil {
                if remaining > 0 {
                    let t = Float(remaining) / Float(fadeLength)
                    for i in 0..<(2 * taps) { current.p[i] += (previous.p[i] - current.p[i]) * t }
                }
                swap(&current, &previous)
                remaining = fadeLength
            }
            bank.fill(next, scale: newScale, into: current.p, scratch: scratch.p)
            direction = next
            scale = newScale
        }
        let start = history.p + taps - 1
        if let data { start.update(from: data, count: count) }
        else { start.update(repeating: 0, count: count) }
        let fade = min(count, remaining)
        for ear in 0...1 {
            let output = ear == 0 ? left.p : right.p
            let k = (ear + 1) * taps - 1
            vDSP_conv(history.p, 1, current.p + k, -1, output, 1, vDSP_Length(count), vDSP_Length(taps))
            if fade > 0 {
                vDSP_conv(history.p, 1, previous.p + k, -1, prior.p, 1, vDSP_Length(fade), vDSP_Length(taps))
                for i in 0..<fade {
                    let t = Float(remaining - i - 1) / Float(fadeLength)
                    output[i] += (prior.p[i] - output[i]) * t
                }
            }
        }
        remaining -= fade
        history.p.update(from: history.p + count, count: taps - 1)
    }
}
