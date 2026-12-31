import XCTest
import SwiftData
import SQLite3
@testable import SoundArchive

@MainActor
final class CloudAlignmentTests: XCTestCase {
    private var container: ModelContainer!
    private var context: ModelContext!

    override func setUp() async throws {
        try await super.setUp()
        let configuration = ModelConfiguration(isStoredInMemoryOnly: true)
        container = try ModelContainer(
            for: ArchiveRecord.self, ArchiveDevice.self, ImportSession.self,
            configurations: configuration
        )
        context = ModelContext(container)
    }

    override func tearDown() async throws {
        context = nil
        container = nil
        try await super.tearDown()
    }

    // MARK: - 云端格式识别与 SQLite 导入

    func testDetectsCloudBackupFormatByHeader() {
        let sqlite = Data("SQLite format 3\u{0}".utf8) + Data(repeating: 0, count: 32)
        XCTAssertEqual(CloudBackupImportService.format(of: sqlite), .sqlite)
        let realm = Data("T-DB".utf8) + Data(repeating: 0, count: 32)
        XCTAssertEqual(CloudBackupImportService.format(of: realm), .realm)
        XCTAssertEqual(CloudBackupImportService.format(of: Data("garbage".utf8)), .unknown)
    }

    func testImportsSQLiteCloudBackupAndDeduplicates() throws {
        let directory = try FixtureBuilder.makeTemporaryDirectory { _ in }
        defer { try? FileManager.default.removeItem(at: directory) }
        let databases = try FixtureBuilder.makeBackupLayout(root: directory, logRows: 3, useTimeRows: 2)
        let mainURL = databases.first { $0.lastPathComponent == "sl_main_data_repository.db" }!
        let data = try Data(contentsOf: mainURL)

        let service = CloudBackupImportService()
        let first = try service.importData(data, mediaKey: "sl_realm_backup_file", into: context)
        // sl_log_data 3 行 × 2 个指标 + sl_device 1 行 = 7 条
        XCTAssertEqual(first.inserted, 7)
        XCTAssertEqual(first.duplicates, 0)
        try context.save()

        let second = try service.importData(data, mediaKey: "sl_realm_backup_file", into: context)
        XCTAssertEqual(second.inserted, 0)
        XCTAssertEqual(second.duplicates, 7)
        let records = try context.fetch(FetchDescriptor<ArchiveRecord>())
        XCTAssertEqual(records.count, 7)
    }

    // MARK: - 上传地址解析

