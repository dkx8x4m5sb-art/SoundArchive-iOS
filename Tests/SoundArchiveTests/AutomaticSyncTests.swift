import XCTest
import SwiftData
@testable import SoundArchive

private final class TemporaryAccountStorage: SonySessionStorage {
    private var value: Data?
    func load() -> Data? { value }
    func save(_ data: Data) { value = data }
    func delete() { value = nil }
}

private actor TestArchiveRemote: ArchiveRemote {
    private var archives: [SonyBackupDomain: Data] = [:]
    private(set) var writes = 0
    private(set) var reads = 0
    private(set) var tokens = Set<String>()
    private var deny = false
    private var drop = false
    private var beforeWrite: (@Sendable () async -> Void)?

    func configure(deny: Bool = false, drop: Bool = false, beforeWrite: (@Sendable () async -> Void)? = nil) {
        self.deny = deny
        self.drop = drop
        self.beforeWrite = beforeWrite
    }
    func seed(_ data: Data, domain: SonyBackupDomain) { archives[domain] = data }
    func read(_ domain: SonyBackupDomain, token: String) async throws -> Data? {
        reads += 1
        tokens.insert(token)
        return archives[domain]
    }
    nonisolated func needsRecovery(_ domain: SonyBackupDomain, account: String) -> Bool { false }
    func recover(_ domain: SonyBackupDomain, account: String, cloud: Data?, token: String,
                 validate: @escaping @Sendable () async throws -> Void) async throws {
        XCTFail("不应恢复未中断的上传")
    }
    func write(_ data: Data, domain: SonyBackupDomain, original: Data?, account: String, token: String,
               validate: @escaping @Sendable () async throws -> Void) async throws {
        await beforeWrite?()
        try await validate()
        guard !deny, archives[domain] == original else { throw ArchiveSyncError.changed }
        tokens.insert(token)
        writes += 1
        if !drop { archives[domain] = data }
    }
}

@MainActor
final class AutomaticSyncTests: XCTestCase {
    private var context: ModelContext!
    private var folder: URL!
    private var store: SonySessionStore!
    private var remote: TestArchiveRemote!
    private var sync: ArchiveSyncCoordinator!
    private let suite = "SyncTests-" + UUID().uuidString

    override func setUp() async throws {
        let configuration = ModelConfiguration(isStoredInMemoryOnly: true)
        let container = try ModelContainer(for: ArchiveRecord.self, ArchiveDevice.self, ImportSession.self,
                                           configurations: configuration)
        context = ModelContext(container)
        folder = try FixtureBuilder.makeTemporaryDirectory { _ in }
        store = SonySessionStore(storage: TemporaryAccountStorage())
        signIn("A")
        remote = TestArchiveRemote()
        sync = ArchiveSyncCoordinator(session: store, remote: remote, directory: folder, defaults: UserDefaults(suiteName: suite)!)
    }

    override func tearDown() async throws {
        UserDefaults.standard.removePersistentDomain(forName: suite)
        if let folder { try? FileManager.default.removeItem(at: folder) }
    }

    private func signIn(_ name: String) {
        store.signIn(response: SonyTokenResponse(accessToken: name, refreshToken: nil, idToken: nil,
                                                 tokenType: "Bearer", expiresIn: 1800), account: name)
    }

    private var checkContext: ModelContext?
    private func rows() throws -> [ArchiveRecord] {
        let check = ModelContext(context.container)
        checkContext = check
        return try check.fetch(FetchDescriptor<ArchiveRecord>())
    }

    private func loadArchive(owner: String?) throws {
        let zip = try FixtureBuilder.makeBackupArchive()
        defer { try? FileManager.default.removeItem(at: zip) }
        let result = try ArchiveImporter().importZIP(zip, into: context, ownerID: owner)
        XCTAssertEqual(result.inserted, 9)
    }

