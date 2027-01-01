import Foundation
import AVFAudio
import Accelerate
import Demucs
import CryptoKit
import Metal

struct SeparationIssue: LocalizedError {
    let detail: String
    var errorDescription: String? { detail }
    init(_ detail: String) { self.detail = detail }
}

enum ModelIntegrity {
    static let size = 84_030_696
    static let digest = "8193504cdfb3943adaf039b8acb524a46e87ebf232c383ac7a32c80a6578423e"

    static func check(_ file: URL, size expected: Int = size, sha: String = digest) throws {
        guard try file.resourceValues(forKeys: [.fileSizeKey]).fileSize == expected else {
            throw SeparationIssue("模型文件大小不符，请重新下载。")
        }
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        var hash = SHA256()
        while let data = try handle.read(upToCount: 1048576), !data.isEmpty {
            try Task.checkCancellation()
            hash.update(data: data)
        }
        guard hash.finalize().map({ String(format: "%02x", $0) }).joined() == sha else {
            throw SeparationIssue("模型完整性校验失败，请重新下载。")
        }
    }
}

enum StagePart: Int, CaseIterable, Sendable {
    case voice, bass, drums, band

    var name: String { ["人声", "贝斯", "鼓组", "其他乐器"][rawValue] }
    var layer: String { ["中置", "低频", "瞬态", "侧声与伴奏"][rawValue] }
    var symbol: String { ["mic.fill", "guitars.fill", "drum.fill", "pianokeys"][rawValue] }
}

struct StageMix: Sendable {
    var levels: [Float] = [1, 1, 1, 1]
    var angles: [Double] = [0, -30, 28, 0]
    var solo: StagePart?

    func gain(_ part: StagePart) -> Float {
        if let solo, solo != part { return 0 }
        return levels[part.rawValue]
    }

    // 六个同步的单声道声源。鼓组保留窄立体声，伴奏保持宽立体声。
    static let parts: [StagePart] = [.voice, .bass, .drums, .drums, .band, .band]
    func offset(_ channel: Int, width: Double) -> Double {
        let span = width / 2
        let stereo = [0.0, 0, -0.22, 0.22, -1.0, 1.0]
        return angles[Self.parts[channel].rawValue] + stereo[channel] * span
    }
}

private final class ModelTransfer: NSObject, URLSessionDownloadDelegate {
    let progress: StemSeparator.Progress
    init(progress: @escaping StemSeparator.Progress) { self.progress = progress }
    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {}
    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didWriteData bytesWritten: Int64, totalBytesWritten total: Int64, totalBytesExpectedToWrite expected: Int64) {
        if total / 524288 != (total - bytesWritten) / 524288 {
            progress("下载模型", Double(total) / Double(ModelIntegrity.size))
        }
    }
}

enum StemSeparator {
    typealias Progress = @Sendable (String, Double) -> Void

    private static let configure: Void = {
        let root = URL.cachesDirectory.appendingPathComponent("SpatialModels", isDirectory: true)
        DemucsEngine.configureCacheDirectory(root)
    }()

    static var hasModel: Bool {
        _ = configure
        return DemucsEngine.isDownloaded(.fourStem)
    }

    static func removeModel() {
        _ = configure
        DemucsEngine.deleteDownload(.fourStem)
    }

    private static func allocate(_ clip: SpatialClip, kind: SpatialClip.Kind) throws -> SpatialClip {
        guard clip.kind == .original, let first = clip.channels.first, first.frameLength > 0 else {
            throw LabError.separation
        }
        let buffers = try StageMix.parts.map { _ -> AVAudioPCMBuffer in
            guard let buffer = AVAudioPCMBuffer(pcmFormat: first.format, frameCapacity: first.frameLength) else {
                throw LabError.separation
            }
            buffer.frameLength = first.frameLength
            buffer.floatChannelData![0].update(repeating: 0, count: Int(first.frameLength))
            return buffer
        }
        return SpatialClip(buffers, title: clip.title, kind: kind)
    }

