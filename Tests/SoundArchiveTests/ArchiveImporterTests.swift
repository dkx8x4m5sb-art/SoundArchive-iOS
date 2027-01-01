import XCTest
import SwiftData
@testable import SoundArchive

/// ArchiveImporter 的端到端导入测试。
///
/// 备份数据全部由 FixtureBuilder 合成，字段名与真实 Sony 备份一致，
/// 数值与设备标识均为虚构。
@MainActor
final class ArchiveImporterTests: XCTestCase {

    private var container: ModelContainer!
    private var context: ModelContext!

    // 使用 async 版本的 setUp/tearDown：同步的 setUpWithError 是 nonisolated
    // 重写，访问 @MainActor 属性会产生并发隔离警告。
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

    private func importArchive(_ url: URL) throws -> ImportReport {
        try ArchiveImporter().importZIP(url, into: context)
    }

    private func records(sourceSuffix: String) throws -> [ArchiveRecord] {
        let all = try context.fetch(FetchDescriptor<ArchiveRecord>())
        return all.filter { $0.source.hasSuffix(sourceSuffix) }
    }

    func testBackgroundDocumentImportPinsOriginalOwnerAndDeduplicates() async throws {
        let zip = try FixtureBuilder.makeBackupArchive()
        defer { try? FileManager.default.removeItem(at: zip) }
        let first = try await ArchiveImportWorker.shared.importDocument(zip, container: container, ownerID: "A")
        let repeatImport = try await ArchiveImportWorker.shared.importDocument(zip, container: container, ownerID: "B")
        XCTAssertEqual(first.inserted, 9)
        XCTAssertEqual(repeatImport.duplicates, 9)
        let local = try context.fetch(FetchDescriptor<ArchiveRecord>())
        XCTAssertEqual(local.count, 9)
        XCTAssertTrue(local.allSatisfy { $0.syncOwnerID == "A" })
    }

    // MARK: - 基本导入

    /// 合成备份应被完整识别并导入。
    func testImportsSyntheticBackup() throws {
        let archive = try FixtureBuilder.makeBackupArchive(logRows: 3, useTimeRows: 2)
        defer { try? FileManager.default.removeItem(at: archive) }

        let report = try importArchive(archive)

        // v0.3 起：sl_log_data 每行产出压力 + 聆听时长两条记录（3×2=6），
        // 加上 sl_device 1 行、yh_use_time 2 行，共 9 条。
        XCTAssertEqual(report.inserted, 9, "应导入全部合成记录")
        XCTAssertEqual(report.duplicates, 0, "首次导入不应有重复")
        XCTAssertTrue(
            report.discoveredFiles.contains("sl_main_data_repository.db"),
            "应发现主数据库"
        )
        XCTAssertTrue(
            report.discoveredFiles.contains("your_headphones.db"),
            "应发现耳机数据库"
        )

        let stored = try context.fetch(FetchDescriptor<ArchiveRecord>())
        XCTAssertEqual(stored.count, 9)

        let sessions = try context.fetch(FetchDescriptor<ImportSession>())
        XCTAssertEqual(sessions.count, 1, "每次导入应记录一个批次")
        XCTAssertEqual(sessions.first?.recordCount, 9)
        XCTAssertEqual(sessions.first?.duplicateCount, 0)
    }

    /// 重复导入同一份数据应全部判定为重复，不新增记录。
    func testSecondImportIsFullyDeduplicated() throws {
        let archive = try FixtureBuilder.makeBackupArchive(logRows: 3, useTimeRows: 2)
        defer { try? FileManager.default.removeItem(at: archive) }

        let first = try importArchive(archive)
        XCTAssertEqual(first.inserted, 9)

        let second = try importArchive(archive)
        XCTAssertEqual(second.inserted, 0, "第二次导入不应新增")
        XCTAssertEqual(second.duplicates, 9, "第二次导入应全部判重")

        let stored = try context.fetch(FetchDescriptor<ArchiveRecord>())
        XCTAssertEqual(stored.count, 9, "库中记录数不应增长")
    }

    // MARK: - 字段映射

