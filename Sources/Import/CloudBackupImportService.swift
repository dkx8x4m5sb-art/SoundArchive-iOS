import Foundation
import SwiftData

/// 云端备份文件格式。Sound Connect 2026 年起把原先的 Realm 备份换成了整库 SQLite，
/// 但沿用了旧的 `sl_realm_backup_file` / `yh_backup_file` 键名，因此按文件头自动识别。
enum CloudBackupFormat: String, Sendable {
    case sqlite
    case realm
    case unknown
}

/// 云端备份导入入口：自动识别 SQLite / Realm 并写入本机档案。
struct CloudBackupImportService {
    static let sqliteHeader = Data("SQLite format 3".utf8)
    static let realmHeader = Data("T-DB".utf8)

    static func format(of data: Data) -> CloudBackupFormat {
        if data.count >= 16, data.prefix(15) == sqliteHeader { return .sqlite }
        // Realm Core 的两个 64 位 top ref 之后才是 T-DB 标识。
        if data.count >= 24, data.dropFirst(16).starts(with: realmHeader) { return .realm }
        if data.starts(with: realmHeader) { return .realm }
        return .unknown
    }

    func importData(_ data: Data, mediaKey: String, into context: ModelContext) throws -> CloudBackupImportReport {
        switch Self.format(of: data) {
        case .sqlite:
            return try importSQLite(data, mediaKey: mediaKey, into: context)
        case .realm:
            return try CloudRealmImporter().importData(data, mediaKey: mediaKey, into: context)
        case .unknown:
            throw CloudBackupImportError.unsupportedFormat
        }
    }

    private func importSQLite(_ data: Data, mediaKey: String, into context: ModelContext) throws -> CloudBackupImportReport {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("SoundArchive-CloudSQLite-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let fileURL = directory.appendingPathComponent("\(mediaKey).sqlite")
        try data.write(to: fileURL)

        var report = ImportReport()
        do {
            try ArchiveImporter().ingestSQLite(url: fileURL, label: "云备份/\(mediaKey)",
                                               into: context, report: &report)
        } catch {
            throw CloudBackupImportError.sqliteFailed(error.localizedDescription)
        }
        return CloudBackupImportReport(inserted: report.inserted,
                                       duplicates: report.duplicates,
                                       devices: 0,
                                       tables: report.discoveredFiles.count,
                                       warnings: report.warnings)
    }
}

extension ArchiveImportWorker {
    func restore(_ data: Data, key: String, title: String, container: ModelContainer) throws -> CloudBackupImportReport {
        let work = ModelContext(container)
        work.autosaveEnabled = false
        let report = try CloudBackupImportService().importData(data, mediaKey: key, into: work)
        work.insert(ImportSession(sourceName: "云端备份 · " + title, recordCount: report.inserted,
                                  duplicateCount: report.duplicates, warnings: report.warnings))
        try work.save()
        return report
    }
}