    /// 按片段推理，不把整首歌的八路浮点数组同时送过 Swift / Rust 接口。
    static func separate(_ clip: SpatialClip, allowDownload: Bool,
                         progress: @escaping Progress) async throws -> SpatialClip {
        let cached = hasModel
        if !cached {
            guard allowDownload else { throw DemucsError.notDownloaded(modelID: "htdemucs") }
            let url = URL(string: "https://huggingface.co/set-soft/audio_separation/resolve/939723568b2dca203e61cc7294317ba38549964f/Demucs/htdemucs.safetensors?download=true")!
            progress("下载模型", 0)
            let (temp, response) = try await URLSession.shared.download(from: url, delegate: ModelTransfer(progress: progress))
            defer { try? FileManager.default.removeItem(at: temp) }
            guard (response as? HTTPURLResponse)?.statusCode == 200 else {
                throw SeparationIssue("模型下载未返回完整文件，请检查网络。")
            }
            progress("校验模型", 0)
            try ModelIntegrity.check(temp)
            let root = URL.cachesDirectory.appendingPathComponent("SpatialModels", isDirectory: true)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            try Task.checkCancellation()
            try FileManager.default.moveItem(at: temp, to: root.appendingPathComponent("htdemucs.safetensors"))
        }
        try Task.checkCancellation()
        progress("校验模型", 0)
        guard let file = DemucsEngine.downloadedFileURL(for: .fourStem) else {
            throw SeparationIssue("找不到下载的四声部模型，请重新下载。")
        }
        do { if cached { try ModelIntegrity.check(file) } }
        catch let issue as SeparationIssue {
            removeModel()
            throw issue
        }
        guard MTLCreateSystemDefaultDevice() != nil else {
            throw SeparationIssue("当前设备无法使用 Metal 推理。")
        }
        progress("加载模型", 0)
        let engine = DemucsEngine()
        do { try await engine.load(.fourStem) }
        catch { throw SeparationIssue("模型加载失败 · " + String(error.localizedDescription.prefix(180))) }
        try Task.checkCancellation()
        let result = try allocate(clip, kind: .model)
        let total = Int(clip.channels[0].frameLength)
        let rate = Int(clip.channels[0].format.sampleRate.rounded())
        let overlap = rate
        var start = 0
        while start < total {
            try Task.checkCancellation()
            let end = min(total, start + 7 * rate)
            let base = start
            let count = end - start
            func samples(_ channel: Int) -> [Float] {
                let data = clip.channels[channel].floatChannelData![0] + base
                return Array(UnsafeBufferPointer(start: data, count: count))
            }
            let stems: [Stem]
            do {
                stems = try await engine.separate(left: samples(0), right: samples(clip.channels.count - 1),
                                                  sampleRate: UInt32(rate)) { event in
                    progress("分离声部", (Double(base) + event.fraction * Double(count)) / Double(total))
                }
            } catch {
                throw SeparationIssue("第 " + String(start / rate) + " 秒推理失败 · " + String(error.localizedDescription.prefix(180)))
            }
            try Task.checkCancellation()
            for (index, kind) in [StemKind.vocals, .bass, .drums, .other].enumerated() {
                guard let stem = stems.first(where: { $0.kind == kind }),
                      stem.left.count == count, stem.right.count == count else { throw SeparationIssue("模型返回的声部或采样帧数不完整。") }
                let channel = [0, 1, 2, 4][index]
                try blend(stem.left, stem.right, into: result, channel: channel, start: start,
                          overlap: start == 0 ? 0 : overlap)
            }
            if end == total { break }
            start = end - overlap
        }
        return result
    }

