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
        XCTAssertEqual(groups.reduce(0) { $0 + $1.count }, 9)
        let owner = try XCTUnwrap(store.currentAccount?.id)
        signIn("B")
        XCTAssertThrowsError(try sync.claim(keys: keys, accountID: owner, in: context))
        store.switchTo(owner)
        try sync.claim(keys: keys, accountID: owner, in: context)
        await sync.sync(in: context, automatic: false)
        XCTAssertFalse(sync.hasError, sync.message)
        XCTAssertEqual(try rows().filter { $0.syncOwnerID == owner && $0.cloudSyncedAt != nil }.count, 2)
        XCTAssertEqual(try rows().filter { $0.syncOwnerID == nil }.count, 8)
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
