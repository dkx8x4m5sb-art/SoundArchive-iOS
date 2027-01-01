import Foundation
import SwiftData

@Model
final class SongPlay {
    @Attribute(.unique) var key: String
    var date: Date
    var title: String
    var artist: String
    var album: String
    var seconds: Double
    var source: String
    var device: String

    init(_ event: MusicEvent) {
        key = event.id
        date = event.date
        title = event.title
        artist = event.artist
        album = event.album
        seconds = event.seconds
        source = event.source
        device = event.device
    }

    var event: MusicEvent {
        MusicEvent(id: key, date: date, title: title, artist: artist, album: album,
                   seconds: seconds, source: source, device: device)
    }
}

struct MusicEvent: Sendable, Identifiable {
    var id: String
    var date: Date
    let title: String
    let artist: String
    let album: String
    var seconds: Double
    let source: String
    let device: String

    static func parse(_ data: Data) throws -> [Self] {
        let records = try JSONSerialization.jsonObject(with: data) as? [[String: Any]] ?? []
        let iso = ISO8601DateFormatter()
        let simple = DateFormatter()
        simple.locale = Locale(identifier: "en_US_POSIX")
        simple.timeZone = TimeZone(secondsFromGMT: 0)
        simple.dateFormat = "yyyy-MM-dd HH:mm"
        var result = [Self]()
        var seen = Set<String>()
        for row in records {
            guard let title = (row["master_metadata_track_name"] ?? row["trackName"]) as? String,
                  !title.isEmpty, let time = (row["ts"] ?? row["endTime"]) as? String,
                  let end = iso.date(from: time) ?? simple.date(from: time),
                  let ms = (row["ms_played"] ?? row["msPlayed"]) as? NSNumber,
                  ms.doubleValue > 0, ms.doubleValue <= 86_400_000 else { continue }
            let seconds = ms.doubleValue / 1000
            let artist = (row["master_metadata_album_artist_name"] ?? row["artistName"]) as? String ?? ""
            let album = row["master_metadata_album_album_name"] as? String ?? ""
            let key = "spotify|\(end.timeIntervalSince1970)|\(artist)|\(title)|\(seconds)"
            guard seen.insert(key).inserted else { continue }
            result.append(Self(id: key, date: end.addingTimeInterval(-seconds), title: title, artist: artist,
                               album: album, seconds: seconds, source: "Spotify", device: "未标明设备"))
        }
        return result
    }
}

struct MusicReport: Sendable {
    enum Dimension: String, CaseIterable, Sendable {
        case track = "歌曲", artist = "歌手", album = "专辑", hour = "时段", device = "设备"
    }
    struct Rank: Identifiable, Sendable {
        let id: String
        let seconds: Double
        let plays: Int
    }
    let recent: [MusicEvent]
    let ranks: [Rank]
    let seconds: Double
    let unique: Int
    let count: Int

    init(_ events: [MusicEvent], dimension: Dimension, days: Int, source: String, calendar: Calendar = .current) {
        let items = events.filter { source.isEmpty || $0.source == source }.sorted { $0.date > $1.date }
        let latest = items.first?.date ?? .now
        let cutoff = days == 0 ? Date.distantPast :
            calendar.date(byAdding: .day, value: 1 - days, to: calendar.startOfDay(for: latest)) ?? latest
        let filtered = items.filter { $0.date >= cutoff }
        recent = Array(filtered.prefix(50))
        count = filtered.count
        seconds = filtered.reduce(0) { $0 + $1.seconds }
        unique = Set(filtered.map { [$0.title, $0.artist] }).count
        let groups = Dictionary(grouping: filtered) { item -> String in
            switch dimension {
            case .track: return item.title + (item.artist.isEmpty ? "" : " · " + item.artist)
            case .artist: return item.artist.isEmpty ? "未知歌手" : item.artist
            case .album: return item.album.isEmpty ? "未知专辑" : item.album
            case .hour:
                let start = calendar.component(.hour, from: item.date) / 4 * 4
                return String(format: "%02d:00 – %02d:00", start, start + 4)
            case .device: return item.device
            }
        }
        ranks = groups.map { name, records in
            Rank(id: name, seconds: records.reduce(0) { $0 + $1.seconds }, plays: records.count)
        }.sorted { $0.seconds == $1.seconds ? $0.id < $1.id : $0.seconds > $1.seconds }
    }
}

actor MusicLibrary {
    static let shared = MusicLibrary()

    func save(_ item: MusicEvent, in container: ModelContainer) throws {
        let work = ModelContext(container)
        let id = item.id
        if let previous = try work.fetch(FetchDescriptor<SongPlay>(predicate: #Predicate { $0.key == id })).first {
            previous.seconds = max(item.seconds, previous.seconds)
        } else { work.insert(SongPlay(item)) }
        try work.save()
    }

    func load(_ url: URL, in container: ModelContainer) throws -> Int {
        let local = try PickedFile.materialize(url)
        defer { try? FileManager.default.removeItem(at: local) }
        guard let size = try local.resourceValues(forKeys: [.fileSizeKey]).fileSize, size <= 64 * 1024 * 1024 else {
            throw CocoaError(.fileReadTooLarge)
        }
        let data = try Data(contentsOf: local)
        let events = local.pathExtension.lowercased() == "csv" ? try MusicEvent.parseCSV(data) : try MusicEvent.parse(data)
        guard !events.isEmpty else { throw CocoaError(.fileReadCorruptFile) }
        let work = ModelContext(container)
        var query = FetchDescriptor<SongPlay>()
        query.propertiesToFetch = [\.key]
        let known = Set(try work.fetch(query).map(\.key))
        var count = 0
        for event in events where !known.contains(event.id) {
            work.insert(SongPlay(event))
            count += 1
        }
        try work.save()
        return count
    }

    func report(_ container: ModelContainer, dimension: MusicReport.Dimension, days: Int, source: String) throws -> MusicReport {
        let work = ModelContext(container)
        return MusicReport(try work.fetch(FetchDescriptor<SongPlay>()).map(\.event),
                           dimension: dimension, days: days, source: source)
    }

    func clear(_ container: ModelContainer) throws {
        let work = ModelContext(container)
        try work.delete(model: SongPlay.self)
        try work.save()
    }
}
