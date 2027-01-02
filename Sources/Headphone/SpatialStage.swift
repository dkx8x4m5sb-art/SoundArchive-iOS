import Foundation
import AVFAudio
import AudioToolbox
import simd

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
        if self == origin { return HeadPose() }
        if origin.pitch == 0 && origin.roll == 0 {
            return Self(yaw: Self.wrap(yaw - origin.yaw), pitch: max(-85, min(85, pitch)), roll: Self.wrap(roll))
        }
        // 把当前耳机的三个轴投影到正面校准时的坐标系。倾斜佩戴时，单独减欧拉角会串轴。
        let base = origin.axes, now = axes
        func dot(_ a: SIMD3<Double>, _ b: SIMD3<Double>) -> Double {
            a.x*b.x + a.y*b.y + a.z*b.z
        }
        let yaw = atan2(dot(base.right, now.forward), dot(base.forward, now.forward))
        let pitch = asin(min(1, max(-1, dot(base.up, now.forward))))
        let roll = atan2(-dot(base.up, now.right), dot(base.up, now.up))
        return Self(yaw: yaw * 180 / .pi, pitch: min(85, max(-85, pitch * 180 / .pi)), roll: roll * 180 / .pi)
    }

    private var axes: (right: SIMD3<Double>, forward: SIMD3<Double>, up: SIMD3<Double>) {
        let a = yaw * .pi / 180, p = pitch * .pi / 180, r = roll * .pi / 180
        let forward = SIMD3(sin(a)*cos(p), cos(a)*cos(p), sin(p))
        let horizontal = SIMD3(cos(a), -sin(a), 0)
        let vertical = SIMD3(-sin(a)*sin(p), -cos(a)*sin(p), cos(p))
        return (horizontal*cos(r) - vertical*sin(r), forward, horizontal*sin(r) + vertical*cos(r))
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
        case .audioFile: return "请选择可读取的单声道或双声道音频，最长 10 分钟。请确认文件已下载且未受保护。"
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
    var frames: Int { Int(channels.first?.frameLength ?? 0) }
    var rate: Double { channels.first?.format.sampleRate ?? 0 }
    var duration: Double { rate > 0 ? Double(frames) / rate : 0 }
    var split: Bool { kind == .model || kind == .six || kind == .quick }

    init(_ channels: [AVAudioPCMBuffer], title: String, kind: Kind = .original, notice: String = "") {
        self.notice = notice
        self.kind = kind
        self.channels = channels
        self.title = title
    }

    static func previewRate(frames: Int64, rate: Double) throws -> Double {
        guard frames > 0, (8000...384000).contains(rate),
              Double(frames) / rate <= 600 else { throw LabError.audioFile }
        if rate <= 96000 && frames <= 16_000_000 { return rate }
        guard let result = [48000.0, 44100, 32000, 24000].first(where: {
            $0 <= rate && ceil(Double(frames) * $0 / rate) <= 16_000_000
        }) else { throw LabError.audioFile }
        return result
    }

    static func systemDecode(_ url: URL, requireComplete: Bool) throws -> SpatialClip {
        let file = try AVAudioFile(forReading: url, commonFormat: .pcmFormatFloat32, interleaved: false)
        let source = file.processingFormat
        guard (1...2).contains(source.channelCount) else {
            throw AudioImportFailure("此音频为 \(source.channelCount) 声道，请选择单声道或双声道音频。")
        }
        guard file.length > 0, source.sampleRate > 0 else {
            throw AudioImportFailure("无法读取音频时长，请确认文件已完整下载。")
        }
        guard Double(file.length) / source.sampleRate <= 600 else {
            throw AudioImportFailure("音频超过 10 分钟，请先截取片段。")
        }
        let rate = try previewRate(frames: file.length, rate: source.sampleRate)
        guard let format = AVAudioFormat(standardFormatWithSampleRate: rate, channels: source.channelCount),
              let mono = AVAudioFormat(standardFormatWithSampleRate: rate, channels: 1),
              let block = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 8192) else { throw LabError.audioFile }
        // Core Audio decodes and resamples in blocks without allocating a full high-rate PCM copy.
        var reader: ExtAudioFileRef?
        defer { if let reader { ExtAudioFileDispose(reader) } }
        if rate != source.sampleRate {
            guard ExtAudioFileOpenURL(url as CFURL, &reader) == noErr, let reader,
                  ExtAudioFileSetProperty(reader, kExtAudioFileProperty_ClientDataFormat,
                      UInt32(MemoryLayout<AudioStreamBasicDescription>.size), format.streamDescription) == noErr
            else { throw LabError.audioFile }
        }
        let length = AVAudioFrameCount(ceil(Double(file.length) * rate / source.sampleRate))
        let outputs = try (0..<Int(format.channelCount)).map { _ -> AVAudioPCMBuffer in
            guard let buffer = AVAudioPCMBuffer(pcmFormat: mono, frameCapacity: length) else { throw LabError.audioFile }
            return buffer
        }
        var offset: AVAudioFrameCount = 0
        while offset < length {
            try Task.checkCancellation()
            var count = min(block.frameCapacity, length - offset)
            if let reader {
                block.frameLength = count
                guard ExtAudioFileRead(reader, &count, block.mutableAudioBufferList) == noErr else {
                    throw LabError.audioFile
                }
                block.frameLength = count
            } else {
                try file.read(into: block, frameCount: count)
            }
            guard block.frameLength > 0, let input = block.floatChannelData else { break }
            for (index, output) in outputs.enumerated() {
                let samples = UnsafeBufferPointer(start: input[index], count: Int(block.frameLength))
                guard samples.allSatisfy({ $0.isFinite && abs($0) <= 16 }) else { throw LabError.audioFile }
                output.floatChannelData![0].advanced(by: Int(offset)).update(from: input[index], count: Int(block.frameLength))
            }
            offset += block.frameLength
        }
        guard offset > 0 else { throw LabError.audioFile }
        if requireComplete && length - offset > (reader == nil ? 0 : 256) {
            throw AudioImportFailure("音频提前结束，请确认文件完整。")
        }
        for buffer in outputs { buffer.frameLength = offset }
        let notice = reader == nil ? "" : "试听已从 \(Int(source.sampleRate)) Hz 转为 \(Int(rate)) Hz，原文件不变。"
        return SpatialClip(outputs, title: url.deletingPathExtension().lastPathComponent, notice: notice)
    }

    /// 非音乐的宽频沙沙声，带不规则的短促脉冲，便于比较定位。
    static let orbitDuration = 12.0
    static func orbitAngle(at seconds: Double) -> Double {
        HeadPose.wrap(360 * seconds / orbitDuration)
    }

    static func demo() throws -> SpatialClip {
        guard let format = AVAudioFormat(standardFormatWithSampleRate: 48000, channels: 1),
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(48000 * orbitDuration)) else { throw LabError.audioFile }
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
            let fade = min(1, Float(min(index, Int(buffer.frameLength) - 1 - index)) / 960)
            data[index] = fade * (low * 0.18 + sample * (0.025 + envelope))
        }
        return SpatialClip([buffer], title: "雨声定位试听", kind: .demo)
    }
}