    func testLaunchUploadCreatesSeparateDatabasesAndSkipsNextLaunch() async throws {
        let owner = try XCTUnwrap(store.currentAccount?.id)
        try loadArchive(owner: owner)
        XCTAssertTrue(try rows().allSatisfy { $0.syncOwnerID == owner })
        await sync.sync(in: context)
        XCTAssertFalse(sync.hasError, sync.message)
        XCTAssertEqual(try rows().filter { $0.cloudSyncedAt != nil }.count, 9)
        let writes = await remote.writes
        XCTAssertEqual(writes, 2)
        let listening = try await remote.read(.listening, token: "A")
        let result = try XCTUnwrap(listening)
        // 同一行生成 2 个指标，只能合入 1 行。
        let file = folder.appendingPathComponent("listening.sqlite")
        try result.write(to: file)
        let reader = try SQLiteReader(url: file)
        defer { reader.close() }
        XCTAssertEqual(reader.query("SELECT * FROM sl_log_data").count, 3)
        XCTAssertEqual(reader.query("SELECT * FROM sl_device").count, 1)
        let before = await remote.reads
        await sync.sync(in: context)
        let after = await remote.reads
        XCTAssertEqual(after, before)
        XCTAssertNotNil(sync.lastSuccess(for: owner))
    }

    func testOldDataRequiresExplicitAssignmentAndDoesNotIncludeRestoredRecords() async throws {
        try loadArchive(owner: nil)
        let restored = ArchiveRecord(timestamp: .now, category: "记录", metric: "duration",
                                     source: "云备份/yh_backup_file/yh_use_time", dedupKey: "fromCloud")
        context.insert(restored)
        try context.save()
        await sync.sync(in: context)
        let first = await remote.reads
        XCTAssertEqual(first, 0)
        let local = try rows()
        let groups = ArchiveOwnershipGroup.unassigned(local, devices: [])
        let keys = Set(groups.filter { $0.id.domain == .usage }.map(\.id))
        let ids = Set(local.compactMap { row -> UUID? in
            guard let key = ArchiveOwnershipGroup.key(row), keys.contains(key) else { return nil }
            return row.id
        })
        XCTAssertEqual(groups.reduce(0) { $0 + $1.count }, 9)
        let owner = try XCTUnwrap(store.currentAccount?.id)
        signIn("B")
        do {
            try await sync.claim(recordIDs: ids, accountID: owner, in: context)
            XCTFail("应拒绝失效的归属请求")
        } catch ArchiveSyncError.accountChanged, ArchiveSyncError.changed {}
        store.switchTo(owner)
        try await sync.claim(recordIDs: ids, accountID: owner, in: context)
        await sync.sync(in: context, automatic: false)
        XCTAssertFalse(sync.hasError, sync.message)
        XCTAssertEqual(try rows().filter { $0.syncOwnerID == owner && $0.cloudSyncedAt != nil }.count, 2)
        XCTAssertEqual(try rows().filter { $0.syncOwnerID == nil }.count, 8)
    }

    func testReimportDoesNotClaimLegacyRowsOrExpandTheConfirmedSelection() async throws {
        let owner = try XCTUnwrap(store.currentAccount?.id)
        try loadArchive(owner: nil)
        let zip = try FixtureBuilder.makeBackupArchive()
        defer { try? FileManager.default.removeItem(at: zip) }
        let report = try ArchiveImporter().importZIP(zip, into: context, ownerID: owner)
        XCTAssertEqual(report.inserted, 0)
        XCTAssertTrue(try rows().allSatisfy { $0.syncOwnerID == nil })
        await sync.sync(in: context)
        let reads = await remote.reads
        XCTAssertEqual(reads, 0)
        let confirmed = Set(try rows().filter { $0.backupDomain == .usage }.map(\.id))
        do {
            try await sync.claim(recordIDs: confirmed.union([UUID()]), accountID: owner, in: context)
            XCTFail("应拒绝失效的归属请求")
        } catch ArchiveSyncError.accountChanged, ArchiveSyncError.changed {}
        XCTAssertTrue(try rows().allSatisfy { $0.syncOwnerID == nil })
        // 确认框打开后同设备又出现一条记录，不应扩大已确认的范围。
        let additional = ArchiveRecord(timestamp: .now, category: "使用记录", metric: "duration",
                                       source: "your_headphones.db/yh_use_time", dedupKey: "new-after-dialog")
        context.insert(additional)
        try context.save()
        try await sync.claim(recordIDs: confirmed, accountID: owner, in: context)
        XCTAssertNil(try rows().first { $0.dedupKey == "new-after-dialog" }?.syncOwnerID)
        XCTAssertEqual(try rows().filter { $0.syncOwnerID == owner }.count, confirmed.count)
    }

