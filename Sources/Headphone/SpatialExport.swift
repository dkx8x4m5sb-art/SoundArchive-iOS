import Foundation

/// 保留文件直到系统完成复制。撤销、写入失败及关闭页面时清理整个临时目录。
final class SpatialExport: Identifiable, Sendable {
    let id = UUID()
    private let directory: URL
    let url: URL

    private init(title: String) throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("SoundArchive-\(id)", isDirectory: true)
        let excluded = CharacterSet.controlCharacters.union(CharacterSet(charactersIn: "/:\\"))
        let clean = title.components(separatedBy: excluded).joined(separator: " ")
            .trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: ".")))
        let stem = String(String.UnicodeScalarView(clean.unicodeScalars.prefix(42)))
        directory = folder
        url = folder.appendingPathComponent((stem.isEmpty ? "Sound Archive" : stem) + " - 双耳混音.wav")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
    }

    deinit { try? FileManager.default.removeItem(at: directory) }

    /// 播放和导出共用 SpatialMixer。导出时中立朝向，不录制头部动作或监听音量。
    static func render(_ clip: SpatialClip, settings: SpatialSettings, orbit: Bool = false,
                       progress: @Sendable (Double) -> Void = { _ in }) throws -> SpatialExport {
        try Task.checkCancellation()
        let bank = try KEMAR(rate: clip.rate)
        let mixer = try SpatialMixer(clip: clip, bank: bank)
        var scene = settings.forExport()
        let rotate = orbit && clip.kind == .demo
        mixer.orient(scene)
        let total = mixer.frames + mixer.tailFrames(for: scene)
        let result = try SpatialExport(title: clip.title)
        // 分块写入 24 位小端 PCM，内存开销不随曲长增长。
        let rate = UInt32(clip.rate.rounded())
        let length = UInt32(total * 6)
        var header = Data("RIFF".utf8)
        func put<T: FixedWidthInteger>(_ value: T) {
            withUnsafeBytes(of: value.littleEndian) { header.append(contentsOf: $0) }
        }
        put(length + 36)
        header.append(contentsOf: "WAVEfmt ".utf8)
        put(UInt32(16)); put(UInt16(1)); put(UInt16(2))
        put(rate); put(rate * 6); put(UInt16(6)); put(UInt16(24))
        header.append(contentsOf: "data".utf8)
        put(length)
        try header.write(to: result.url)
        let file = try FileHandle(forWritingTo: result.url)
        try file.seekToEnd()
        let count = rotate ? KEMAR.block : 4096
        let left = FloatBlock(count), right = FloatBlock(count)
        var bytes = Data(count: count * 6)
        var last = -1
        for offset in stride(from: 0, to: total, by: count) {
            try Task.checkCancellation()
            if rotate {
                scene.center = settings.center + SpatialClip.orbitAngle(at: Double(min(offset, mixer.frames)) / mixer.rate)
                mixer.orient(scene)
            }
            let n = min(count, total - offset)
            mixer.render(left.p, right.p, count: n)
            bytes.withUnsafeMutableBytes { (raw: UnsafeMutableRawBufferPointer) in
                for i in 0..<n {
                    for channel in 0...1 {
                        let sample = channel == 0 ? left.p[i] : right.p[i]
                        let value = Int32((sample * 8388607).rounded())
                        let base = 6 * i + 3 * channel
                        raw[base] = UInt8(truncatingIfNeeded: value)
                        raw[base + 1] = UInt8(truncatingIfNeeded: value >> 8)
                        raw[base + 2] = UInt8(truncatingIfNeeded: value >> 16)
                    }
                }
            }
            try file.write(contentsOf: bytes.prefix(n * 6))
            let percent = (offset + n) * 100 / total
            if percent > last {
                progress(Double(percent) / 100)
                last = percent
            }
        }
        try file.close()
        try Task.checkCancellation()
        return result
    }
}