/// 混音器只由这一个 AVAudioSourceNode 渲染。主混音器适配蓝牙输出采样率。
final class SpatialStage {
    let engine = AVAudioEngine()
    let mixer: SpatialMixer

    init(mixer: SpatialMixer) throws {
        self.mixer = mixer
        guard let format = AVAudioFormat(standardFormatWithSampleRate: mixer.rate, channels: 2) else {
            throw LabError.playback
        }
        let node = AVAudioSourceNode(format: format) { _, _, frames, list in
            let channels = UnsafeMutableAudioBufferListPointer(list)
            let bytes = Int(frames) * MemoryLayout<Float>.stride
            guard channels.count == 2, Int(channels[0].mDataByteSize) >= bytes,
                  Int(channels[1].mDataByteSize) >= bytes,
                  let l = channels[0].mData, let r = channels[1].mData else { return -50 }
            mixer.render(l.assumingMemoryBound(to: Float.self),
                         r.assumingMemoryBound(to: Float.self), count: Int(frames))
            return 0
        }
        engine.attach(node)
        engine.connect(node, to: engine.mainMixerNode, format: format)
    }

    func start() throws {
        engine.prepare()
        try engine.start()
    }

    func setVolume(_ volume: Float) { engine.mainMixerNode.outputVolume = volume }
    func pause() { engine.pause() }
    func stop() { engine.stop() }
}
