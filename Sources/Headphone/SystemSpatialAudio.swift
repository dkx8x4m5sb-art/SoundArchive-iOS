import AVFoundation
import Foundation
import AudioToolbox

/// 只提供未经过双耳渲染的 PCM，让系统遵循用户在控制中心的设置。
final class SystemSpatialFile: Sendable {
    let url: URL
    let surround: Bool

    private init(surround: Bool) {
        self.surround = surround
        url = URL.temporaryDirectory.appendingPathComponent("stage-\(UUID().uuidString).caf")
    }

    deinit { try? FileManager.default.removeItem(at: url) }

    static func prepare(_ clip: SpatialClip, mix: StageMix) throws -> SystemSpatialFile {
        try Task.checkCancellation()
        let result = SystemSpatialFile(surround: clip.split)
        let rate = clip.channels[0].format.sampleRate
        let layoutTag = clip.split ? kAudioChannelLayoutTag_MPEG_5_1_A :
            (clip.channels.count == 1 ? kAudioChannelLayoutTag_Mono : kAudioChannelLayoutTag_Stereo)
        guard let layout = AVAudioChannelLayout(layoutTag: layoutTag) else { throw LabError.playback }
        let format = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: rate,
                                   interleaved: true, channelLayout: layout)
        let file = try AVAudioFile(forWriting: result.url, settings: format.settings,
                                   commonFormat: .pcmFormatFloat32, interleaved: false)
        guard let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 8192),
              let dst = buffer.floatChannelData else { throw LabError.playback }
        let input = clip.channels.map { $0.floatChannelData![0] }
        let count = Int(clip.channels[0].frameLength)
        let vocal = mix.gain(.voice), bass = mix.gain(.bass)
        let drums = mix.gain(.drums), band = mix.gain(.band)
        let guitar = mix.gain(.guitar), piano = mix.gain(.piano)
        let alpha = 1 - expf(-2 * .pi * 100 / Float(rate))
        var sub: Float = 0
        for start in stride(from: 0, to: count, by: 8192) {
            try Task.checkCancellation()
            let n = min(count - start, 8192)
            buffer.frameLength = AVAudioFrameCount(n)
            if clip.split {
                // MPEG 5.1 A：L、R、C、LFE、Ls、Rs。低频也保留在前方以兼容立体声下混。
                for i in 0..<n {
                    let j = start + i
                    let low = input[1][j] * bass
                    sub += (low - sub) * alpha
                    dst[0][i] = 0.47 * input[2][j] * drums + 0.32 * input[4][j] * band + 0.31 * low
                    dst[1][i] = 0.47 * input[3][j] * drums + 0.32 * input[5][j] * band + 0.31 * low
                    dst[2][i] = 0.72 * input[0][j] * vocal
                    dst[3][i] = 0.18 * sub
                    dst[4][i] = 0.36 * input[4][j] * band
                    dst[5][i] = 0.36 * input[5][j] * band
                    if clip.kind == .six {
                        dst[0][i] += 0.29 * guitar * input[6][j] + 0.16 * piano * input[8][j]
                        dst[1][i] += 0.16 * guitar * input[7][j] + 0.29 * piano * input[9][j]
                        dst[4][i] += 0.38 * guitar * input[6][j]
                        dst[5][i] += 0.38 * piano * input[9][j]
                    }
                }
            } else {
                for channel in input.indices {
                    dst[channel].update(from: input[channel] + start, count: n)
                }
            }
            try file.write(from: buffer)
        }
        return result
    }
}

@MainActor
final class SystemSpatialAudio {
    let player = AVQueuePlayer()
    private let file: SystemSpatialFile
    private let looper: AVPlayerLooper

    init(file: SystemSpatialFile, volume: Float) {
        self.file = file
        let item = AVPlayerItem(url: file.url)
        item.allowedAudioSpatializationFormats = .monoStereoAndMultichannel
        player.volume = volume
        looper = AVPlayerLooper(player: player, templateItem: item)
        player.play()
    }

    var failed: Bool {
        player.status == .failed || player.currentItem?.status == .failed || looper.status == .failed
    }

    func stop() {
        player.pause()
        looper.disableLooping()
        player.removeAllItems()
    }
}
