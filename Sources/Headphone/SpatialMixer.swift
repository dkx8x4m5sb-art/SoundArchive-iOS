import Foundation
import AVFAudio
import Synchronization

/// 播放和导出使用相同的混音参数，位置在开始导出时冻结。
struct SpatialSettings: Sendable {
    var pose = HeadPose()
    var center: Double = 0
    var width: Double = 60
    var mix = StageMix()
    var reflections: Float = 0.42
    var distance: Float = 0
    var room = ListeningRoom.cinema
    var timing: Float = 1
    var focus: Float = 0.70
    func forExport() -> Self {
        var frozen = self
        frozen.pose = HeadPose()
        frozen.distance = 0
        return frozen
    }
    var roomIndex: Int { ListeningRoom.allCases.firstIndex(of: room) ?? 0 }
}

private final class BinauralSource {
    private let target = Atomic<UInt64>(0)
    private let filter: EarFilter
    private let glide: Float
    private var gain: Float = 0
    private var sendL: Float = 0
    private var sendR: Float = 0
    private var cold = true

    init(bank: KEMAR) {
        filter = EarFilter(bank)
        glide = 1 - expf(-1 / (Float(bank.rate) * 0.006))
    }

    func aim(_ point: AVAudio3DPoint, level: Float, send: Float) {
        let dir = UInt64(EarDirection(point).bits)
        let volume = UInt64((min(1.99, max(0, level)) * 32768).rounded())
        let ambience = UInt64((min(1.99, max(0, send)) * 32768).rounded())
        target.store(dir | (volume << 32) | (ambience << 48), ordering: .relaxed)
    }

    func reset() {
        filter.reset()
        cold = true
    }

    func mix(_ input: UnsafePointer<Float>?, count: Int, timing: Float, into left: UnsafeMutablePointer<Float>,
             _ right: UnsafeMutablePointer<Float>, busL: UnsafeMutablePointer<Float>, busR: UnsafeMutablePointer<Float>) {
        let packed = target.load(ordering: .relaxed)
        let direction = EarDirection(bits: UInt32(truncatingIfNeeded: packed))
        let level = Float((packed >> 32) & 65535) / 32768
        let send = Float(packed >> 48) / 32768
        let x = 0.8 * sinf(direction.horizontal * .pi / 180) * cosf((direction.row * 10 - 40) * .pi / 180)
        let goalL = send * sqrtf(0.5 - 0.5 * x)
        let goalR = send * sqrtf(0.5 + 0.5 * x)
        if cold {
            gain = level; sendL = goalL; sendR = goalR
            cold = false
        }
        filter.render(input, count: count, direction: direction, scale: timing)
        let l = filter.left.p, r = filter.right.p
        var amplitude = gain, sl = sendL, sr = sendR
        for i in 0..<count {
            amplitude += (level - amplitude) * glide
            sl += (goalL - sl) * glide
            sr += (goalR - sr) * glide
            left[i] += l[i] * amplitude
            right[i] += r[i] * amplitude
            let value = input?[i] ?? 0
            busL[i] += value * sl
            busR[i] += value * sr
        }
        gain = amplitude
        sendL = sl
        sendR = sr
    }
}

/// 仅提取立体声中同相且居中的部分。相同的信号从左右两侧各扣除一次，
/// 单边、反相和不相关的成分继续留在两侧。短时能量平滑避免单采样比值引起的调制。
final class StereoFocus {
    let left = FloatBlock(KEMAR.block)
    let right = FloatBlock(KEMAR.block)
    let center = FloatBlock(KEMAR.block)
    private var common: Float = 0
    private var side: Float = 0
    private var amount: Float = 0
    private let energyStep: Float
    private let blendStep: Float

    init(rate: Double) {
        energyStep = 1 - expf(-1 / (Float(rate) * 0.035))
        blendStep = 1 - expf(-1 / (Float(rate) * 0.012))
    }

    func reset() { common = 0; side = 0; amount = 0 }

    func separate(_ l: UnsafePointer<Float>, _ r: UnsafePointer<Float>, count: Int, focus: Float) {
        var m = common, s = side, blend = amount
        for i in 0..<count {
            let mid = (l[i] + r[i]) * 0.5, diff = (l[i] - r[i]) * 0.5
            m += (mid * mid - m) * energyStep
            s += (diff * diff - s) * energyStep
            let similarity = max(0, m - s) / (m + s + 1e-12)
            blend += (focus * similarity - blend) * blendStep
            let voice = mid * blend
            center.p[i] = voice
            left.p[i] = l[i] - voice
            right.p[i] = r[i] - voice
        }
        common = m; side = s; amount = blend
    }
}

