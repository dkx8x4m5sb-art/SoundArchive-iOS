import AVFAudio
import Foundation

struct AudioImportFailure: LocalizedError {
    let reason: String
    var errorDescription: String? { reason }
    init(_ text: String) { reason = text }
    init(_ stage: String, _ error: Error) {
        let e = error as NSError
        if e.domain == NSCocoaErrorDomain && e.code == NSFileWriteOutOfSpaceError {
            reason = "存储空间不足，无法创建试听副本。请清理一些空间后重试。"
        } else {
            // Avoid exposing user paths, track titles or provider-specific metadata.
            reason = "\(stage)（\(e.domain) \(e.code)）"
        }
    }
}

extension SpatialClip {
    static func importDocument(_ source: URL) throws -> SpatialClip {
        let local: URL
        do { local = try PickedFile.materialize(source, shortName: true) }
        catch { throw AudioImportFailure("无法读取文件。请在「文件」中下载到本机后重试", error) }
        defer { try? FileManager.default.removeItem(at: local) }
        try Task.checkCancellation()
        let clip = try load(local)
        return SpatialClip(clip.channels, title: source.deletingPathExtension().lastPathComponent, notice: clip.notice)
    }

    static func load(_ url: URL) throws -> SpatialClip {
        let access = url.startAccessingSecurityScopedResource()
        defer { if access { url.stopAccessingSecurityScopedResource() } }
        let signature: Data
        do {
            let handle = try FileHandle(forReadingFrom: url)
            defer { try? handle.close() }
            signature = try handle.read(upToCount: 4) ?? Data()
        } catch { throw AudioImportFailure("文件读取失败，请先下载到本机", error) }
        guard !signature.isEmpty else { throw AudioImportFailure("文件为空，请重新下载。") }
        let flac = url.pathExtension.lowercased() == "flac" || signature == Data("fLaC".utf8)
        if signature == Data("DSD ".utf8) || signature == Data("FRM8".utf8) {
            throw AudioImportFailure("检测到 DSD 文件。请先转换为 PCM 编码的 FLAC 或 WAV。")
        }
        if flac && url.withUnsafeFileSystemRepresentation({ sa_flac_has_dop($0) != 0 }) {
            throw AudioImportFailure("检测到 DoP 封装的 DSD。为避免噪声已停止导入，请使用 PCM 编码的 FLAC 或 WAV。")
        }
        do {
            return try systemDecode(url, requireComplete: flac)
        } catch is CancellationError { throw CancellationError() }
        catch {
            try Task.checkCancellation()
            guard flac else {
                if let issue = error as? AudioImportFailure { throw issue }
                throw AudioImportFailure("系统无法解码此音频，请确认格式和文件完整性", error)
            }
            guard signature == Data("fLaC".utf8) || signature.starts(with: "ID3".utf8) ||
                  signature == Data("OggS".utf8) else {
                throw AudioImportFailure("文件扩展名为 FLAC，但没有识别到 FLAC 文件头。请使用播放器导出的无保护音频，改后缀无法转换格式。")
            }
            do { return try fallbackFLAC(url) }
            catch is CancellationError { throw CancellationError() }
            catch let issue as AudioImportFailure { throw issue }
            catch { throw AudioImportFailure("FLAC 备用解码或转换失败", error) }
        }
    }

    // Write sequential blocks to a private CAF only when Core Audio couldn't read the source.
    // Finalizing the file also gives an accurate length for streams without a sample count.
    static func fallbackFLAC(_ url: URL) throws -> SpatialClip {
        var rate: UInt32 = 0, channels: UInt32 = 0
        var total: UInt64 = 0
        guard let reader = url.withUnsafeFileSystemRepresentation({ path in
            sa_flac_open(path, &rate, &channels, &total)
        }) else { throw AudioImportFailure("两种解码器都无法读取 FLAC 文件头。请检查文件是否完整。") }
        defer { sa_flac_close(reader) }
        guard (1...2).contains(channels) else {
            throw AudioImportFailure("此 FLAC 为 \(channels) 声道。请使用单声道或双声道版本。")
        }
        guard (8000...384000).contains(rate),
              let format = AVAudioFormat(standardFormatWithSampleRate: Double(rate), channels: channels),
              let block = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 8192),
              let output = block.floatChannelData else {
            throw AudioImportFailure("无法准备 FLAC 音频缓冲区（\(rate) Hz）。")
        }
        let scratch = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".caf")
        defer { try? FileManager.default.removeItem(at: scratch) }
        let limit = UInt64(rate) * 600
        var decoded: UInt64 = 0
        var samples = [Float](repeating: 0, count: Int(block.frameCapacity * channels))
        do {
            let writer = try AVAudioFile(forWriting: scratch, settings: format.settings)
            defer { writer.close() }
            while decoded < limit {
                try Task.checkCancellation()
                let requested = min(block.frameCapacity, UInt32(limit - decoded))
                let n = sa_flac_read(reader, &samples, requested)
                if n == 0 { break }
                block.frameLength = n
                for channel in 0..<Int(channels) {
                    for i in 0..<Int(n) { output[channel][i] = samples[i * Int(channels) + channel] }
                }
                try writer.write(from: block)
                decoded += UInt64(n)
            }
        }
        guard decoded > 0 else { throw AudioImportFailure("FLAC 文件头可读，但没有解码出声音。请检查文件是否完整。") }
        guard decoded >= min(total, limit) else {
            throw AudioImportFailure("FLAC 数据不完整，仅读到 \(decoded / UInt64(rate)) 秒。请重新下载后重试。")
        }
        try Task.checkCancellation()
        let clip = try systemDecode(scratch, requireComplete: true)
        let preview = total > limit || (total == 0 && decoded == limit)
        let note = preview ? "音频较长，仅载入前 10 分钟。" : "已使用备用 FLAC 解码器。"
        return SpatialClip(clip.channels, title: url.deletingPathExtension().lastPathComponent, notice: note + clip.notice)
    }
}
