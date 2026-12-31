import Foundation
import SQLite3

enum SQLiteReadError: Error {
    case open(String)
    case prepare(String)
    case read(String)
}

struct SQLiteReader {
    let db: OpaquePointer

    init(url: URL) throws {
        var handle: OpaquePointer?
        let result = sqlite3_open_v2(url.path, &handle, SQLITE_OPEN_READONLY, nil)
        guard result == SQLITE_OK, let handle else {
            throw SQLiteReadError.open(String(cString: sqlite3_errmsg(handle)))
        }
        self.db = handle
    }

    func tables() -> [String] {
        query("SELECT name FROM sqlite_master WHERE type='table' AND name NOT LIKE 'sqlite_%'")
            .compactMap { $0["name"] as? String }
    }

    func query(_ sql: String) -> [[String: Any]] {
        (try? checkedQuery(sql)) ?? []
    }

    /// 合并前不能把 SQL 错误误当作空表。
    func checkedQuery(_ sql: String) throws -> [[String: Any]] {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK, let statement else {
            throw SQLiteReadError.prepare(String(cString: sqlite3_errmsg(db)))
        }
        defer { sqlite3_finalize(statement) }

        let count = Int(sqlite3_column_count(statement))
        var output: [[String: Any]] = []
        while true {
            let status = sqlite3_step(statement)
            if status == SQLITE_DONE { break }
            guard status == SQLITE_ROW else { throw SQLiteReadError.read(String(cString: sqlite3_errmsg(db))) }
            var row: [String: Any] = [:]
            for index in 0..<count {
                guard let namePointer = sqlite3_column_name(statement, Int32(index)) else { continue }
                let name = String(cString: namePointer)
                switch sqlite3_column_type(statement, Int32(index)) {
                case SQLITE_INTEGER:
                    row[name] = sqlite3_column_int64(statement, Int32(index))
                case SQLITE_FLOAT:
                    row[name] = sqlite3_column_double(statement, Int32(index))
                case SQLITE_TEXT:
                    if let p = sqlite3_column_text(statement, Int32(index)) {
                        let length = Int(sqlite3_column_bytes(statement, Int32(index)))
                        row[name] = String(decoding: UnsafeBufferPointer(start: p, count: length), as: UTF8.self)
                    }
                case SQLITE_BLOB:
                    let length = Int(sqlite3_column_bytes(statement, Int32(index)))
                    if let p = sqlite3_column_blob(statement, Int32(index)), length > 0 {
                        row[name] = Data(bytes: p, count: length).base64EncodedString()
                    } else { row[name] = "" }
                default:
                    row[name] = NSNull()
                }
            }
            output.append(row)
        }
        return output
    }

    func close() { sqlite3_close(db) }
}
