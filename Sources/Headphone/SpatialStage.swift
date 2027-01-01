import Foundation
import AVFAudio
import simd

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
    case audioFile, headphones, permission, unavailable, tracking
    var errorDescription: String? {
        switch self {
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

    private init(_ channels: [AVAudioPCMBuffer], title: String) {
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
        return SpatialClip([buffer], title: "雨声定位试听")
    }
}

final class SpatialStage {
    let engine = AVAudioEngine()
    let room = AVAudioEnvironmentNode()
    private let players: [AVAudioPlayerNode]
    private let sources: [AVAudioMixerNode]
    private let clip: SpatialClip

    init(clip: SpatialClip, sampleRate: Double) throws {
        self.clip = clip
        players = clip.channels.map { _ in AVAudioPlayerNode() }
        sources = clip.channels.map { _ in AVAudioMixerNode() }
        guard let mono = AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 1),
              let output = AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 2) else {
            throw LabError.headphones
        }
        engine.attach(room)
        engine.connect(room, to: engine.mainMixerNode, format: output)
        for (i, player) in players.enumerated() {
            engine.attach(player)
            let source = sources[i]
            engine.attach(source)
            engine.connect(player, to: source, format: clip.channels[i].format)
            engine.connect(source, to: room, fromBus: 0, toBus: AVAudioNodeBus(i), format: mono)
            source.renderingAlgorithm = .HRTF
            source.sourceMode = .pointSource
            player.volume = players.count == 1 ? 0.65 : 0.42
        }
        orient(HeadPose(), center: 0, width: 60)
    }

    func orient(_ pose: HeadPose, center: Double, width: Double) {
        for (i, player) in sources.enumerated() {
            let offset = players.count == 1 ? 0 : (i == 0 ? -width / 2 : width / 2)
            player.position = pose.position(azimuth: center + offset)
        }
    }

    func start() throws {
        engine.prepare()
        try engine.start()
        for (i, player) in players.enumerated() {
            player.scheduleBuffer(clip.channels[i], at: nil, options: .loops)
        }
        let when = engine.isInManualRenderingMode ? nil :
            AVAudioTime(hostTime: mach_absolute_time() + AVAudioTime.hostTime(forSeconds: 0.06))
        for player in players { player.play(at: when) }
    }

    func stop() {
        engine.stop()
        for player in players { player.stop() }
    }
}
