import Foundation
import SwiftData

/// 每次操作使用独立的上下文，只返回值类型，避免在 SwiftUI 的 body 内展开大量记录。
actor ArchiveDataWorker {
    static let shared = ArchiveDataWorker()

    struct Pending: Sendable {
        let id: UUID
        let backupDomain: SonyBackupDomain
        let row: LocalBackupRow
    }

    func groups(_ container: ModelContainer) throws -> [ArchiveOwnershipGroup] {
        let work = ModelContext(container)
        var query = FetchDescriptor<ArchiveRecord>(predicate: #Predicate {
            $0.syncOwnerID == nil && $0.cloudSyncedAt == nil
        })
        query.propertiesToFetch = [\.id, \.source, \.deviceID, \.deviceName, \.syncOwnerID, \.cloudSyncedAt]
        let rows = try work.fetch(query)
        try Task.checkCancellation()
        return ArchiveOwnershipGroup.unassigned(rows, devices: try work.fetch(FetchDescriptor<ArchiveDevice>()))
    }

    func counts(_ container: ModelContainer, account: String?) throws -> [Int] {
        let work = ModelContext(container)
        var query = FetchDescriptor<ArchiveRecord>(predicate: #Predicate {
            $0.cloudSyncedAt == nil && ($0.syncOwnerID == nil || $0.syncOwnerID == account)
        })
        query.propertiesToFetch = [\.source, \.syncOwnerID]
        var counts = [0, 0]
        for row in try work.fetch(query) where row.backupDomain != nil {
            counts[row.syncOwnerID == nil ? 0 : 1] += 1
        }
        return counts
    }

    func claim(recordIDs: Set<UUID>, accountID: String, container: ModelContainer) throws {
        let work = ModelContext(container)
        work.autosaveEnabled = false
        let rows = try work.fetch(FetchDescriptor<ArchiveRecord>(predicate: #Predicate { $0.syncOwnerID == nil }))
            .filter { recordIDs.contains($0.id) && ArchiveOwnershipGroup.key($0) != nil }
        guard rows.count == recordIDs.count else { throw ArchiveSyncError.changed }
        for row in rows { row.syncOwnerID = accountID }
        try work.save()
    }

    private func matching(_ account: String) -> FetchDescriptor<ArchiveRecord> {
        FetchDescriptor<ArchiveRecord>(predicate: #Predicate {
            $0.syncOwnerID == account && $0.cloudSyncedAt == nil
        })
    }

    func pending(_ container: ModelContainer, account: String) throws -> [Pending] {
        let work = ModelContext(container)
        return try work.fetch(matching(account)).compactMap { record in
            guard let domain = record.backupDomain, let table = record.source.split(separator: "/").last else { return nil }
            return Pending(id: record.id, backupDomain: domain, row: LocalBackupRow(table: String(table), json: record.payloadJSON))
        }
    }

    func mark(_ container: ModelContainer, account: String, ids: Set<UUID>, date: Date) throws {
        guard !ids.isEmpty else { return }
        let work = ModelContext(container)
        work.autosaveEnabled = false
        for row in try work.fetch(matching(account)) where ids.contains(row.id) { row.cloudSyncedAt = date }
        try work.save()
    }

    func totals(_ container: ModelContainer) throws -> UsageAnalytics.OverallTotals {
        let work = ModelContext(container)
        var query = FetchDescriptor<ArchiveRecord>(predicate: #Predicate { $0.metric == "duration" || $0.metric == "usage_day" })
        query.propertiesToFetch = [\.timestamp, \.deviceID, \.metric, \.value]
        let values = try work.fetch(query).map {
            UsageAnalytics.RecordValue(timestamp: $0.timestamp, deviceID: $0.deviceID, deviceName: "",
                                       category: "", metric: $0.metric, value: $0.value)
        }
        return UsageAnalytics.buildOverallTotals(records: values, devices: [])
    }
}
