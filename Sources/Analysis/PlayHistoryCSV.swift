import Foundation

extension MusicEvent {
    /// Apple Music 的播放活动文件和带明确单位的本机导出表。仅保留歌曲字段。
    static func parseCSV(_ data: Data) throws -> [MusicEvent] {
        guard var text = String(data: data, encoding: .utf8) else { throw CocoaError(.fileReadCorruptFile) }
        if text.first == "\u{FEFF}" { text.removeFirst() }
        let iso = ISO8601DateFormatter()
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let local = DateFormatter()
        local.locale = Locale(identifier: "en_US_POSIX")
        local.dateFormat = "yyyy-MM-dd HH:mm:ss"
        var result = [MusicEvent]()
        var seen = Set<String>()
        var columns = [String: Int]()
        var row = [String]()
        var field = ""
        var quoted = false
        var cursor = text.makeIterator()
        var next = cursor.next()
        func consume() {
            defer { row.removeAll(keepingCapacity: true) }
            if columns.isEmpty {
                for (index, name) in row.enumerated() {
                    let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !trimmed.isEmpty { columns[trimmed] = index }
                }
                return
            }
            func read(_ keys: String...) -> String {
                for key in keys {
                    if let index = columns[key], row.indices.contains(index), !row[index].isEmpty { return row[index] }
                }
                return ""
            }
            let title = read("Song Name", "Track Name", "歌曲名", "歌名")
            let stamp = read("Event Start Timestamp", "播放时间")
            let duration = Double(read("Play Duration Milliseconds", "播放时长毫秒")).map { $0 / 1000 }
                ?? Double(read("播放时长秒")) ?? 0
            guard !title.isEmpty, duration > 0, duration <= 86400,
                  let date = iso.date(from: stamp) ?? fractional.date(from: stamp) ?? local.date(from: stamp) else { return }
            let artist = read("Artist Name", "Artist", "歌手")
            let album = read("Album Name", "Album", "专辑")
            let source = columns["Event Start Timestamp"] == nil ? "本地 CSV" : "Apple Music"
            let key = "\(source)|\(date.timeIntervalSince1970)|\(artist)|\(title)|\(duration)"
            guard seen.insert(key).inserted else { return }
            result.append(MusicEvent(id: key, date: date, title: title, artist: artist, album: album,
                                     seconds: duration, source: source, device: "未标明设备"))
        }
        while let char = next {
            next = cursor.next()
            if char == "\"" {
                if quoted && next == "\"" { field.append(char); next = cursor.next() }
                else { quoted.toggle() }
            } else if !quoted && (char == "," || char.isNewline) {
                row.append(field)
                field = ""
                if char.isNewline { consume() }
            } else { field.append(char) }
        }
        guard !quoted else { throw CocoaError(.fileReadCorruptFile) }
        if !row.isEmpty || !field.isEmpty { row.append(field); consume() }
        return result
    }
}