    /// sl_log_data：声压取 accumulated_sound_pressure，时间取 corrected_time_stamp。
    func testLogDataMapping() throws {
        let archive = try FixtureBuilder.makeBackupArchive(logRows: 3, useTimeRows: 0)
        defer { try? FileManager.default.removeItem(at: archive) }

        _ = try importArchive(archive)

        // v0.3 起同一行会拆成「声音压力」与「聆听时长」两条记录，这里只取压力。
        let rows = try records(sourceSuffix: "sl_main_data_repository.db/sl_log_data")
            .filter { $0.metric == "accumulated_sound_pressure" }
        XCTAssertEqual(rows.count, 3)

        for row in rows {
            XCTAssertEqual(row.category, "声音压力")
            XCTAssertEqual(row.metric, "accumulated_sound_pressure")
            XCTAssertEqual(row.unit, "原始计数")
            XCTAssertEqual(row.deviceID, "SYNTH-DEVICE-A")
            XCTAssertNotEqual(row.timestamp, Date.distantPast, "时间戳应被解析")
        }

        // 合成数据按 12.5 递增。
        let values = rows.map(\.value).sorted()
        XCTAssertEqual(values, [12.5, 25.0, 37.5])

        // 基准时间 1_763_000_000_000 毫秒，corrected_time_stamp 优先。
        // XCTAssertEqual 的 accuracy 重载不接受 Optional，先解包。
        let earliest = try XCTUnwrap(rows.min { $0.timestamp < $1.timestamp })
        XCTAssertEqual(
            earliest.timestamp.timeIntervalSince1970,
            1_763_000_000,
            accuracy: 0.001
        )
    }

    /// corrected_time_stamp 缺失时应回退到 time_stamp（秒）。
    func testLogDataFallsBackToTimeStamp() throws {
        let root = try FixtureBuilder.makeTemporaryDirectory { root in
            try FixtureBuilder.makeDatabase(
                at: root.appendingPathComponent("sl_main_data_repository.db"),
                statements: [
                    """
                    CREATE TABLE sl_log_data (
                        device_unique_id TEXT,
                        corrected_time_stamp INTEGER,
                        time_stamp INTEGER,
                        accumulated_sound_pressure REAL
                    )
                    """,
                    "INSERT INTO sl_log_data VALUES ('SYNTH-DEVICE-B', 0, 1_700_000_000, 42)"
                ]
            )
        }
        defer { try? FileManager.default.removeItem(at: root) }

        let archive = FileManager.default.temporaryDirectory
            .appendingPathComponent("fallback-\(UUID().uuidString).zip")
        defer { try? FileManager.default.removeItem(at: archive) }
        try FixtureBuilder.makeArchive(at: archive, entries: [
            (path: "databases/sl_main_data_repository.db",
             fileURL: root.appendingPathComponent("sl_main_data_repository.db"))
        ])

        _ = try importArchive(archive)

        let rows = try records(sourceSuffix: "sl_main_data_repository.db/sl_log_data")
        XCTAssertEqual(rows.count, 1)
        XCTAssertEqual(rows[0].value, 42)
        XCTAssertEqual(
            rows[0].timestamp.timeIntervalSince1970,
            1_700_000_000,
            accuracy: 0.001,
            "corrected_time_stamp 为 0 时应回退到 time_stamp（秒）"
        )
    }

    /// yh_use_time：时长按 (end - start) / 60000 换算为分钟。
    func testUseTimeDurationMapping() throws {
        let archive = try FixtureBuilder.makeBackupArchive(logRows: 0, useTimeRows: 2)
        defer { try? FileManager.default.removeItem(at: archive) }

        _ = try importArchive(archive)

        let rows = try records(sourceSuffix: "your_headphones.db/yh_use_time")
        XCTAssertEqual(rows.count, 2)

        for row in rows {
            XCTAssertEqual(row.category, "使用记录")
            XCTAssertEqual(row.metric, "duration")
            XCTAssertEqual(row.unit, "分钟")
            XCTAssertNotEqual(row.timestamp, Date.distantPast)
        }

        // 合成会话时长为 (index + 1) * 30 分钟。
        let durations = rows.map(\.value).sorted()
        XCTAssertEqual(durations, [30, 60])
    }

