import Foundation

/// 独立房间总线。只处理当前及过去的送入信号，不读取音频文件。
/// 前两对墙面反射与四条不等长的反馈延迟线共用同一时钟。
final class SpatialRoom {
    private struct Line {
        let memory: FloatBlock
        var index = 0
        var low: Float = 0

        init(_ count: Int) { memory = FloatBlock(count) }

        mutating func read(_ pole: Float) -> Float {
            low += pole * (memory.p[index] - low)
            return low
        }

        mutating func write(_ value: Float) {
            memory.p[index] = abs(value) < 1e-19 ? 0 : value
            index += 1
            if index == memory.count { index = 0 }
        }

        mutating func reset() {
            memory.clear()
            index = 0
            low = 0
        }
    }

    private struct Coefficients {
        let pole: Float
        let feedback: SIMD4<Float>
        let early: SIMD4<Float>
    }

    private var a: Line
    private var b: Line
    private var c: Line
    private var d: Line
    private let wallL: FloatBlock
    private let wallR: FloatBlock
    private var write = 0
    private let near: Int
    private let far: Int
    private let rear: Int
    private let ceiling: Int
    private var firstL: Float = 0
    private var firstR: Float = 0
    private let glide: Float
    private let coefficients: [Coefficients]
    private var early = SIMD4<Float>(repeating: 0)
    private var feedback = SIMD4<Float>(repeating: 0)
    private var pole: Float = 0
    private var cold = true
    private var initialized = 0

    init(rate: Double) {
        let lengths = [0.02971, 0.03439, 0.04111, 0.04783].map { Int((rate * $0).rounded()) | 1 }
        a = Line(lengths[0]); b = Line(lengths[1]); c = Line(lengths[2]); d = Line(lengths[3])
        near = Int(rate * 0.0067)
        far = Int(rate * 0.0123)
        rear = Int(rate * 0.0197)
        ceiling = Int(rate * 0.0253)
        wallL = FloatBlock(ceiling + 1)
        wallR = FloatBlock(ceiling + 1)
        glide = 1 - expf(-1 / (0.035 * Float(rate)))
        coefficients = ListeningRoom.allCases.map { room in
            let shape: SIMD4<Float>
            switch room {
            case .studio: shape = SIMD4(0.50, 0.19, 0.09, 0.06)
            case .hall: shape = SIMD4(0.08, 0.15, 0.29, 0.24)
            case .live: shape = SIMD4(0.10, 0.22, 0.14, 0.34)
            case .cinema: shape = SIMD4(0.25, 0.30, 0.16, 0.12)
            }
            let gains = lengths.map { powf(0.001, Float($0) / (Float(rate) * room.preset.decay)) }
            let pole = 1 - expf(-2 * .pi * room.preset.dampingHz / Float(rate))
            return Coefficients(pole: pole, feedback: SIMD4(gains[0], gains[1], gains[2], gains[3]), early: shape)
        }
    }

    func reset() {
        a.reset(); b.reset(); c.reset(); d.reset()
        // 通过有效帧数跳过旧的墙面反射，不需要读文件或分配新的延迟线。
        write = 0
        initialized = 0
        firstL = 0
        firstR = 0
        cold = true
    }

    private func tap(_ line: FloatBlock, _ delay: Int) -> Float {
        guard initialized >= delay else { return 0 }
        let i = write - delay
        return line.p[i < 0 ? i + line.count : i]
    }

    func add(sendL: UnsafePointer<Float>, sendR: UnsafePointer<Float>,
             left: UnsafeMutablePointer<Float>, right: UnsafeMutablePointer<Float>,
             count: Int, roomIndex: Int) {
        let goal = coefficients[roomIndex]
        if cold {
            early = goal.early
            feedback = goal.feedback
            pole = goal.pole
            cold = false
        }
        for i in 0..<count {
            early += (goal.early - early) * glide
            feedback += (goal.feedback - feedback) * glide
            pole += (goal.pole - pole) * glide
            let l = sendL[i], r = sendR[i]
            let ll = tap(wallL, near) * early.x + tap(wallR, far) * early.y
            let rr = tap(wallR, near) * early.x + tap(wallL, far) * early.y
            let backL = tap(wallR, rear) * early.z - tap(wallL, ceiling) * early.w
            let backR = tap(wallL, rear) * early.z + tap(wallR, ceiling) * early.w
            firstL += pole * (ll + backL - firstL)
            firstR += pole * (rr + backR - firstR)
            wallL.p[write] = l
            wallR.p[write] = r
            write += 1
            if write == wallL.count { write = 0 }
            if initialized < wallL.count { initialized += 1 }

            // 归一化 Hadamard 反馈矩阵不放大能量。单极低通使高频更早衰减。
            let x = a.read(pole), y = b.read(pole), z = c.read(pole), w = d.read(pole)
            let xy = x + y, xmy = x - y, zw = z + w, zmw = z - w
            a.write(l + (xy + zw) * 0.5 * feedback.x)
            b.write(r + (xmy + zmw) * 0.5 * feedback.y)
            c.write((l+r) * 0.7071 + (xy - zw) * 0.5 * feedback.z)
            d.write((l-r) * 0.7071 + (xmy - zmw) * 0.5 * feedback.w)
            left[i] += 0.58 * firstL + 0.105 * (xy - zmw)
            right[i] += 0.58 * firstR + 0.105 * (xmy + zw)
        }
    }
}
