import Foundation
import AVFAudio
import simd
import Synchronization

/// 右转为正，仰头为正。听众固定朝向 -Z，将房间中的声源换算到头部坐标系。
struct HeadPose: Equatable, Sendable {
    var yaw: Double = 0
    var pitch: Double = 0
    var roll: Double = 0

    static func fromFace(_ transform: simd_float4x4) -> Self {
        let nose = transform.columns.2
        return Self(yaw: -atan2(Double(nose.x), Double(nose.z)) * 180 / .pi,
                    pitch: asin(min(1, max(-1, Double(nose.y)))) * 180 / .pi)
    }

    static func wrap(_ angle: Double) -> Double {
        var value = angle.truncatingRemainder(dividingBy: 360)
        if value > 180 { value -= 360 }
        if value < -180 { value += 360 }
        return value
    }

    func relative(to origin: Self) -> Self {
        Self(yaw: Self.wrap(yaw - origin.yaw), pitch: max(-85, min(85, pitch - origin.pitch)), roll: Self.wrap(roll - origin.roll))
    }

    func smoothed(toward next: Self, interval: Double) -> Self {
        let amount = 1 - exp(-max(0, interval) / 0.035)
        return Self(yaw: Self.wrap(yaw + Self.wrap(next.yaw - yaw) * amount),
                    pitch: pitch + (next.pitch - pitch) * amount, roll: Self.wrap(roll + Self.wrap(next.roll - roll) * amount))
    }

    func position(azimuth: Double, elevation: Double = 0) -> AVAudio3DPoint {
        let a = (azimuth - yaw) * .pi / 180
        let p = pitch * .pi / 180
        let e = elevation * .pi / 180
        let r = roll * .pi / 180
        let x = sin(a) * cos(e)
        let y = sin(e) * cos(p) - cos(a) * cos(e) * sin(p)
        let z = -cos(a) * cos(e) * cos(p) - sin(e) * sin(p)
        return AVAudio3DPoint(x: Float(x*cos(r) - y*sin(r)), y: Float(x*sin(r) + y*cos(r)), z: Float(z))
    }
}

enum LabError: LocalizedError {
    case audioFile, headphones, permission, unavailable, tracking, deniedMotion, noMotion, playback, separation
    var errorDescription: String? {
        switch self {
        case .deniedMotion: return "运动与健身访问受限。请在系统设置中允许运动访问。"
        case .noMotion: return "iOS 未提供连续的耳机姿态。可检测耳机直连或选择静态声场。"
        case .playback: return "iPhone 未能播放此声道布局，请改用 App 声场或原始音频。"
        case .separation: return "声部分离缓冲区或频谱初始化失败，请选择较短的音频。"
        case .audioFile: return "请选择可读取的单声道或双声道音频，最长 10 分钟，最多 1,600 万帧。"
        case .headphones: return "请先在控制中心选择耳机作为音频输出。"
        case .permission: return "没有摄像头权限。可在系统设置中允许访问，或切换到手动模式。"
        case .unavailable: return "此设备不支持所选的追踪方式，请切换模式。"
        case .tracking: return "未收到有效头部姿态。请检查耳机运动权限，或在光线充足时正对前置摄像头。"
        }
    }
}

/// 完成解码后只读，交给播放器循环使用。每个声道分别作为一个单声道点声源。
final class SpatialClip: @unchecked Sendable {
    let channels: [AVAudioPCMBuffer]
    let title: String

    enum Kind: Sendable { case demo, original, quick, model, six }
    let kind: Kind
    let notice: String
    var split: Bool { kind == .model || kind == .six || kind == .quick }

    init(_ channels: [AVAudioPCMBuffer], title: String, kind: Kind = .original, notice: String = "") {
        self.notice = notice
        self.kind = kind
        self.channels = channels
        self.title = title
    }