    /// end_time 早于 start_time 时时长应钳制为 0，不出现负数。
    func testNegativeDurationIsClamped() throws {
        let root = try FixtureBuilder.makeTemporaryDirectory { root in
            try FixtureBuilder.makeDatabase(
                at: root.appendingPathComponent("your_headphones.db"),
                statements: [
                    "CREATE TABLE yh_use_time (start_time INTEGER, end_time INTEGER)",
                    "INSERT INTO yh_use_time VALUES (1_763_000_000_000, 1_762_000_000_000)"
                ]
            )
        }
        defer { try? FileManager.default.removeItem(at: root) }

        let archive = FileManager.default.temporaryDirectory
            .appendingPathComponent("negative-\(UUID().uuidString).zip")
        defer { try? FileManager.default.removeItem(at: archive) }
        try FixtureBuilder.makeArchive(at: archive, entries: [
            (path: "databases/your_headphones.db",
             fileURL: root.appendingPathComponent("your_headphones.db"))
        ])

        _ = try importArchive(archive)

        let rows = try records(sourceSuffix: "your_headphones.db/yh_use_time")
        XCTAssertEqual(rows.count, 1)
        XCTAssertEqual(rows[0].value, 0, "负时长应钳制为 0")
    }

    // MARK: - 边界情况

    /// Realm 文件应被登记为警告，不影响其他数据库导入。
    func testRealmFileProducesWarning() throws {
        let archive = try FixtureBuilder.makeBackupArchive(
            logRows: 1, useTimeRows: 1, includeRealm: true
        )
        defer { try? FileManager.default.removeItem(at: archive) }

        let report = try importArchive(archive)

        XCTAssertTrue(
            report.warnings.contains { $0.contains("Realm") },
            "发现 Realm 文件时应给出警告"
        )
        XCTAssertGreaterThan(report.inserted, 0, "Realm 不应阻断其他数据库导入")
    }

    /// 不含任何目标数据库的 ZIP 应导入 0 条且不崩溃。
    func testArchiveWithoutTargetDatabases() throws {
        let root = try FixtureBuilder.makeTemporaryDirectory { root in
            try FixtureBuilder.makeDatabase(
                at: root.appendingPathComponent("unrelated.db"),
                statements: [
                    "CREATE TABLE whatever (id INTEGER)",
                    "INSERT INTO whatever VALUES (1)"
                ]
            )
        }
        defer { try? FileManager.default.removeItem(at: root) }

        let archive = FileManager.default.temporaryDirectory
            .appendingPathComponent("unrelated-\(UUID().uuidString).zip")
        defer { try? FileManager.default.removeItem(at: archive) }
        try FixtureBuilder.makeArchive(at: archive, entries: [
            (path: "unrelated.db", fileURL: root.appendingPathComponent("unrelated.db"))
        ])

        let report = try importArchive(archive)

        XCTAssertEqual(report.inserted, 0)
        XCTAssertEqual(report.duplicates, 0)
        XCTAssertTrue(
            report.discoveredFiles.contains("unrelated.db"),
            "文件应被枚举到，只是不参与解析"
        )
    }

    /// 目标数据库损坏时不应整体失败，其余数据库仍应正常导入。
    ///
    /// 注意：`SQLiteReader.query` 在 prepare 失败时返回空数组而不抛错，
    /// 因此损坏的库会被静默跳过、不会产生警告。此处断言当前行为，
    /// 以便将来若改为显式告警时此测试会失败并提示更新。
    func testCorruptedDatabaseDoesNotBlockOthers() throws {
        let root = try FixtureBuilder.makeTemporaryDirectory { root in
            let broken = root.appendingPathComponent("sl_main_data_repository.db")
            try Data("not a sqlite file at all".utf8).write(to: broken)
            try FixtureBuilder.makeDatabase(
                at: root.appendingPathComponent("your_headphones.db"),
                statements: [
                    "CREATE TABLE yh_use_time (start_time INTEGER, end_time INTEGER)",
                    "INSERT INTO yh_use_time VALUES (1_763_000_000_000, 1_763_001_800_000)"
                ]
            )
        }
        defer { try? FileManager.default.removeItem(at: root) }

        let archive = FileManager.default.temporaryDirectory
            .appendingPathComponent("corrupt-\(UUID().uuidString).zip")
        defer { try? FileManager.default.removeItem(at: archive) }
        try FixtureBuilder.makeArchive(at: archive, entries: [
            (path: "databases/sl_main_data_repository.db",
             fileURL: root.appendingPathComponent("sl_main_data_repository.db")),
            (path: "databases/your_headphones.db",
             fileURL: root.appendingPathComponent("your_headphones.db"))
        ])

        let report = try importArchive(archive)

        XCTAssertEqual(report.inserted, 1, "完好的数据库仍应导入")
        XCTAssertTrue(
            report.warnings.isEmpty,
            "当前实现对损坏库静默跳过；若改为显式告警请同步更新此断言"
        )
    }

