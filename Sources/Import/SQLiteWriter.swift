import Foundation
import SQLite3

enum SQLiteWriteError: LocalizedError {
    case open(String)
    case exec(String, String)
    case prepare(String)
    case step(String)

    var errorDescription: String? {
        switch self {
        case .open(let message):
            return "无法打开数据库：\(message)"
        case .exec(let sql, let message):
            return "执行 SQL 失败（\(sql.prefix(60))）：\(message)"
        case .prepare(let message):
            return "准备 SQL 失败：\(message)"
        case .step(let message):
            return "执行 SQL 失败：\(message)"
        }
    }
}

/// 最小的 SQLite 写入封装（仅用于本机临时副本与合并后的官方备份，不直接修改 Sound Connect 数据）。
final class SQLiteWriter {
    private var handle: OpaquePointer?

    init(url: URL, create: Bool = false) throws {
        var db: OpaquePointer?
        let flags = SQLITE_OPEN_READWRITE | (create ? SQLITE_OPEN_CREATE : 0)
        let result = sqlite3_open_v2(url.path, &db, flags, nil)
        guard result == SQLITE_OK, let db else {
            let message = db.map { String(cString: sqlite3_errmsg($0)) } ?? "open failed"
            if let db { sqlite3_close(db) }
            throw SQLiteWriteError.open(message)
        }
        handle = db
    }

    deinit {
        if let handle { sqlite3_close(handle) }
    }

    func close() {
        if let handle {
            sqlite3_close(handle)
            self.handle = nil
        }
    }

    private func database() throws -> OpaquePointer {
        guard let handle else { throw SQLiteWriteError.open("database closed") }
        return handle
    }

    func exec(_ sql: String) throws {
        let db = try database()
        var errorPointer: UnsafeMutablePointer<CChar>?
        let result = sqlite3_exec(db, sql, nil, nil, &errorPointer)
        guard result == SQLITE_OK else {
            let message = errorPointer.map { String(cString: $0) } ?? String(cString: sqlite3_errmsg(db))
            if let errorPointer { sqlite3_free(errorPointer) }
            throw SQLiteWriteError.exec(sql, message)
        }
    }

    /// 执行带 `?` 占位符的语句。值支持 Int / Int64 / Double / String / Data / NSNull。
    func run(_ sql: String, _ values: [Any] = []) throws {
        let db = try database()
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK, let statement else {
            throw SQLiteWriteError.prepare(String(cString: sqlite3_errmsg(db)))
        }
        defer { sqlite3_finalize(statement) }

        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        for (offset, value) in values.enumerated() {
            let index = Int32(offset + 1)
            let code: Int32
            switch value {
            case is NSNull:
                code = sqlite3_bind_null(statement, index)
            case let number as Int64:
                code = sqlite3_bind_int64(statement, index, number)
            case let number as Int:
                code = sqlite3_bind_int64(statement, index, Int64(number))
            case let number as Double:
                code = sqlite3_bind_double(statement, index, number)
            case let text as String:
                code = sqlite3_bind_text(statement, index, text, Int32(text.utf8.count), transient)
            case let data as Data:
                code = data.isEmpty ? sqlite3_bind_zeroblob(statement, index, 0) : data.withUnsafeBytes { raw in
                    sqlite3_bind_blob(statement, index, raw.baseAddress, Int32(data.count), transient)
                }
            default:
                code = sqlite3_bind_text(statement, index, "\(value)", -1, transient)
            }
            guard code == SQLITE_OK else {
                throw SQLiteWriteError.prepare(String(cString: sqlite3_errmsg(db)))
            }
        }
        guard sqlite3_step(statement) == SQLITE_DONE else {
            throw SQLiteWriteError.step(String(cString: sqlite3_errmsg(db)))
        }
    }
}
