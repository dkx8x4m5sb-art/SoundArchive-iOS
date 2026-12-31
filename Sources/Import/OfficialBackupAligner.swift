import Foundation

struct OfficialBackupTableReport: Identifiable, Sendable {
    let table: String
    let cloudRows: Int
    let localRows: Int
    let addedRows: Int

    var mergedRows: Int { cloudRows + addedRows }
    var id: String { table }
}

struct OfficialBackupAlignmentReport: Sendable {
    let key: String
    let tables: [OfficialBackupTableReport]
    let warnings: [String]

    var cloudRows: Int { tables.reduce(0) { $0 + $1.cloudRows } }
    var localRows: Int { tables.reduce(0) { $0 + $1.localRows } }
    var addedRows: Int { tables.reduce(0) { $0 + $1.addedRows } }
    var mergedRows: Int { tables.reduce(0) { $0 + $1.mergedRows } }
}

enum OfficialBackupAlignError: LocalizedError {
    case notSQLite(String)
    case integrityCheck(String)

    var errorDescription: String? {
        switch self {
        case .notSQLite(let key):
            return "\(key) 不是 SQLite 备份，无法按官方数据库对齐。"
        case .integrityCheck(let message):
            return "合并后的数据库完整性检查失败：\(message)"
        }
    }
}

/// 官方备份对齐：以云端 SQLite 备份为底，把本机官方容器数据库中缺少的行补进去。
///
/// 合并规则：
/// - 只处理两边都存在的列（自动跳过 `id` 等自增主键，由 SQLite 重新分配）；
/// - 行内容按全部共有列做规范化签名比对，忽略主键与列顺序；
/// - 云端独有的行保留，本机独有的行追加，两边完全相同的行不重复写入；
/// - 结果做 `PRAGMA integrity_check`，失败则直接报错、不返回半成品。
enum OfficialBackupAligner {
    static func isSQLite(_ data: Data) -> Bool {
        data.count >= 16 && data.prefix(15) == Data("SQLite format 3".utf8)
    }

    static func merge(cloud: Data, local: Data, key: String) throws -> (data: Data, report: OfficialBackupAlignmentReport) {
        guard isSQLite(cloud), isSQLite(local) else {
            throw OfficialBackupAlignError.notSQLite(key)
        }
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("SoundArchive-Align-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let mergedURL = directory.appendingPathComponent("merged.sqlite")
        let localURL = directory.appendingPathComponent("local.sqlite")
        try cloud.write(to: mergedURL)
        try local.write(to: localURL)

        var reports: [OfficialBackupTableReport] = []
        var warnings: [String] = []

        do {
            let writer = try SQLiteWriter(url: mergedURL)
            defer { writer.close() }
            try writer.exec("PRAGMA foreign_keys=OFF;")
            let cloudReader = try SQLiteReader(url: mergedURL)
            defer { cloudReader.close() }
            let localReader = try SQLiteReader(url: localURL)
            defer { localReader.close() }

            let cloudTables = Set(cloudReader.tables())
            for table in localReader.tables() where !table.hasPrefix("sqlite_") {
                let localRows = localReader.query("SELECT * FROM \(quoteIdentifier(table))")
                var cloudColumns: [String]

                if cloudTables.contains(table) {
                    cloudColumns = columns(of: table, in: cloudReader)
                } else if let ddl = tableSQL(of: table, in: localReader) {
                    do {
                        try writer.exec(ddl)
                        cloudColumns = columns(of: table, in: cloudReader)
                    } catch {
                        warnings.append("无法在云端备份中创建表 \(table)：\(error.localizedDescription)")
                        continue
                    }
                } else {
                    if !localRows.isEmpty {
                        warnings.append("云端备份缺少表 \(table)，已跳过")
                    }
                    continue
                }

                guard !cloudColumns.isEmpty else { continue }
                let cloudRows = cloudReader.query("SELECT * FROM \(quoteIdentifier(table))")
                let shared = cloudColumns.filter { column in
                    column != "id" && (localRows.first?[column] != nil || localRows.isEmpty)
                }
                guard !shared.isEmpty else { continue }

                var seen = Set(cloudRows.map { signature(row: $0, columns: shared) })
                var added = 0
                let columnList = shared.map(quoteIdentifier).joined(separator: ", ")
                let placeholders = Array(repeating: "?", count: shared.count).joined(separator: ", ")
                let insertSQL = "INSERT INTO \(quoteIdentifier(table)) (\(columnList)) VALUES (\(placeholders))"

                for row in localRows {
                    let key = signature(row: row, columns: shared)
                    guard seen.insert(key).inserted else { continue }
                    let values = shared.map { row[$0] ?? NSNull() }
                    do {
                        try writer.run(insertSQL, values)
                        added += 1
                    } catch {
                        warnings.append("写入 \(table) 失败：\(error.localizedDescription)")
                        seen.remove(key)
                        break
                    }
                }
                reports.append(OfficialBackupTableReport(table: table,
                                                         cloudRows: cloudRows.count,
                                                         localRows: localRows.count,
                                                         addedRows: added))
            }
        }

        let reader = try SQLiteReader(url: mergedURL)
        defer { reader.close() }
        let integrity = reader.query("PRAGMA integrity_check")
        let first = integrity.first?.values.first as? String ?? ""
        guard first.lowercased() == "ok" else {
            throw OfficialBackupAlignError.integrityCheck(first.isEmpty ? "未知错误" : first)
        }
        let data = try Data(contentsOf: mergedURL, options: .mappedIfSafe)
        let report = OfficialBackupAlignmentReport(key: key, tables: reports, warnings: warnings)
        return (data, report)
    }

    // MARK: - 辅助

    private static func quoteIdentifier(_ name: String) -> String {
        "\"\(name.replacingOccurrences(of: "\"", with: "\"\""))\""
    }

    private static func columns(of table: String, in reader: SQLiteReader) -> [String] {
        reader.query("PRAGMA table_info(\(quoteIdentifier(table)))").compactMap { $0["name"] as? String }
    }

    private static func tableSQL(of table: String, in reader: SQLiteReader) -> String? {
        let escaped = table.replacingOccurrences(of: "'", with: "''")
        let rows = reader.query("SELECT sql FROM sqlite_master WHERE type='table' AND name='\(escaped)'")
        return rows.first?["sql"] as? String
    }

    private static func signature(row: [String: Any], columns: [String]) -> String {
        columns.map { column in
            let value = row[column]
            if value == nil || value is NSNull { return "\(column)=null" }
            if let number = value as? Int64 { return "\(column)=i:\(number)" }
            if let number = value as? Int { return "\(column)=i:\(number)" }
            if let number = value as? Double { return "\(column)=f:\(number)" }
            if let text = value as? String { return "\(column)=s:\(text)" }
            return "\(column)=o:\(String(describing: value))"
        }
        .joined(separator: "\u{1E}")
    }
}