    /// 去重键基于表名与规范化行内容，不含文件名；跨文件相同行应去重。
    func testDedupIsCrossFile() throws {
        let root = try FixtureBuilder.makeTemporaryDirectory { root in
            // 两个库中放完全相同的行内容。
            let statements = [
                "CREATE TABLE sl_log_data (device_unique_id TEXT, accumulated_sound_pressure REAL)",
                "INSERT INTO sl_log_data VALUES ('SYNTH-DEVICE-A', 99)"
            ]
            try FixtureBuilder.makeDatabase(
                at: root.appendingPathComponent("sl_main_data_repository.db"),
                statements: statements
            )
            try FixtureBuilder.makeDatabase(
                at: root.appendingPathComponent("sl_backup_data_repository.db"),
                statements: statements
            )
        }
        defer { try? FileManager.default.removeItem(at: root) }

        let archive = FileManager.default.temporaryDirectory
            .appendingPathComponent("scoped-\(UUID().uuidString).zip")
        defer { try? FileManager.default.removeItem(at: archive) }
        try FixtureBuilder.makeArchive(at: archive, entries: [
            (path: "databases/sl_main_data_repository.db",
             fileURL: root.appendingPathComponent("sl_main_data_repository.db")),
            (path: "databases/sl_backup_data_repository.db",
             fileURL: root.appendingPathComponent("sl_backup_data_repository.db"))
        ])

        let report = try importArchive(archive)

        // v0.3 起去重键不再包含文件名：主库与备份库中完全相同的行只入库一次。
        XCTAssertEqual(report.inserted, 1, "跨文件的相同行应去重")
        XCTAssertEqual(report.duplicates, 1, "第二份相同行应判为重复")
    }

    /// 不存在的 ZIP 路径应抛出错误而不是静默成功。
    func testMissingArchiveThrows() {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("missing-\(UUID().uuidString).zip")
        XCTAssertThrowsError(try importArchive(url))
    }

    // MARK: - 文件选择器落盘（asCopy + NSFileCoordinator 路径）

    /// `PickedFile.materialize` 应把来源文件复制到自管临时目录，
    /// 且复制件仍可被正常解析——这是选择器改造后的关键前置步骤。
    func testMaterializeCopiesReadableArchive() throws {
        let source = try FixtureBuilder.makeBackupArchive(logRows: 1, useTimeRows: 1)
        defer { try? FileManager.default.removeItem(at: source) }

        let staged = try PickedFile.materialize(source)
        defer { try? FileManager.default.removeItem(at: staged) }

        XCTAssertNotEqual(staged.path, source.path, "应复制到新位置而非原址")
        XCTAssertTrue(FileManager.default.fileExists(atPath: staged.path), "复制件应存在")
        XCTAssertEqual(
            staged.lastPathComponent.hasSuffix(source.lastPathComponent), true,
            "应保留原文件名便于排查"
        )

        // 删除来源后仍可解析，证明读取不再依赖来源 URL。
        try FileManager.default.removeItem(at: source)
        let report = try importArchive(staged)
        XCTAssertGreaterThan(report.inserted, 0, "复制件应可正常导入")
    }

    /// 落盘后再删除来源，不应影响已导入的数据。
    func testMaterializeThenRemoveSourceKeepsData() throws {
        let source = try FixtureBuilder.makeBackupArchive(logRows: 2, useTimeRows: 1)
        let staged = try PickedFile.materialize(source)
        defer { try? FileManager.default.removeItem(at: staged) }

        try FileManager.default.removeItem(at: source)
        let report = try importArchive(staged)

        XCTAssertGreaterThan(report.inserted, 0, "删除来源后复制件仍应可导入")

        // ArchiveRecord.source 是「库名/表名」，ZIP 名记在 ImportSession.sourceName。
        let sessions = try context.fetch(FetchDescriptor<ImportSession>())
        XCTAssertEqual(sessions.count, 1, "应生成一条导入批次")
        XCTAssertEqual(
            sessions.first?.sourceName, staged.lastPathComponent,
            "批次名应为实际解析的复制件"
        )
        XCTAssertEqual(sessions.first?.recordCount, report.inserted)
    }

    /// 来源不存在时 materialize 应抛错，不返回无效路径。
    func testMaterializeMissingSourceThrows() {
        let missing = FileManager.default.temporaryDirectory
            .appendingPathComponent("picked-missing-\(UUID().uuidString).zip")
        XCTAssertThrowsError(try PickedFile.materialize(missing))
    }
}