/// 一个播放时钟驱动全部声源和原音。只有 render 可以修改读指针、滤波历史和延迟线。
/// 控制线程只发布值类型的原子参数，音频回调不获取锁、不读文件、不创建音频缓冲。
final class SpatialMixer: @unchecked Sendable {
    private let bank: KEMAR
    private let clip: SpatialClip
    private let reference: SpatialClip
    private let dryL: UnsafePointer<Float>
    private let dryR: UnsafePointer<Float>
    private let dryMemoryL: FloatBlock
    private let dryMemoryR: FloatBlock
    private var dryIndex = 0
    private let inputs: [UnsafePointer<Float>]
    private let voices: [BinauralSource]
    private let stereo: StereoFocus?
    private let focus = Atomic<UInt32>(0)
    private let hasReference: Bool
    private let busL = FloatBlock(KEMAR.block)
    private let busR = FloatBlock(KEMAR.block)
    private let room: SpatialRoom
    let frames: Int
    let rate: Double
    private let controls = Atomic<UInt64>(0)
    private let seekTarget = Atomic<Int>(-1)
    private let published = Atomic<Int>(0)
    private let ended = Atomic<Bool>(false)
    private let useOriginal: Atomic<Bool>
    private let repeatClip: Atomic<Bool>
    private var blend: Float
    private let blendStep: Float
    private var cursor = 0
    private var tail = 0
    private var ramp: Float = 1
    private let rampStep: Float

    var frame: Int { published.load(ordering: .acquiring) }
    var finished: Bool { ended.load(ordering: .acquiring) }
    var original: Bool {
        get { useOriginal.load(ordering: .relaxed) }
        set { useOriginal.store(newValue && hasReference, ordering: .relaxed) }
    }
    var looping: Bool {
        get { repeatClip.load(ordering: .relaxed) }
        set { repeatClip.store(newValue, ordering: .relaxed) }
    }

    init(clip: SpatialClip, reference: SpatialClip? = nil, bank: KEMAR,
         original: Bool = false, looping: Bool = false) throws {
        let ref = reference ?? clip
        let expected = clip.kind == .six ? 10 : 6
        guard let first = clip.channels.first, first.frameLength > 0,
              clip.split ? clip.channels.count == expected : (1...2).contains(clip.channels.count),
              reference == nil || (1...2).contains(ref.channels.count),
              (clip.channels + ref.channels).allSatisfy({
                  $0.format.sampleRate == bank.rate && $0.frameLength == first.frameLength &&
                  $0.format.channelCount == 1 && $0.floatChannelData != nil
              }) else { throw LabError.audioFile }
        hasReference = !clip.split || reference != nil
        self.bank = bank
        self.clip = clip
        self.reference = ref
        frames = Int(first.frameLength)
        rate = bank.rate
        dryL = UnsafePointer(ref.channels[0].floatChannelData![0])
        dryR = UnsafePointer(ref.channels[ref.channels.count-1].floatChannelData![0])
        dryMemoryL = FloatBlock(bank.referenceDelay)
        dryMemoryR = FloatBlock(bank.referenceDelay)
        room = SpatialRoom(rate: bank.rate)
        inputs = clip.channels.map { UnsafePointer($0.floatChannelData![0]) }
        let dual = clip.channels.count == 2
        stereo = dual ? StereoFocus(rate: bank.rate) : nil
        voices = (0..<(dual ? 3 : clip.channels.count)).map { _ in BinauralSource(bank: bank) }
        repeatClip = Atomic(looping)
        useOriginal = Atomic(original && hasReference)
        blend = original && hasReference ? 1 : 0
        blendStep = 1 / Float(bank.rate * 0.025)
        rampStep = 1 / Float(bank.rate * 0.004)
        orient(SpatialSettings())
    }

    func orient(_ settings: SpatialSettings) {
        let scale = 1 / (1 + min(0.4, max(-0.2, settings.distance)))
        for (i, source) in voices.enumerated() {
            let field = voices.count == 1 || i == 2 ? 0 : (i == 0 ? -settings.width / 2 : settings.width / 2)
            let offset = clip.split ? settings.mix.offset(i, width: settings.width) : field
            let part = clip.split ? StageMix.parts[i] : nil
            let level = part.map { settings.mix.gain($0) } ?? 1
            let depth: Float = part == .band ? 1 : (part == .drums ? 0.8 : 0.62)
            let elevation = part.map { settings.mix.heights[$0.rawValue] } ?? 0
            let meters = part.map { settings.mix.distances[$0.rawValue] } ?? 1
            let wet = part.map { settings.mix.sends[$0.rawValue] } ?? 1
            let base: Float = clip.split ? (i < 2 ? 0.60 : 0.35) : (voices.count == 1 || i == 2 ? 0.65 : 0.40)
            let point = settings.pose.position(azimuth: settings.center + offset, elevation: elevation)
            source.aim(point, level: level * base * scale / sqrtf(max(0.1, meters)),
                       send: level * base * settings.reflections * depth * wet)
        }
        focus.store(min(1, max(0, settings.focus)).bitPattern, ordering: .relaxed)
        let timing = min(1.18, max(0.82, settings.timing))
        let size = UInt64(tailFrames(for: settings))
        let mode = UInt64(settings.roomIndex) | (size << 8) | (UInt64(timing.bitPattern) << 32)
        controls.store(mode, ordering: .releasing)
    }

