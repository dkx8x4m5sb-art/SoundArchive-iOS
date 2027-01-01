import SwiftData
import XCTest
@testable import SoundArchive

/// 0.6 版没有账号归属或同步状态。使用磁盘文件验证升级，而非只在新库中构造空值。
private enum Version06 {
    @Model
    final class ArchiveRecord {
        var id: UUID
        var timestamp: Date
        var deviceID: String
        var deviceName: String
        var category: String
        var metric: String
        var value: Double
        var unit: String
        var source: String
        @Attribute(.unique) var dedupKey: String
        var payloadJSON: String

        init(id: UUID) {
            self.id = id
            timestamp = Date(timeIntervalSince1970: 1_700_000_000)
            deviceID = "demo"
            deviceName = "YY2963"
            category = "使用记录"
            metric = "duration"
            value = 10
            unit = "分钟"
            source = "your_headphones.db/yh_use_time"
            dedupKey = "old-record"
            payloadJSON = #"{"device_unique_id":"demo","start_time":1700000000000,"end_time":1700000600000}"#
        }
    }

    @Model
    final class ImportSession {
        var id: UUID
        var importedAt: Date
        var sourceName: String
        var recordCount: Int
        var duplicateCount: Int
        var warningsJSON: String

        init() {
            id = UUID()
            importedAt = Date()
            sourceName = "old.zip"
            recordCount = 1
            duplicateCount = 0
            warningsJSON = "[]"
        }
    }
}

@MainActor
final class ArchiveUpgradeTests: XCTestCase {
    func testVersion06FilesOpenWithOriginalRowsRequiringOwnerConfirmation() throws {
        let directory = try FixtureBuilder.makeTemporaryDirectory { _ in }
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("Upgrade.store")
        let originalID = UUID()
        try autoreleasepool {
            let container = try ModelContainer(for: Version06.ArchiveRecord.self, ArchiveDevice.self,
                                               Version06.ImportSession.self, configurations: ModelConfiguration(url: file))
            let context = ModelContext(container)
            context.insert(Version06.ArchiveRecord(id: originalID))
            context.insert(Version06.ImportSession())
            context.insert(ArchiveDevice(deviceID: "demo", name: "YY2963"))
            try context.save()
        }

        let container = try ModelContainer(for: ArchiveRecord.self, ArchiveDevice.self,
                                           ImportSession.self, SongPlay.self, configurations: ModelConfiguration(url: file))
        let context = ModelContext(container)
        let rows = try context.fetch(FetchDescriptor<ArchiveRecord>())
        let deviceList = try context.fetch(FetchDescriptor<ArchiveDevice>())
        let old = try XCTUnwrap(rows.first)
        XCTAssertEqual(rows.count, 1)
        XCTAssertEqual(old.id, originalID)
        XCTAssertEqual(old.dedupKey, "old-record")
        XCTAssertNil(old.syncOwnerID)
        XCTAssertNil(old.cloudSyncedAt)
        let groups = ArchiveOwnershipGroup.unassigned(rows, devices: deviceList)
        XCTAssertEqual(groups.first?.name, "WF-1000XM5")
        XCTAssertEqual(groups.first?.count, 1)
        let batch = try XCTUnwrap(context.fetch(FetchDescriptor<ImportSession>()).first)
        XCTAssertEqual(batch.sourceName, "old.zip")
        XCTAssertNil(batch.backupSchemaData)
        XCTAssertNil(batch.schemaOwnerID)
    }
}
