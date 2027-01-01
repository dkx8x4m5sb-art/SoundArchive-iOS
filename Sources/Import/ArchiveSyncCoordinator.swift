import Foundation
import Observation
import SwiftData

typealias ArchiveValidation = @Sendable () async throws -> Void

protocol ArchiveRemote: Sendable {
    func read(_ domain: SonyBackupDomain, token: String) async throws -> Data?
    func needsRecovery(_ domain: SonyBackupDomain, account: String) -> Bool
    func recover(_ domain: SonyBackupDomain, account: String, cloud: Data?, token: String,
                 validate: @escaping ArchiveValidation) async throws
    func write(_ data: Data, domain: SonyBackupDomain, original: Data?, account: String, token: String,
               validate: @escaping ArchiveValidation) async throws
}

struct SonyArchiveRemote: ArchiveRemote {
    let client = SonyCloudBackupClient()
    let uploader = SonyCloudBackupUploader()

    func needsRecovery(_ domain: SonyBackupDomain, account: String) -> Bool {
        uploader.hasPendingMetadata(account: account, key: domain.rawValue)
    }

    func recover(_ domain: SonyBackupDomain, account: String, cloud: Data?, token: String,
                 validate: @escaping ArchiveValidation) async throws {
        try await uploader.recoverMetadata(account: account, key: domain.rawValue, cloud: cloud, accessToken: token) {
            try await validate()
            let current = try await client.download(key: domain.rawValue, accessToken: token)
            guard current == cloud else { throw ArchiveSyncError.changed }
            try await validate()
        }
    }

    func read(_ domain: SonyBackupDomain, token: String) async throws -> Data? {
        let list = try await client.fetchMedias(accessToken: token)
        guard list.contains(where: { $0.key == domain.rawValue }) else { return nil }
        return try await client.download(key: domain.rawValue, accessToken: token)
    }

    func write(_ data: Data, domain: SonyBackupDomain, original: Data?, account: String, token: String,
               validate: @escaping ArchiveValidation) async throws {
        if original == nil {
            try await validate()
            guard try await read(domain, token: token) == nil else { throw ArchiveSyncError.changed }
        }
        try await uploader.upload(data: data, key: domain.rawValue, account: account, accessToken: token,
                                  creating: original == nil) {
            try await validate()
            if let original {
                let current = try await client.download(key: domain.rawValue, accessToken: token)
                guard current == original else { throw ArchiveSyncError.changed }
                try await validate()
            }
        }
    }
}

struct ArchiveOwnershipGroup: Identifiable {
    struct Key: Hashable {
        let domain: SonyBackupDomain
        let device: String
    }
    let id: Key
    let name: String
    let count: Int

    static func key(_ record: ArchiveRecord) -> Key? {
        guard record.syncOwnerID == nil, record.cloudSyncedAt == nil, let domain = record.backupDomain else { return nil }
        return Key(domain: domain, device: record.deviceID)
    }

    static func unassigned(_ records: [ArchiveRecord], devices: [ArchiveDevice]) -> [Self] {
        var totals = [Key: Int]()
        var names = [String: String]()
        for device in devices { names[device.deviceID] = device.name }
        for record in records {
            guard let key = key(record) else { continue }
            totals[key, default: 0] += 1
            if !record.deviceName.isEmpty, names[key.device] == nil { names[key.device] = record.deviceName }
        }
        return totals.map { key, count in
            let label = key.device.isEmpty ? "无设备标识" : SonyModel.name(names[key.device] ?? "未知设备")
            return Self(id: key, name: label, count: count)
        }.sorted { ($0.name, $0.id.domain.rawValue, $0.id.device) < ($1.name, $1.id.domain.rawValue, $1.id.device) }
    }
}

/// 同一时间只有一条云端写入流程。账号、令牌和本次选定的记录在开始时固定。
@MainActor @Observable
final class ArchiveSyncCoordinator {
    static let shared = ArchiveSyncCoordinator()
    private let session: SonySessionStore
    private let remote: any ArchiveRemote
    private let directory: URL
    private let defaults: UserDefaults
    private(set) var isRunning = false
    private(set) var manualUpload = false
    private(set) var message = ""
    private(set) var messageOwner: String?
    private(set) var hasError = false
    private var needsPass = false
    @ObservationIgnored private var deferredContainer: ModelContainer?
    var busy: Bool { isRunning || manualUpload }

    static let enabledKey = "archive.syncOnLaunch"
    var enabled: Bool {
        didSet { defaults.set(enabled, forKey: Self.enabledKey) }
    }

    init(session: SonySessionStore = .shared, remote: any ArchiveRemote = SonyArchiveRemote(),
         directory: URL? = nil, defaults: UserDefaults = .standard) {
        self.session = session
        self.remote = remote
        self.defaults = defaults
        self.directory = directory ?? URL.documentsDirectory.appendingPathComponent("SoundArchive-CloudOriginals")
        enabled = defaults.object(forKey: Self.enabledKey) as? Bool ?? true
    }

    func lastSuccess(for id: String) -> Date? {
        defaults.object(forKey: "archive.lastSuccess." + id) as? Date
    }

    func beginManualUpload() -> Bool {
        guard !busy else { return false }
        manualUpload = true
        return true
    }

    func endManualUpload() {
        manualUpload = false
        if let container = deferredContainer {
            deferredContainer = nil
            Task { await self.sync(in: ModelContext(container)) }
        }
    }