    func testFirstUploadNeverUsesSchemaFromAnotherAccount() async throws {
        let owner = try XCTUnwrap(store.currentAccount?.id)
        try loadArchive(owner: owner)
        for item in try context.fetch(FetchDescriptor<ImportSession>()) { item.schemaOwnerID = "unrelated" }
        try context.save()
        await sync.sync(in: context)
        let writes = await remote.writes
        XCTAssertTrue(sync.hasError)
        XCTAssertEqual(writes, 0)
        XCTAssertTrue(try rows().allSatisfy { $0.cloudSyncedAt == nil })
    }

    func testAccountSwitchAndDisabledSettingPreventWrites() async throws {
        let account = try XCTUnwrap(store.currentAccount?.id)
        try loadArchive(owner: account)
        signIn("B")
        await sync.sync(in: context)
        store.switchTo(account)
        sync.enabled = false
        await sync.sync(in: context)
        let reads = await remote.reads
        XCTAssertEqual(reads, 0)
        sync.enabled = true
        let session = try XCTUnwrap(store)
        let otherID = try XCTUnwrap(store.accounts.last?.id)
        await remote.configure { await session.switchTo(otherID) }
        await sync.sync(in: context)
        let writes = await remote.writes
        XCTAssertEqual(writes, 0)
        XCTAssertTrue(try rows().allSatisfy { $0.cloudSyncedAt == nil })
        let tokenSet = await remote.tokens
        XCTAssertEqual(tokenSet, ["A"])
    }

    func testConflictAndFailedReadbackLeaveRowsForRetry() async throws {
        try loadArchive(owner: store.currentAccount?.id)
        await remote.configure(deny: true)
        await sync.sync(in: context)
        XCTAssertTrue(sync.hasError)
        XCTAssertTrue(try rows().allSatisfy { $0.cloudSyncedAt == nil })
        await remote.configure(drop: true)
        await sync.sync(in: context)
        XCTAssertTrue(sync.hasError)
        XCTAssertTrue(try rows().allSatisfy { $0.cloudSyncedAt == nil })
        await remote.configure()
        await sync.sync(in: context)
        XCTAssertFalse(sync.hasError, sync.message)
        XCTAssertTrue(try rows().allSatisfy { $0.cloudSyncedAt != nil })
    }

    func testUnchangedExistingCloudAvoidsUploadAndOriginalSavedBeforeChange() async throws {
        let owner = try XCTUnwrap(store.currentAccount?.id)
        let urls = try FixtureBuilder.makeBackupLayout(root: folder, logRows: 3, useTimeRows: 1)
        let old = try Data(contentsOf: urls[1])
        await remote.seed(old, domain: .usage)
        await remote.seed(try Data(contentsOf: urls[0]), domain: .listening)
        try loadArchive(owner: owner)
        await sync.sync(in: context)
        XCTAssertFalse(sync.hasError, sync.message)
        let writes = await remote.writes
        XCTAssertEqual(writes, 1)
        let files = try FileManager.default.contentsOfDirectory(at: folder.appendingPathComponent(owner), includingPropertiesForKeys: nil)
        XCTAssertEqual(files.count, 1)
        XCTAssertEqual(try Data(contentsOf: XCTUnwrap(files.first)), old)
    }