    static func load(_ url: URL) throws -> SpatialClip {
        let access = url.startAccessingSecurityScopedResource()
        defer { if access { url.stopAccessingSecurityScopedResource() } }
        let file = try AVAudioFile(forReading: url, commonFormat: .pcmFormatFloat32, interleaved: false)
        let format = file.processingFormat
        guard (1...2).contains(format.channelCount), file.length > 0, file.length <= 16_000_000,
              Double(file.length) / format.sampleRate <= 600, (8000...96000).contains(format.sampleRate),
              let mono = AVAudioFormat(standardFormatWithSampleRate: format.sampleRate, channels: 1),
              let block = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 8192) else { throw LabError.audioFile }
        let length = AVAudioFrameCount(file.length)
        let outputs = try (0..<Int(format.channelCount)).map { _ -> AVAudioPCMBuffer in
            guard let buffer = AVAudioPCMBuffer(pcmFormat: mono, frameCapacity: length) else { throw LabError.audioFile }
            return buffer
        }
        var offset: AVAudioFrameCount = 0
        while offset < length {
            try Task.checkCancellation()
            try file.read(into: block, frameCount: min(block.frameCapacity, length - offset))
            guard block.frameLength > 0, let input = block.floatChannelData else { break }
            for (index, output) in outputs.enumerated() {
                output.floatChannelData![0].advanced(by: Int(offset)).update(from: input[index], count: Int(block.frameLength))
            }
            offset += block.frameLength
        }
        guard offset > 0 else { throw LabError.audioFile }
        for buffer in outputs { buffer.frameLength = offset }
        return SpatialClip(outputs, title: url.deletingPathExtension().lastPathComponent)
    }

    /// 非音乐的宽频沙沙声，带不规则的短促脉冲，便于比较定位。
    static func demo() throws -> SpatialClip {
        guard let format = AVAudioFormat(standardFormatWithSampleRate: 48000, channels: 1),
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 192000) else { throw LabError.audioFile }
        buffer.frameLength = buffer.frameCapacity
        let data = buffer.floatChannelData![0]
        var random: UInt32 = 42
        var low: Float = 0
        var envelope: Float = 0
        for index in 0..<Int(buffer.frameLength) {
            random = random &* 1664525 &+ 1013904223
            let sample = Float(random >> 8) / 8388608 - 1
            if random % 12000 == 0 { envelope = 0.42 }
            envelope *= 0.99945
            low += 0.26 * (sample - low)
            let fade = min(1, Float(min(index, 191999 - index)) / 960)
            data[index] = fade * (low * 0.18 + sample * (0.025 + envelope))
        }
        return SpatialClip([buffer], title: "雨声定位试听", kind: .demo)
    }
}

/// 主线程只写目标坐标。读指针、滤波状态和延迟线只由音频回调访问。
private final class BinauralSource: @unchecked Sendable {
    private let target = Atomic<UInt64>(0)
    private let samples: AVAudioPCMBuffer
    private let baseGain: Float
    private let room = Atomic<UInt32>(0)
    private var gain: Float = 0
    private var wet: Float = 0
    private var cursor = 0
    private let filter: EarFilter
    private let size = Atomic<UInt32>(Float(1).bitPattern)

    init(buffer: AVAudioPCMBuffer, gain: Float, bank: KEMAR) {
        samples = buffer
        self.baseGain = gain
        filter = EarFilter(bank)
    }

    func aim(_ point: AVAudio3DPoint, level: Float, reflections: Float, roomSize: Float) {
        let volume = UInt64(min(1, max(0, level * baseGain)) * 65535)
        target.store(UInt64(KEMAR.direction(point)) | (volume << 48), ordering: .relaxed)
        room.store(reflections.bitPattern, ordering: .relaxed)
        size.store(roomSize.bitPattern, ordering: .relaxed)
    }