    func tailFrames(for settings: SpatialSettings) -> Int {
        let decay = settings.reflections > 0 ? Double(settings.room.preset.decay) : 0
        return bank.length + Int(ceil(rate * decay))
    }

    func seek(to frame: Int) {
        seekTarget.store(min(frames - 1, max(0, frame)), ordering: .releasing)
    }

    private func reposition(_ frame: Int) {
        for voice in voices { voice.reset() }
        room.reset()
        stereo?.reset()
        dryMemoryL.clear(); dryMemoryR.clear()
        dryIndex = 0
        tail = 0
        cursor = frame
        ramp = 0
        ended.store(false, ordering: .releasing)
    }

    func render(_ left: UnsafeMutablePointer<Float>, _ right: UnsafeMutablePointer<Float>, count: Int) {
        guard count > 0 else { return }
        let request = seekTarget.exchange(-1, ordering: .acquiringAndReleasing)
        if request >= 0 { reposition(request) }
        let mode = controls.load(ordering: .acquiring)
        let roomIndex = Int(mode & 255)
        let duration = Int((mode >> 8) & 0xFFFFFF)
        let timing = Float(bitPattern: UInt32(truncatingIfNeeded: mode >> 32))
        let compare = useOriginal.load(ordering: .relaxed)
        let repeats = repeatClip.load(ordering: .relaxed)
        var written = 0
        while written < count {
            if cursor == frames && repeats { cursor = 0; tail = 0 }
            let exhausted = cursor == frames
            let remaining = exhausted ? duration - tail : frames - cursor
            if remaining <= 0 {
                (left + written).update(repeating: 0, count: count - written)
                (right + written).update(repeating: 0, count: count - written)
                break
            }
            let n = min(KEMAR.block, min(count - written, remaining))
            let l = left + written, r = right + written
            l.update(repeating: 0, count: n)
            r.update(repeating: 0, count: n)
            busL.p.update(repeating: 0, count: n)
            busR.p.update(repeating: 0, count: n)
            if !exhausted, let stereo {
                stereo.separate(inputs[0] + cursor, inputs[1] + cursor, count: n,
                                focus: Float(bitPattern: focus.load(ordering: .relaxed)))
            }
            for index in voices.indices {
                let data: UnsafePointer<Float>?
                if exhausted { data = nil }
                else if let stereo {
                    data = UnsafePointer(index == 0 ? stereo.left.p : (index == 1 ? stereo.right.p : stereo.center.p))
                } else { data = inputs[index] + cursor }
                voices[index].mix(data, count: n, timing: timing, into: l, r, busL: busL.p, busR: busR.p)
            }
            room.add(sendL: busL.p, sendR: busR.p, left: l, right: r, count: n, roomIndex: roomIndex)
            finishBlock(l, r, count: n, exhausted: exhausted, compare: compare)
            written += n
            if exhausted { tail += n } else { cursor += n }
        }
        published.store(cursor, ordering: .releasing)
        ended.store(!repeats && cursor == frames && tail >= duration, ordering: .releasing)
    }

    private func finishBlock(_ l: UnsafeMutablePointer<Float>, _ r: UnsafeMutablePointer<Float>,
                             count: Int, exhausted: Bool, compare: Bool) {
        let dryLeft = dryMemoryL.p, dryRight = dryMemoryR.p
        var amount = blend, idx = dryIndex, gain = ramp
        for i in 0..<count {
            let dl = dryLeft[idx], dr = dryRight[idx]
            dryLeft[idx] = exhausted ? 0 : dryL[cursor + i] * 0.65
            dryRight[idx] = exhausted ? 0 : dryR[cursor + i] * 0.65
            idx += 1
            if idx == dryMemoryL.count { idx = 0 }
            amount = compare ? min(1, amount + blendStep) : max(0, amount - blendStep)
            gain = min(1, gain + rampStep)
            var a = (l[i] * (1-amount) + dl * amount) * gain
            var b = (r[i] * (1-amount) + dr * amount) * gain
            if !a.isFinite || !b.isFinite { a = 0; b = 0 }
            let peak = max(abs(a), abs(b))
            if peak > 0.85 {
                // 双耳共用相同增益，防止单耳峰值处理把声像拉偏。
                let ratio = (0.85 + 0.15 * tanhf((peak - 0.85) / 0.15)) / peak
                a *= ratio
                b *= ratio
            }
            l[i] = a
            r[i] = b
        }
        blend = amount
        dryIndex = idx
        ramp = gain
    }
}
