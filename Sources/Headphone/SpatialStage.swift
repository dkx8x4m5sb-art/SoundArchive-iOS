import Foundation
import AVFAudio
import simd
import Synchronization

/// 右转为正，仰头为正。听众固定朝向 -Z，将房间中的声源换算到头部坐标系。
struct HeadPose: Equatable, Sendable {
    var yaw: Double = 0
    var pitch: Double = 0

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
        Self(yaw: Self.wrap(yaw - origin.yaw), pitch: max(-85, min(85, pitch - origin.pitch)))
    }

    func smoothed(toward next: Self, interval: Double) -> Self {
        let amount = 1 - exp(-max(0, interval) / 0.035)
        return Self(yaw: Self.wrap(yaw + Self.wrap(next.yaw - yaw) * amount),
                    pitch: pitch + (next.pitch - pitch) * amount)
    }

    func position(azimuth: Double) -> AVAudio3DPoint {
        let a = (azimuth - yaw) * .pi / 180
        let p = pitch * .pi / 180
        return AVAudio3DPoint(x: Float(sin(a)), y: Float(-cos(a) * sin(p)), z: Float(-cos(a) * cos(p)))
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
    private var side: Float = 0
    private var rear: Float = 0
    private var height: Float = 0
    private var low: Float = 0

    init(buffer: AVAudioPCMBuffer, gain: Float) {
        samples = buffer
        self.baseGain = gain
    }

    func aim(_ point: AVAudio3DPoint, level: Float, reflections: Float) {
        func pack(_ coordinate: Float) -> UInt64 {
            UInt64((min(1, max(-1, coordinate)) + 1) * 16384)
        }
        let volume = UInt64(min(1, max(0, level * baseGain)) * 65535)
        let position = pack(point.x) | (pack(point.z) << 16) | (pack(point.y) << 32)
        target.store(position | (volume << 48), ordering: .relaxed)
        room.store(reflections.bitPattern, ordering: .relaxed)
    }

    func mix(into left: UnsafeMutablePointer<Float>, _ right: UnsafeMutablePointer<Float>,
             count: Int, initialize: Bool) {
        let bits = target.load(ordering: .relaxed)
        let x = Float(bits & 65535) / 16384 - 1
        let back = (Float((bits >> 16) & 65535) / 16384) * 0.5
        let up = Float((bits >> 32) & 65535) / 16384 - 1
        let rate = Float(samples.format.sampleRate)
        let length = Int(samples.frameLength)
        let data = samples.floatChannelData![0]
        let slew = 1 / (rate * 0.008)
        let filter = 1 - expf(-2 * .pi * 1650 / rate)
        let maxDelay = rate * 0.00065
        let targetGain = Float(bits >> 48) / 65535
        let targetWet = Float(bitPattern: room.load(ordering: .relaxed))
        // 不对两耳使用相同延时。反射滞后直达声 13–31 ms，保留清晰的中置定位。
        let a = Int(rate * 0.013) % length
        let b = Int(rate * 0.021) % length
        let c = Int(rate * 0.031) % length
        for i in 0..<count {
            gain += (targetGain - gain) * slew
            wet += (targetWet - wet) * slew
            side += (x - side) * slew
            rear += (back - rear) * slew
            height += (up - height) * slew
            // 远耳最多迟到约 650 微秒。插值消除转头时整采样跳变产生的杂音。
            let delay = abs(side) * maxDelay
            let whole = Int(delay)
            let fraction = delay - Float(whole)
            let t = (cursor + length - whole % length) % length
            let previous = t == 0 ? length - 1 : t - 1
            let near = data[cursor]
            let far = data[t] + fraction * (data[previous] - data[t])
            low += filter * (far - low)
            let shadow = abs(side)
            let muffled = (far + (low - far) * (0.82 * shadow)) * (1 - 0.38 * shadow)
            // 用短反射和高频衰减近似前后及俯仰差异。
            let lag = Int(rate * (0.00009 - height * 0.000035))
            let reflection = data[(cursor + length - lag % length) % length]
            let ambient = reflection * (0.11 + 0.12 * rear) + low * 0.23 * rear
            let direct = 0.87 - 0.39 * rear
            let first = data[(cursor + length - a) % length]
            let second = data[(cursor + length - b) % length]
            let late = data[(cursor + length - c) % length] * 0.055
            let wallL = (first * (0.14 - side * 0.05) + second * 0.04 + late) * wet
            let wallR = (second * (0.14 + side * 0.05) + first * 0.04 + late) * wet
            let l = ((side > 0 ? muffled : near) * direct + ambient + wallL) * gain
            let r = ((side < 0 ? muffled : near) * direct + ambient + wallR) * gain
            left[i] = initialize ? l : left[i] + l
            right[i] = initialize ? r : right[i] + r
            cursor += 1
            if cursor == length { cursor = 0 }
        }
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
        split = clip.split
        let voices = clip.channels.enumerated().map { index, buffer in
            let gain: Float = clip.split ? (index < 2 ? 0.56 : 0.29) : (clip.channels.count == 1 ? 0.65 : 0.42)
            return BinauralSource(buffer: buffer, gain: gain)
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
                reflections: Float = 0.35, distance: Float = 0) {
        for (i, source) in sources.enumerated() {
            let normalOffset = sources.count == 1 ? 0 : (i == 0 ? -width / 2 : width / 2)
            let offset = split ? mix.offset(i, width: width) : normalOffset
            let part = split ? StageMix.parts[i] : nil
            let volume = part.map { mix.gain($0) } ?? 1
            let depth: Float = part == .band ? 1 : (part == .drums ? 0.8 : 0.52)
            let scale = 1 / (1 + min(0.4, max(-0.2, distance)))
            source.aim(pose.position(azimuth: center + offset), level: volume * scale,
                       reflections: reflections * depth / scale)
        }
    }

    func start() throws {
        engine.prepare()
        try engine.start()
    }

    func stop() { engine.stop() }
}
