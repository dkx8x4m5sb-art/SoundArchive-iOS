import Foundation

enum SonyBackupDomain: String, CaseIterable, Sendable {
    case listening = "sl_realm_backup_file"
    case usage = "yh_backup_file"

    init?(file: String) {
        switch file {
        case LocalContainerReader.slMain, LocalContainerReader.slBackup: self = .listening
        case LocalContainerReader.yhMain: self = .usage
        default: return nil
        }
    }

    var title: String { self == .usage ? "使用记录" : "安全聆听" }
    var tables: [String] {
        switch self {
        case .usage: return ["yh_device", "yh_use_time", "yh_asc_use_time", "yh_headphones_usage_day", "yh_badge"]
        case .listening: return ["sl_device", "sl_log_data", "sl_current_data"]
        }
    }
}

extension ArchiveRecord {
    /// 仅直接来自官方本机数据库的行参与上传，排除云端恢复、设置文件与未知表。
    var backupDomain: SonyBackupDomain? {
        let parts = source.components(separatedBy: "/")
        guard parts.count == 2, let domain = SonyBackupDomain(file: parts[0]),
              domain.tables.contains(parts[1]) else { return nil }
        return domain
    }
}

enum ArchiveSyncError: LocalizedError {
    case incompatible(String)
    case missingTemplate
    case changed
    case accountChanged
    case verification
    case unavailable
    case invalidMetadata
    case pendingMetadata

    var errorDescription: String? {
        switch self {
        case .incompatible(let name): return "\(name) 的结构或内容不兼容，已停止合并。"
        case .missingTemplate: return "首次建立备份需要数据库结构，请重新导入相应的 Sound Connect ZIP。"
        case .changed: return "云端备份刚刚发生变化，请重新同步。"
        case .accountChanged: return "当前账号已更换或自动同步已关闭。"
        case .verification: return "未能确认云端写入，记录保留在待同步列表。"
        case .unavailable: return "云端备份暂时不可用，未覆盖原文件。"
        case .pendingMetadata: return "上次上传未完成，请在云端同步中点按立即同步，然后重新对齐。"
        case .invalidMetadata: return "无法确认云端备份版本，已停止写入。"
        }
    }
}

/// 空库模板只包含表和索引定义。不会将 ZIP 中的未知表内容直接上传。
struct SonyBackupSchema: Codable, Sendable {
    let version: Int64
    let statements: [String]

    static func capture(from url: URL, domain: SonyBackupDomain) throws -> Self {
        let reader = try SQLiteReader(url: url)
        defer { reader.close() }
        let tables = Set(reader.tables())
        guard !tables.isDisjoint(with: domain.tables) else { throw ArchiveSyncError.incompatible(domain.title) }
        let info = try reader.checkedQuery("""
            SELECT type, sql FROM sqlite_master
            WHERE name NOT LIKE 'sqlite_%' AND sql IS NOT NULL
            ORDER BY CASE type WHEN 'table' THEN 0 ELSE 1 END, name
            """)
        var statements = [String]()
        for row in info {
            guard let sql = row["sql"] as? String, isDefinition(sql) else {
                throw ArchiveSyncError.incompatible(domain.title)
            }
            statements.append(sql)
        }
        let version = try reader.checkedQuery("PRAGMA user_version").first?["user_version"] as? Int64 ?? 0
        return Self(version: version, statements: statements)
    }

    private static func isDefinition(_ sql: String) -> Bool {
        let prefix = sql.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        return ["CREATE TABLE ", "CREATE INDEX ", "CREATE UNIQUE INDEX "].contains { prefix.hasPrefix($0) }
    }

    func create(at url: URL) throws {
        let writer = try SQLiteWriter(url: url, create: true)
        defer { writer.close() }
        for sql in statements {
            guard Self.isDefinition(sql) else { throw ArchiveSyncError.incompatible("数据库") }
            // run 仅准备并执行一条语句。
            try writer.run(sql)
        }
        try writer.exec("PRAGMA user_version = \(version)")
    }
}

struct LocalBackupRow: Sendable, Hashable {
    let table: String
    let json: String
}

/// 只在临时副本上做事务型增量插入。任何表不兼容、唯一键冲突或校验失败都不返回半成品。
enum SonyArchiveMerge {
    struct Result: Sendable {
        let data: Data
        let added: Int
    }

