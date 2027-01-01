import Foundation
import Accelerate
import AVFAudio

enum ListeningRoom: String, CaseIterable, Sendable {
    case studio = "录音棚", hall = "音乐厅", live = "演唱会", cinema = "私人影院"
    var preset: (width: Double, wet: Float, scale: Float) {
        switch self {
        case .studio: (65, 0.15, 0.6)
        case .hall: (125, 0.75, 1.8)
        case .live: (160, 0.58, 1.3)
        case .cinema: (105, 0.4, 1)
        }
    }
}

/// Gardner & Martin, MIT Media Laboratory (1994), diffuse-field KEMAR.
/// 每个播放图共享一份按音源采样率准备好的只读 FIR 表。
final class KEMAR: @unchecked Sendable {
    let taps: Int
    let table: [Float]
    static func direction(_ point: AVAudio3DPoint) -> Int {
        let yaw = atan2f(point.x, -point.z) * 180 / .pi
        let pitch = asinf(min(1, max(-1, point.y))) * 180 / .pi
        let row = max(0, min(13, Int((pitch / 10).rounded()) + 4))
        let column = min(36, Int((abs(yaw) / 5).rounded()))
        return (row * 37 + column) * 2 + (yaw < 0 ? 1 : 0)
    }

    init(rate: Double) throws {
        guard let url = Bundle.main.url(forResource: "KEMAR", withExtension: "bin"),
              let data = try? Data(contentsOf: url), data.count == 14 * 37 * 2 * 128 * 2,
              (8000...96000).contains(rate) else { throw LabError.playback }
        let n = Int(ceil(128 * rate / 44100))
        taps = n
        var values = [Float](repeating: 0, count: 14 * 37 * 2 * n)
        data.withUnsafeBytes { bytes in
            let pcm = bytes.bindMemory(to: Int16.self)
            for pair in 0..<(14 * 37 * 2) {
                // 将每个抽头按时间分配到相邻采样点，保持直流增益。
                for j in 0..<128 {
                    let x = Double(j) * rate / 44100
                    let i = min(n - 1, Int(x))
                    let fraction = Float(x - Double(i))
                    let value = Float(pcm[pair * 128 + j]) / 32768
                    values[pair*n+i] += value * (1 - fraction)
                    values[pair*n+min(n-1,i+1)] += value * fraction
                }
            }
        }
        table = values
    }
}

/// 每声源固定工作区。切换方向时对新旧响应交叉淡化，不在渲染回调中分配内存。
final class EarFilter {
    let bank: KEMAR
    private let history: UnsafeMutablePointer<Float>
    private let prior = UnsafeMutablePointer<Float>.allocate(capacity: 512)
    private let filtered = UnsafeMutablePointer<Float>.allocate(capacity: 1024)
    private var previous: Int?

    init(_ bank: KEMAR) {
        self.bank = bank
        history = .allocate(capacity: bank.taps + 512)
    }

    deinit { history.deallocate(); prior.deallocate(); filtered.deallocate() }

    func render(_ data: UnsafePointer<Float>, length: Int, cursor: Int, count: Int, direction: Int,
                left: UnsafeMutablePointer<Float>, right: UnsafeMutablePointer<Float>, initialize: Bool,
                scale: (Int) -> (Float, Float, Float)) {
        let taps = bank.taps
        let old = previous ?? direction
        var start = 0
        bank.table.withUnsafeBufferPointer { table in
            while start < count {
                let n = min(512, count - start)
                var index = (cursor + start + length - (taps - 1) % length) % length
                for i in 0..<(n+taps-1) {
                    history[i] = data[index]
                    index += 1
                    if index == length { index = 0 }
                }
                for ear in 0...1 {
                    let out = filtered + ear * 512
                    let kernel = table.baseAddress! + (direction ^ ear) * taps + taps - 1
                    vDSP_conv(history, 1, kernel, -1, out, 1, vDSP_Length(n), vDSP_Length(taps))
                    if old != direction && start == 0 {
                        let last = table.baseAddress! + (old ^ ear) * taps + taps - 1
                        vDSP_conv(history, 1, last, -1, prior, 1, vDSP_Length(n), vDSP_Length(taps))
                        for i in 0..<n {
                            out[i] = prior[i] + Float(i+1) / Float(n) * (out[i] - prior[i])
                        }
                    }
                }
                for i in 0..<n {
                    let j = start+i
                    let (gain, l, r) = scale(j)
                    let a = (filtered[i] + l) * gain
                    let b = (filtered[512+i] + r) * gain
                    left[j] = initialize ? a : left[j] + a
                    right[j] = initialize ? b : right[j] + b
                }
                start += n
            }
        }
        previous = direction
    }
}
