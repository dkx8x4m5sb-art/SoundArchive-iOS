import Foundation
import AVFAudio
import Accelerate
import CoreML
import CryptoKit


struct SeparationIssue: LocalizedError {
    let detail: String
    var errorDescription: String? { detail }
    init(_ detail: String) { self.detail = detail }
}

enum ModelIntegrity {
    static func check(_ file: URL, size expected: Int, sha: String) throws {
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
    case voice, bass, drums, band, guitar, piano

    var name: String { ["人声", "贝斯", "鼓组", "其他乐器", "吉他", "钢琴"][rawValue] }
    var layer: String { ["中置", "低频", "瞬态", "侧声与伴奏", "吉他", "钢琴"][rawValue] }
    var symbol: String { ["mic.fill", "speaker.wave.2.fill", "waveform", "music.note.list", "guitars.fill", "pianokeys"][rawValue] }
}

struct StageMix: Sendable {
    var levels: [Float] = [1, 1, 1, 1, 1, 1]
    var angles: [Double] = [0, -30, 28, 0, -108, 108]
    var heights = [Double](repeating: 0, count: 6)
    var distances = [Float](repeating: 1, count: 6)
    var sends = [Float](repeating: 1, count: 6)
    var solo: StagePart?
    var muted: Set<StagePart> = []

    func gain(_ part: StagePart) -> Float {
        if let solo { return solo == part ? levels[part.rawValue] : 0 }
        if muted.contains(part) { return 0 }
        return levels[part.rawValue]
    }

    // 同步的单声道声源。鼓组保留窄立体声，伴奏保持宽立体声。
    static let parts: [StagePart] = [.voice, .bass, .drums, .drums, .band, .band, .guitar, .guitar, .piano, .piano]
    func offset(_ channel: Int, width: Double) -> Double {
        let span = width / 2
        let stereo = [0.0, 0, -0.22, 0.22, -1.0, 1.0, -0.16, 0.16, -0.16, 0.16]
        return angles[Self.parts[channel].rawValue] + stereo[channel] * span
    }
}

final class ModelTransfer: NSObject, URLSessionDownloadDelegate {
    let progress: StemSeparator.Progress
    let size: Int
    init(size: Int, progress: @escaping StemSeparator.Progress) { self.size = size; self.progress = progress }
    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {}
    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didWriteData bytesWritten: Int64, totalBytesWritten total: Int64, totalBytesExpectedToWrite expected: Int64) {
        if total / 524288 != (total - bytesWritten) / 524288 {
            progress("下载模型", Double(total) / Double(size))
        }
    }
}

enum StemSeparator {
    typealias Progress = @Sendable (String, Double) -> Void

    static var hasModel: Bool { FileManager.default.fileExists(atPath: CoreMLStems.compiled.path) }

    static var hasSix: Bool { FileManager.default.fileExists(atPath: CoreMLStems.sixCompiled.path) }

    static func removeModel(six: Bool) {
        if six { try? FileManager.default.removeItem(at: CoreMLStems.sixCompiled); return }
        try? FileManager.default.removeItem(at: CoreMLStems.compiled)
        try? FileManager.default.removeItem(at: CoreMLStems.legacy)
    }

    private static func allocate(_ clip: SpatialClip, kind: SpatialClip.Kind) throws -> SpatialClip {
        guard clip.kind == .original, let first = clip.channels.first, first.frameLength > 0 else {
            throw LabError.separation
        }
        let buffers = try StageMix.parts.prefix(kind == .six ? 10 : 6).map { _ -> AVAudioPCMBuffer in
            guard let buffer = AVAudioPCMBuffer(pcmFormat: first.format, frameCapacity: first.frameLength) else {
                throw LabError.separation
            }
            buffer.frameLength = first.frameLength
            buffer.floatChannelData![0].update(repeating: 0, count: Int(first.frameLength))
            return buffer
        }
        return SpatialClip(buffers, title: clip.title, kind: kind)
    }

    static func separate(_ clip: SpatialClip, allowDownload: Bool, six: Bool = false,
                         progress: @escaping Progress) async throws -> SpatialClip {
        let compiled = six ? CoreMLStems.sixCompiled : CoreMLStems.compiled
        if !(six ? hasSix : hasModel) {
            guard allowDownload else { throw SeparationIssue("请先下载 Core ML 模型。") }
            progress("下载模型", 0)
            try await CoreMLStems.install(six: six, progress: progress)
        }
        try Task.checkCancellation()
        progress("加载 Core ML 模型", 0)
        let config = MLModelConfiguration()
        config.computeUnits = .cpuOnly
        let engine: MLModel
        do { engine = try MLModel(contentsOf: compiled, configuration: config) }
        catch {
            try? FileManager.default.removeItem(at: compiled)
            throw SeparationIssue("Core ML 加载失败 · " + String(error.localizedDescription.prefix(180)))
        }
        let result = try allocate(clip, kind: six ? .six : .model)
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
            progress("Core ML 分离声部", Double(base) / Double(total))
            let stems = try autoreleasepool {
                try CoreMLStems.predict(engine, left: samples(0), right: samples(clip.channels.count - 1), rate: rate, six: six)
            }
            try Task.checkCancellation()
            let order: [Int] = six ? [6, 2, 0, 4, 8, 10] : [6, 2, 0, 4]
            for index in order.indices {
                let first = order[index]
                let channel = [0, 1, 2, 4, 6, 8][index]
                try blend(stems[first], stems[first+1], into: result, channel: channel, start: start,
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