    static func prepare(domain: SonyBackupDomain, cloud: Data?, template: SonyBackupSchema?,
                        rows: [LocalBackupRow]) throws -> Result {
        guard !rows.isEmpty, rows.allSatisfy({ domain.tables.contains($0.table) }) else {
            throw ArchiveSyncError.incompatible(domain.title)
        }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("archive.sqlite")
        if let cloud {
            guard OfficialBackupAligner.isSQLite(cloud) else { throw ArchiveSyncError.incompatible("云端备份") }
            try cloud.write(to: url)
        } else if let template {
            try template.create(at: url)
        } else {
            throw ArchiveSyncError.missingTemplate
        }

        let added = try merge(rows: rows, domain: domain, url: url)
        if added == 0, let cloud { return Result(data: cloud, added: 0) }
        let reader = try SQLiteReader(url: url)
        defer { reader.close() }
        guard try reader.checkedQuery("PRAGMA integrity_check").first?.values.first as? String == "ok",
              try reader.checkedQuery("PRAGMA foreign_key_check").isEmpty else {
            throw ArchiveSyncError.incompatible(domain.title)
        }
        let data = try Data(contentsOf: url)
        guard data.count <= SonyCloudBackupUploader.maxUploadBytes else { throw SonyCloudBackupError.tooLarge(data.count) }
        return Result(data: data, added: added)
    }

    private static func merge(rows: [LocalBackupRow], domain: SonyBackupDomain, url: URL) throws -> Int {
        let writer = try SQLiteWriter(url: url)
        defer { writer.close() }
        let reader = try SQLiteReader(url: url)
        defer { reader.close() }
        let groups = Dictionary(grouping: rows, by: \.table)
        var additions = 0
        try writer.exec("PRAGMA trusted_schema=OFF; PRAGMA foreign_keys=ON; BEGIN IMMEDIATE; PRAGMA defer_foreign_keys=ON;")
        for table in domain.tables {
            guard let local = groups[table] else { continue }
            try Task.checkCancellation()
            guard try reader.checkedQuery("SELECT name FROM sqlite_master WHERE type='trigger' AND tbl_name='\(table)'").isEmpty
            else { throw ArchiveSyncError.incompatible(table) }
            let info = try reader.checkedQuery("PRAGMA table_info(\(identifier(table)))")
            let primary = info.filter { ($0["pk"] as? Int64 ?? 0) != 0 }
            let automaticID = primary.count == 1 &&
                (primary.first?["name"] as? String)?.lowercased() == "id" &&
                (primary.first?["type"] as? String)?.uppercased() == "INTEGER"
            let columns = info.compactMap { $0["name"] as? String }.filter { !(automaticID && $0.lowercased() == "id") }
            guard !columns.isEmpty else { throw ArchiveSyncError.incompatible(table) }
            let blobs = Set(info.filter { ($0["type"] as? String)?.uppercased() == "BLOB" }.compactMap { $0["name"] as? String })
            let columnList = columns.map(identifier).joined(separator: ",")
            let values = Array(repeating: "?", count: columns.count).joined(separator: ",")
            let sql = "INSERT OR ABORT INTO \(identifier(table)) (\(columnList)) VALUES (\(values))"
            let existing = try reader.checkedQuery("SELECT \(columnList) FROM \(identifier(table))")
            var seen = Set<Data>()
            for row in existing { seen.insert(try signature(row, columns)) }
            let required = Set(columns)
            for item in local {
                guard var row = try JSONSerialization.jsonObject(with: Data(item.json.utf8)) as? [String: Any] else {
                    throw ArchiveSyncError.incompatible(table)
                }
                if automaticID { row.removeValue(forKey: "id"); row.removeValue(forKey: "ID") }
                guard Set(row.keys) == required else { throw ArchiveSyncError.incompatible(table) }
                guard seen.insert(try signature(row, columns)).inserted else { continue }
                let bindings: [Any] = try columns.map { column -> Any in
                    guard let value = row[column] else { throw ArchiveSyncError.incompatible(table) }
                    if blobs.contains(column), let text = value as? String {
                        guard let data = Data(base64Encoded: text) else { throw ArchiveSyncError.incompatible(table) }
                        return data
                    }
                    guard value is String || value is NSNumber || value is NSNull else { throw ArchiveSyncError.incompatible(table) }
                    return value
                }
                try writer.run(sql, bindings)
                additions += 1
            }
        }
        try writer.exec("COMMIT")
        return additions
    }

    private static func identifier(_ value: String) -> String {
        "\"" + value.replacingOccurrences(of: "\"", with: "\"\"") + "\""
    }

    private static func signature(_ row: [String: Any], _ columns: [String]) throws -> Data {
        try JSONSerialization.data(withJSONObject: columns.map { row[$0] ?? NSNull() }, options: [.sortedKeys])
    }
}