    func testParseUploadURL() throws {
        let data = Data(#"{"upload_url":"https://example-bucket.s3.amazonaws.com/a/b?X-Amz-Signature=abc"}"#.utf8)
        let url = try SonyCloudBackupUploader.parseUploadURL(data)
        XCTAssertEqual(url.host, "example-bucket.s3.amazonaws.com")

        let nested = Data(#"{"data":{"upload_url":"https://example.com/upload"}}"#.utf8)
        XCTAssertEqual(try SonyCloudBackupUploader.parseUploadURL(nested).host, "example.com")

        let insecure = Data(#"{"upload_url":"http://example.com/upload"}"#.utf8)
        XCTAssertThrowsError(try SonyCloudBackupUploader.parseUploadURL(insecure))
        XCTAssertThrowsError(try SonyCloudBackupUploader.parseUploadURL(Data("{}".utf8)))
    }

    func testParseInternalKeyPreservesFields() {
        let parsed = SonyCloudBackupUploader.parseInternalKey(#"{"format_version":5,"total_usage_time":123}"#)
        XCTAssertEqual((parsed["format_version"] as? NSNumber)?.intValue, 5)
        XCTAssertEqual((parsed["total_usage_time"] as? NSNumber)?.intValue, 123)
        XCTAssertTrue(SonyCloudBackupUploader.parseInternalKey(nil).isEmpty)
        XCTAssertTrue(SonyCloudBackupUploader.parseInternalKey("not json").isEmpty)
    }

    // MARK: - 官方备份 SQLite 对齐

    private func makeDatabase(_ statements: [String]) throws -> Data {
        let directory = try FixtureBuilder.makeTemporaryDirectory { _ in }
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("fixture.sqlite")
        try FixtureBuilder.makeDatabase(at: url, statements: statements)
        return try Data(contentsOf: url)
    }

    func testAlignerMergesLocalOnlyRowsIntoCloudBackup() throws {
        let schema = """
        CREATE TABLE yh_use_time (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            start_time INTEGER,
            end_time INTEGER,
            device_id TEXT
        )
        """
        let cloud = try makeDatabase([
            schema,
            "INSERT INTO yh_use_time (start_time, end_time, device_id) VALUES (1000, 61000, 'A')",
            "INSERT INTO yh_use_time (start_time, end_time, device_id) VALUES (2000, 62000, 'A')"
        ])
        let local = try makeDatabase([
            schema,
            "INSERT INTO yh_use_time (start_time, end_time, device_id) VALUES (2000, 62000, 'A')",
            "INSERT INTO yh_use_time (start_time, end_time, device_id) VALUES (3000, 63000, 'B')",
            "INSERT INTO yh_use_time (start_time, end_time, device_id) VALUES (3000, 63000, 'B')"
        ])

        let result = try OfficialBackupAligner.merge(cloud: cloud, local: local, key: "yh_backup_file")
        XCTAssertEqual(result.report.key, "yh_backup_file")
        XCTAssertEqual(result.report.cloudRows, 2)
        XCTAssertEqual(result.report.localRows, 3)
        XCTAssertEqual(result.report.addedRows, 1)
        XCTAssertEqual(result.report.mergedRows, 3)
        let table = try XCTUnwrap(result.report.tables.first { $0.table == "yh_use_time" })
        XCTAssertEqual(table.addedRows, 1)
        XCTAssertTrue(result.report.warnings.isEmpty)

        let directory = try FixtureBuilder.makeTemporaryDirectory { _ in }
        defer { try? FileManager.default.removeItem(at: directory) }
        let mergedURL = directory.appendingPathComponent("merged.sqlite")
        try result.data.write(to: mergedURL)
        let reader = try SQLiteReader(url: mergedURL)
        defer { reader.close() }
        let rows = reader.query("SELECT id, start_time, device_id FROM yh_use_time ORDER BY start_time")
        XCTAssertEqual(rows.count, 3)
        XCTAssertEqual(rows.compactMap { $0["start_time"] as? Int64 }, [1000, 2000, 3000])
        XCTAssertEqual(rows.compactMap { $0["device_id"] as? String }, ["A", "A", "B"])
        // 自增主键由 SQLite 重新分配，id 不应重复
        let ids = rows.compactMap { ($0["id"] as? Int64).map(Int.init) }
        XCTAssertEqual(Set(ids).count, 3)
    }

    func testAlignerCreatesMissingTableAndRejectsNonSQLite() throws {
        let cloud = try makeDatabase([
            "CREATE TABLE sl_device (id INTEGER PRIMARY KEY AUTOINCREMENT, unique_id TEXT, name TEXT)",
            "INSERT INTO sl_device (unique_id, name) VALUES ('A', 'Device A')"
        ])
        let local = try makeDatabase([
            "CREATE TABLE sl_device (id INTEGER PRIMARY KEY AUTOINCREMENT, unique_id TEXT, name TEXT)",
            "CREATE TABLE sl_log_data (id INTEGER PRIMARY KEY AUTOINCREMENT, device_unique_id TEXT, corrected_time_stamp INTEGER)",
            "INSERT INTO sl_log_data (device_unique_id, corrected_time_stamp) VALUES ('A', 123456)",
            "INSERT INTO sl_device (unique_id, name) VALUES ('A', 'Device A')"
        ])
        let result = try OfficialBackupAligner.merge(cloud: cloud, local: local, key: "sl_realm_backup_file")
        XCTAssertEqual(result.report.addedRows, 1)
        XCTAssertEqual(result.report.mergedRows, 2)
        XCTAssertTrue(result.report.tables.contains { $0.table == "sl_log_data" && $0.addedRows == 1 })

        XCTAssertThrowsError(try OfficialBackupAligner.merge(cloud: Data("not sqlite".utf8),
                                                              local: local,
                                                              key: "sl_realm_backup_file"))
    }

    // MARK: - 均衡器协议

    func testEqMessagesAndParsing() throws {
        XCTAssertEqual(MDRMessage.setEqPreset(0x02), [0x58, 0x00, 0x02, 0x00])
        XCTAssertEqual(MDRMessage.getEqCapability, [0x50, 0x00, 0x01])
        XCTAssertEqual(MDRMessage.getEqParam, [0x56, 0x00])

        var capability: [UInt8] = [0x51, 0x00, 5, 13, 3,
                                   0x00, 3] + Array("Off".utf8)
        capability += [0x01, 4] + Array("Rock".utf8)
        capability += [0xA0, 6] + Array("Custom".utf8)
        let parsed = try XCTUnwrap(MDRMessage.parseEqCapability(capability))
        XCTAssertEqual(parsed.band, 5)
        XCTAssertEqual(parsed.step, 13)
        XCTAssertEqual(parsed.presets.map(\.id), [0x00, 0x01, 0xA0])
        XCTAssertEqual(parsed.presets.map(\.name), ["Off", "Rock", "Custom"])
        XCTAssertEqual(parsed.presets.map(\.displayName), ["关闭", "摇滚", "自定义"])

        // PRESET_EQ_AND_ULT_MODE 多一个 ult 字节
        let ult: [UInt8] = [0x51, 0x03, 10, 13, 2, 1, 0x02, 3] + Array("Pop".utf8)
        let parsedUlt = try XCTUnwrap(MDRMessage.parseEqCapability(ult))
        XCTAssertEqual(parsedUlt.band, 10)
        XCTAssertEqual(parsedUlt.presets.count, 1)
        XCTAssertEqual(parsedUlt.presets.first?.displayName, "流行")

        XCTAssertEqual(MDRMessage.parseEqStatus([0x53, 0x00, 0x01]), false)
        XCTAssertEqual(MDRMessage.parseEqStatus([0x55, 0x00, 0x00]), true)
        XCTAssertNil(MDRMessage.parseEqStatus([0x53, 0x00]))

        let param = try XCTUnwrap(MDRMessage.parseEqParam([0x57, 0x00, 0x02, 3, 10, 12, 11]))
        XCTAssertEqual(param.presetId, 0x02)
        XCTAssertEqual(param.bandSteps, [10, 12, 11])
        let notify = try XCTUnwrap(MDRMessage.parseEqParam([0x59, 0x00, 0xA0, 0]))
        XCTAssertEqual(notify.presetId, 0xA0)
        XCTAssertTrue(notify.bandSteps.isEmpty)
    }
}