    func mix(into left: UnsafeMutablePointer<Float>, _ right: UnsafeMutablePointer<Float>,
             count: Int, initialize: Bool) {
        let bits = target.load(ordering: .relaxed)
        let rate = Float(samples.format.sampleRate)
        let length = Int(samples.frameLength)
        let data = samples.floatChannelData![0]
        let slew = 1 / (rate * 0.008)
        let targetGain = Float(bits >> 48) / 65535
        let targetWet = Float(bitPattern: room.load(ordering: .relaxed))
        let delay = rate * Float(bitPattern: size.load(ordering: .relaxed))
        let a = Int(delay * 0.013) % length
        let b = Int(delay * 0.021) % length
        let c = Int(delay * 0.031) % length
        let d = Int(delay * 0.051) % length
        filter.render(data, length: length, cursor: cursor, count: count, direction: Int(bits & 65535),
                      left: left, right: right, initialize: initialize) { j in
            gain += (targetGain - gain) * slew
            wet += (targetWet - wet) * slew
            let i = cursor + j + length
            let early = data[(i-a) % length] * 0.18
            let second = data[(i-b) % length] * 0.18
            let tail = data[(i-c) % length] * 0.095
            let last = data[(i-d) % length] * 0.06
            return (gain, (early+tail+last)*wet, (second+tail-last)*wet)
        }
        cursor = (cursor + count) % length
    }
}

final class SpatialStage {
    let engine = AVAudioEngine()
    private let sources: [BinauralSource]
    private let split: Bool

    init(clip: SpatialClip, sampleRate: Double) throws {
        guard sampleRate > 0, let rate = clip.channels.first?.format.sampleRate,
              let format = AVAudioFormat(standardFormatWithSampleRate: rate, channels: 2) else {
            throw LabError.headphones
        }
        let bank = try KEMAR(rate: rate)
        split = clip.split
        let voices = clip.channels.enumerated().map { index, buffer in
            let gain: Float = clip.split ? (index < 2 ? 0.56 : 0.29) : (clip.channels.count == 1 ? 0.65 : 0.42)
            return BinauralSource(buffer: buffer, gain: gain, bank: bank)
        }
        sources = voices
        // 所有虚拟声源共用渲染时钟，由主混音器适配蓝牙输出采样率。
        let node = AVAudioSourceNode(format: format) { _, _, frames, list in
            let channels = UnsafeMutableAudioBufferListPointer(list)
            guard channels.count == 2, let l = channels[0].mData, let r = channels[1].mData else { return -50 }
            for i in voices.indices {
                voices[i].mix(into: l.assumingMemoryBound(to: Float.self),
                              r.assumingMemoryBound(to: Float.self), count: Int(frames), initialize: i == 0)
            }
            for channel in 0..<2 {
                let pointer = channel == 0 ? l : r
                let output = pointer.assumingMemoryBound(to: Float.self)
                for i in 0..<Int(frames) {
                    let sample = output[i]
                    if abs(sample) > 0.85 {
                        output[i] = copysignf(0.85 + 0.15 * tanhf((abs(sample) - 0.85) / 0.15), sample)
                    }
                }
            }
            return 0
        }
        engine.attach(node)
        engine.connect(node, to: engine.mainMixerNode, format: format)
        orient(HeadPose(), center: 0, width: 60)
    }

    func orient(_ pose: HeadPose, center: Double, width: Double, mix: StageMix = StageMix(),
                reflections: Float = 0.35, distance: Float = 0, room: ListeningRoom = .cinema) {
        for (i, source) in sources.enumerated() {
            let normalOffset = sources.count == 1 ? 0 : (i == 0 ? -width / 2 : width / 2)
            let offset = split ? mix.offset(i, width: width) : normalOffset
            let part = split ? StageMix.parts[i] : nil
            let volume = part.map { mix.gain($0) } ?? 1
            let depth: Float = part == .band ? 1 : (part == .drums ? 0.8 : 0.52)
            let scale = 1 / (1 + min(0.4, max(-0.2, distance)))
            let elevation = part.map { mix.heights[$0.rawValue] } ?? 0
            let meters = part.map { mix.distances[$0.rawValue] } ?? 1
            let wet = part.map { mix.sends[$0.rawValue] } ?? 1
            source.aim(pose.position(azimuth: center + offset, elevation: elevation),
                       level: volume * scale / sqrtf(meters),
                       reflections: reflections * depth * wet * sqrtf(meters) / scale, roomSize: room.preset.scale)
        }
    }

    func start() throws {
        engine.prepare()
        try engine.start()
    }

    func stop() { engine.stop() }
}