    func claim(recordIDs: Set<UUID>, accountID: String, in context: ModelContext) throws {
        try check(accountID, automatic: false)
        guard !recordIDs.isEmpty else { return }
        guard !busy else { throw ArchiveSyncError.changed }
        let work = ModelContext(context.container)
        let rows = try work.fetch(FetchDescriptor<ArchiveRecord>(predicate: #Predicate { $0.syncOwnerID == nil }))
            .filter { recordIDs.contains($0.id) && ArchiveOwnershipGroup.key($0) != nil }
        guard rows.count == recordIDs.count else { throw ArchiveSyncError.changed }
        for row in rows { row.syncOwnerID = accountID }
        try work.save()
    }

    private func check(_ account: String, automatic: Bool) throws {
        try Task.checkCancellation()
        guard session.currentAccount?.id == account, !automatic || enabled else { throw ArchiveSyncError.accountChanged }
    }

    /// 启动、导入和手动操作统一入口。没有待处理记录时不请求网络。
    func sync(in context: ModelContext, automatic: Bool = true) async {
        guard !automatic || enabled, session.isSignedIn else { return }
        guard !manualUpload else {
            if automatic { deferredContainer = context.container }
            return
        }
        if isRunning {
            needsPass = true
            return
        }
        isRunning = true
        defer { isRunning = false }
        repeat {
            needsPass = false
            guard let account = session.currentAccount?.id else { return }
            await runPass(context.container, account: account, automatic: automatic)
        } while needsPass && !Task.isCancelled
    }

    private func runPass(_ container: ModelContainer, account: String, automatic: Bool) async {
        messageOwner = account
        hasError = false
        message = "正在检查待同步记录…"
        let work = ModelContext(container)
        work.autosaveEnabled = false
        do {
            try check(account, automatic: automatic)
            let descriptor = FetchDescriptor<ArchiveRecord>(predicate: #Predicate {
                $0.syncOwnerID == account && $0.cloudSyncedAt == nil
            })
            let pending = try work.fetch(descriptor).filter { $0.backupDomain != nil }
            let recovery = SonyBackupDomain.allCases.filter { remote.needsRecovery($0, account: account) }
            guard !pending.isEmpty || !recovery.isEmpty else { message = "没有待上传的记录"; return }
            var results: [String] = []
            for domain in SonyBackupDomain.allCases {
                let records = pending.filter { $0.backupDomain == domain }
                guard !records.isEmpty || recovery.contains(domain) else { continue }
                try check(account, automatic: automatic)
                message = "正在同步\(domain.title)…"
                do {
                    let count = try await syncDomain(domain, records: records, account: account, automatic: automatic, in: work)
                    try check(account, automatic: automatic)
                    let now = Date()
                    for row in records { row.cloudSyncedAt = now }
                    try work.save()
                    defaults.set(now, forKey: "archive.lastSuccess." + account)
                    results.append(count > 0 ? "\(domain.title)新增 \(count) 行" : "\(domain.title)已是最新")
                } catch {
                    work.rollback()
                    try check(account, automatic: automatic)
                    hasError = true
                    results.append("\(domain.title)未完成，\(Self.description(error))")
                }
            }
            message = results.joined(separator: "\n")
        } catch {
            hasError = true
            message = Self.description(error)
        }
    }

    private func syncDomain(_ domain: SonyBackupDomain, records: [ArchiveRecord], account: String,
                            automatic: Bool, in work: ModelContext) async throws -> Int {
        let token = try await session.validAccessToken()
        try check(account, automatic: automatic)
        let cloud = try await remote.read(domain, token: token)
        try check(account, automatic: automatic)
        if remote.needsRecovery(domain, account: account) {
            try await remote.recover(domain, account: account, cloud: cloud, token: token) {
                try await self.check(account, automatic: automatic)
            }
            try check(account, automatic: automatic)
        }
        guard !records.isEmpty else { return 0 }
        var template: SonyBackupSchema?
        if cloud == nil {
            let sessions = try work.fetch(FetchDescriptor<ImportSession>(sortBy: [SortDescriptor(\.importedAt, order: .reverse)]))
            for item in sessions {
                guard item.schemaOwnerID == nil || item.schemaOwnerID == account,
                      let data = item.backupSchemaData,
                      let schemas = try? JSONDecoder().decode([String: SonyBackupSchema].self, from: data),
                      let schema = schemas[domain.rawValue] else { continue }
                template = schema
                break
            }
        }
        let rows = records.map { LocalBackupRow(table: String($0.source.split(separator: "/").last ?? ""), json: $0.payloadJSON) }
        let target = directory.appendingPathComponent(account, isDirectory: true)
        let schema = template
        let result = try await Task.detached(priority: .utility) {
            let prepared = try SonyArchiveMerge.prepare(domain: domain, cloud: cloud, template: schema, rows: rows)
            if prepared.added > 0, let cloud {
                try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
                let file = target.appendingPathComponent("\(domain.rawValue)-\(UUID().uuidString).sqlite")
                try cloud.write(to: file, options: [.atomic, .completeFileProtection])
            }
            return prepared
        }.value
        try check(account, automatic: automatic)
        guard result.added > 0 else { return 0 }
        try await remote.write(result.data, domain: domain, original: cloud, account: account, token: token) {
            try await self.check(account, automatic: automatic)
        }
        try check(account, automatic: automatic)
        guard try await remote.read(domain, token: token) == result.data else { throw ArchiveSyncError.verification }
        return result.added
    }

    private static func description(_ error: Error) -> String {
        if let error = error as? ArchiveSyncError { return error.localizedDescription }
        if let error = error as? SonySessionError { return error.localizedDescription }
        if let error = error as? SonyCloudBackupError, case .httpStatus(let code, _) = error {
            return "云端返回 HTTP \(code)，请稍后重试。"
        }
        if error is SQLiteWriteError || error is SQLiteReadError {
            return "数据库校验失败，待同步记录已保留。"
        }
        if error is CancellationError { return "同步已取消。" }
        return "请检查网络与登录状态，待同步记录已保留。"
    }
}