    func testLargeOwnershipListAndHomeTotals() async throws {
        for i in 0..<1135 {
            context.insert(ArchiveRecord(timestamp: Date(timeIntervalSince1970: Double(1700000000 + i * 3600)),
                                         deviceID: "A", category: "使用记录", metric: "duration", value: 20,
                                         source: "your_headphones.db/yh_use_time", dedupKey: "large-\(i)"))
        }
        try context.save()
        let worker = ArchiveDataWorker.shared
        let counts = try await worker.counts(context.container, account: store.currentAccount?.id)
        XCTAssertEqual(counts, [1135, 0])
        let groups = try await worker.groups(context.container)
        XCTAssertEqual(groups.count, 1)
        let ids = Set(try XCTUnwrap(groups.first).ids)
        XCTAssertEqual(ids.count, 1135)
        let totals = try await worker.totals(context.container)
        XCTAssertEqual(totals.sessionCount, 1135)
        let owner = try XCTUnwrap(store.currentAccount?.id)
        try await sync.claim(recordIDs: ids, accountID: owner, in: context)
        let after = try await worker.counts(context.container, account: owner)
        XCTAssertEqual(after, [0, 1135])
    }

    func testSQLiteConflictCannotReplaceAnExistingRow() throws {
        let file = folder.appendingPathComponent("conflict.sqlite")
        try FixtureBuilder.makeDatabase(at: file, statements: [
            "CREATE TABLE yh_device (id INTEGER PRIMARY KEY AUTOINCREMENT, name TEXT UNIQUE ON CONFLICT REPLACE, extra BLOB)",
            "INSERT INTO yh_device (name, extra) VALUES ('A', X'0001FF')"
        ])
        let original = try Data(contentsOf: file)
        let match = LocalBackupRow(table: "yh_device", json: #"{"id":99,"name":"A","extra":"AAH/"}"#)
        let same = try SonyArchiveMerge.prepare(domain: .usage, cloud: original, template: nil, rows: [match])
        XCTAssertEqual(same.added, 0)
        XCTAssertEqual(same.data, original)
        let conflict = LocalBackupRow(table: "yh_device", json: #"{"id":99,"name":"A","extra":"AAE="}"#)
        XCTAssertThrowsError(try SonyArchiveMerge.prepare(domain: .usage, cloud: original, template: nil, rows: [conflict]))
        let additional = LocalBackupRow(table: "yh_device", json: #"{"id":1,"name":"B","extra":"AAE="}"#)
        let updated = try SonyArchiveMerge.prepare(domain: .usage, cloud: original, template: nil, rows: [match, additional])
        XCTAssertEqual(updated.added, 1)
        let repeated = try SonyArchiveMerge.prepare(domain: .usage, cloud: updated.data, template: nil, rows: [match, additional])
        XCTAssertEqual(repeated.added, 0)
        XCTAssertEqual(repeated.data, updated.data)
    }

    func testRejectsWrongSchemaUnsupportedKeysAndLegacyFormats() throws {
        let local = LocalBackupRow(table: "yh_use_time", json: #"{"start_time": 1}"#)
        let db = try FixtureBuilder.makeBackupLayout(root: folder)
        let content = try Data(contentsOf: db[1])
        XCTAssertThrowsError(try SonyArchiveMerge.prepare(domain: .usage, cloud: content, template: nil, rows: [local]))
        XCTAssertThrowsError(try SonyArchiveMerge.prepare(domain: .listening, cloud: content, template: nil, rows: [local]))
        XCTAssertThrowsError(try SonyArchiveMerge.prepare(domain: .usage, cloud: Data("T-DB".utf8), template: nil, rows: [local]))
        XCTAssertThrowsError(try SonyArchiveMerge.prepare(domain: .usage, cloud: nil, template: nil, rows: [local]))
    }
}