    static func blend(_ left: [Float], _ right: [Float], into result: SpatialClip,
                      channel: Int, start: Int, overlap: Int) throws {
        let l = result.channels[channel].floatChannelData![0] + start
        let r = result.channels[channel + 1].floatChannelData![0] + start
        for i in left.indices {
            guard left[i].isFinite, right[i].isFinite else { throw SeparationIssue("模型推理产生了无效采样值。") }
            let weight = i < overlap ? Float(i) / Float(overlap) : 1
            if channel < 2 {
                l[i] += ((left[i] + right[i]) * 0.5 - l[i]) * weight
            } else {
                l[i] += (left[i] - l[i]) * weight
                r[i] += (right[i] - r[i]) * weight
            }
        }
    }

    /// 无需模型。左右声道的和差频谱用于估计中置成分，谱通量估计瞬态。
    /// 每一路掩码只取剩余能量，最后保留左右残差，未空间化时可重构输入。
    static func quick(_ clip: SpatialClip, progress: Progress) throws -> SpatialClip {
        let result = try allocate(clip, kind: .quick)
        let left = clip.channels[0].floatChannelData![0]
        let right = clip.channels[clip.channels.count - 1].floatChannelData![0]
        let out = result.channels.map { $0.floatChannelData![0] }
        let length = Int(clip.channels[0].frameLength)
        let rate = Float(clip.channels[0].format.sampleRate)
        let n = 1024, hop = n / 2
        guard let forward = vDSP_DFT_zop_CreateSetup(nil, vDSP_Length(n), .FORWARD) else { throw LabError.separation }
        defer { vDSP_DFT_DestroySetup(forward) }
        guard let inverse = vDSP_DFT_zop_CreateSetup(nil, vDSP_Length(n), .INVERSE) else { throw LabError.separation }
        defer { vDSP_DFT_DestroySetup(inverse) }
        let window = (0..<n).map { sinf(.pi * (Float($0) + 0.5) / Float(n)) }
        let zero = [Float](repeating: 0, count: n)
        var mid = zero, side = zero, mr = zero, mi = zero, sr = zero, si = zero
        var running = zero, re = zero, im = zero, time = zero, discard = zero
        var voice = zero, bass = zero, transient = zero
        for start in stride(from: -hop, to: length, by: hop) {
            try Task.checkCancellation()
            if start % (hop * 128) == 0 { progress("分析频谱", Double(start) / Double(length)) }
            for i in 0..<n {
                let j = start + i
                guard j >= 0, j < length else { mid[i] = 0; side[i] = 0; continue }
                mid[i] = (left[j] + right[j]) * 0.5 * window[i]
                side[i] = (left[j] - right[j]) * 0.5 * window[i]
            }
            vDSP_DFT_Execute(forward, mid, zero, &mr, &mi)
            vDSP_DFT_Execute(forward, side, zero, &sr, &si)
            for i in 0..<n {
                let hz = Float(min(i, n - i)) * rate / Float(n)
                let power = mr[i] * mr[i] + mi[i] * mi[i]
                let spatial = sr[i] * sr[i] + si[i] * si[i]
                let central = power / (power + 3 * spatial + 1e-8)
                let onset = max(0, (power - 1.6 * running[i]) / (power + 1e-8))
                running[i] += (power - running[i]) * 0.28
                bass[i] = min(1, max(0, (210 - hz) / 110))
                transient[i] = (1 - bass[i]) * onset * 0.88
                let presence = min(1, max(0, (6200 - hz) / 1800))
                voice[i] = max(0, 1 - bass[i] - transient[i]) * central * presence
            }
            for part in 0..<3 {
                let mask = part == 0 ? voice : (part == 1 ? bass : transient)
                for i in 0..<n { re[i] = mr[i] * mask[i]; im[i] = mi[i] * mask[i] }
                vDSP_DFT_Execute(inverse, re, im, &time, &discard)
                for i in max(0, -start)..<min(n, length - start) {
                    out[part][start + i] += time[i] * window[i] / Float(n)
                }
            }
        }
        for i in 0..<length {
            let shared = out[0][i] + out[1][i] + out[2][i]
            out[3][i] = out[2][i]
            out[4][i] = left[i] - shared
            out[5][i] = right[i] - shared
        }
        return result
    }
}
