import XCTest
import SwiftData
@testable import SoundArchive

final class DeviceMusicTests: XCTestCase {
    func testDeviceValuesAreReadBackAndCapabilityGated() {
        var settings = DeviceSettings()
        XCTAssertTrue(settings.request(.chat, value: 0).isEmpty)
        settings.functions = [0xfc,0xe2,0xff,0xf1,0xe7]
        XCTAssertFalse(settings.queries.contains([0xe6,0]))
        _ = settings.receive([0xf7,12,1,1])
        XCTAssertEqual(settings.request(.chat, value: 0), [[0xf8,12,0,1],[0xf6,12]])
        XCTAssertFalse(settings.enabled(.chat))
        _ = settings.receive([0xf9,12,0,1])
        XCTAssertTrue(settings.enabled(.chat))
        XCTAssertNil(settings.pending)
        _ = settings.receive([0xe7,1,0])
        XCTAssertFalse(settings.enabled(.dsee))
        XCTAssertEqual(settings.request(.dsee, value: 1).first, [0xe8,1,1])
        _ = settings.receive([0xe9,1,1])
        XCTAssertTrue(settings.enabled(.dsee))
        _ = settings.receive([0xf7,1,0])
        XCTAssertTrue(settings.enabled(.pause))
        _ = settings.receive([0xf7,15,1])
        XCTAssertEqual(settings.request(.gestures, value: 0).first, [0xf8,15,0])
    }

    func testMultipointSlotAndScopedConfirmation() {
        var state = DeviceSettings()
        state.functions = [0xd3,0x90]
        let slot: [UInt8] = [0xd1,0xd3,0,1,18] + Array("MULTIPOINT_SETTING".utf8)
        XCTAssertEqual(state.receive(slot), [[0xd6,0xd3]])
        _ = state.receive([0xd7,0xd3,0,1])
        XCTAssertTrue(state.receive([0x99,0,7,1]).isEmpty)
        XCTAssertEqual(state.request(.multipoint, value: 0)[1], [0xd8,0xd3,0,0])
        XCTAssertEqual(state.receive([0x99,0,7,1]), [[0x98,0,7,1]])
        XCTAssertTrue(state.receive([0x99,0,0x40,1]).isEmpty)
        _ = state.receive([0xd9,0xd3,0,0])
        XCTAssertNil(state.pending)
    }

    func testTouchPreservesOtherEarAndRejectsTruncation() {
        let data: [UInt8] = [0xf1,3,2, 0,0,0x35,2, 0x35,1,1,1,0x43,0,2,2,1,2, 0xff,1,0,0,0,
                            1,0,0x20,1,0x20,1,0,0,0x20]
        for i in 0..<data.count { XCTAssertTrue(DeviceSettings.touchChoices(Array(data.prefix(i))).isEmpty) }
        var settings = DeviceSettings()
        settings.functions = [0xf3]
        _ = settings.receive(data)
        _ = settings.receive([0xf7,3,2,0x35,0x20])
        XCTAssertTrue(settings.request(.touch, value: 0, side: 0).isEmpty)
        XCTAssertEqual(settings.request(.touch, value: 0xff, side: 0).first, [0xf8,3,2,0xff,0x20])
    }

    func testCSVHistoryHandlesQuotesTimeUnitsAndMissingFields() throws {
        let csv = "\u{feff}Song Name,Artist Name,Event Start Timestamp,Play Duration Milliseconds\r\n\"A, \"\"B\"\"\",X,2026-12-31T18:00:00.000Z,42000\r\n"
        let plays = try MusicEvent.parseCSV(Data(csv.utf8))
        XCTAssertEqual(plays.first?.title, "A, \"B\"")
        XCTAssertEqual(plays.first?.seconds, 42)
        XCTAssertEqual(plays.first?.source, "Apple Music")
        let table = "歌曲名,歌手,专辑,播放时间,播放时长秒\nA,X,Y,2026-12-31 18:30:00,75\nB,X,Y,2026-12-31 18:30:00,"
        let rows = try MusicEvent.parseCSV(Data(table.utf8))
        XCTAssertEqual(rows.count, 1)
        XCTAssertEqual(rows.first?.seconds, 75)
        XCTAssertThrowsError(try MusicEvent.parseCSV(Data("\"broken".utf8)))
    }

    @MainActor
    func testSongHistoryAndRepeatedImport() async throws {
        let data = Data(#"""
        [{"ts":"2026-05-03T12:30:00Z","ms_played":180000,"master_metadata_track_name":"A","master_metadata_album_artist_name":"X"},
         {"endTime":"2026-05-02 18:00","msPlayed":60000,"trackName":"B","artistName":"X"},
         {"endTime":"2026-05-02 18:00","msPlayed":60000,"trackName":"B","artistName":"X"},
         {"endTime":"2026-01-01 18:00","msPlayed":30000,"trackName":"C","artistName":"Y"},
         {"endTime":"2026-05-03 18:00","msPlayed":0,"trackName":"D","artistName":"Y"}]
        """#.utf8)
        let plays = try MusicEvent.parse(data)
        XCTAssertEqual(plays.count, 3)
        let report = MusicReport(plays, dimension: .artist, days: 7, source: "Spotify")
        XCTAssertEqual(report.ranks.first?.id, "X")
        XCTAssertEqual(report.seconds, 240)
        XCTAssertEqual(report.unique, 2)
        let container = try ModelContainer(for: SongPlay.self, configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".json")
        try data.write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        let library = MusicLibrary()
        let count = try await library.load(file, in: container)
        let duplicate = try await library.load(file, in: container)
        XCTAssertEqual(count, 3)
        XCTAssertEqual(duplicate, 0)
        try await library.clear(container)
        let empty = try await library.report(container, dimension: .track, days: 0, source: "")
        XCTAssertEqual(empty.count, 0)
    }
}
