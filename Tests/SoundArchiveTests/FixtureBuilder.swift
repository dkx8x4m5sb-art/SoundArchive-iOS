import Foundation
import SQLite3
import ZIPFoundation

/// 合成测试数据生成器。
///
/// 全部数据由代码生成，字段名与真实 Sony Sound Connect 备份一致，
/// 但数值与标识均为虚构，仓库中不存放任何真实备份文件。
enum FixtureError: Error {
    case sqlite(String)
    case zip(String)
}

enum FixtureBuilder {

    // MARK: - SQLite

    /// 在指定路径创建 SQLite 数据库并依次执行建表与插入语句。
    static func makeDatabase(at url: URL, statements: [String]) throws {
        var handle: OpaquePointer?
        let flags = SQLITE_OPEN_CREATE | SQLITE_OPEN_READWRITE
        guard sqlite3_open_v2(url.path, &handle, flags, nil) == SQLITE_OK, let handle else {
            let message = handle.flatMap { String(cString: sqlite3_errmsg($0)) } ?? "open failed"
            if let handle { sqlite3_close(handle) }
            throw FixtureError.sqlite(message)
        }
        defer { sqlite3_close(handle) }

        for sql in statements {
            var errorPointer: UnsafeMutablePointer<CChar>?
            if sqlite3_exec(handle, sql, nil, nil, &errorPointer) != SQLITE_OK {
                let message = errorPointer.map { String(cString: $0) } ?? "exec failed"
                if let errorPointer { sqlite3_free(errorPointer) }
                throw FixtureError.sqlite(message)
            }
        }
    }

    /// 创建临时目录，调用 body 生成内容后返回目录 URL。
    static func makeTemporaryDirectory(_ body: (URL) throws -> Void) throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("SoundArchiveFixture-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try body(directory)
        return directory
    }

    /// 把若干文件按给定相对路径打包成 ZIP。
    static func makeArchive(at archiveURL: URL, entries: [(path: String, fileURL: URL)]) throws {
        let archive = try Archive(url: archiveURL, accessMode: .create)
        for entry in entries {
            try archive.addEntry(with: entry.path, fileURL: entry.fileURL)
        }
    }

    // MARK: - 合成数据库

    /// 生成一份形似 Sound Connect 备份的目录结构，返回其中的数据库文件。
    ///
    /// - Parameters:
    ///   - root: 存放目录。
    ///   - logRows: `sl_log_data` 行数。
    ///   - useTimeRows: `yh_use_time` 行数。
    ///   - includeDeviceTable: 是否生成 `sl_device` 表。
    static func makeBackupLayout(
        root: URL,
        logRows: Int = 3,
        useTimeRows: Int = 2,
        includeDeviceTable: Bool = true
    ) throws -> [URL] {
        var produced: [URL] = []

        let mainDB = root.appendingPathComponent("sl_main_data_repository.db")
        var mainStatements = [
            """
            CREATE TABLE sl_log_data (
                device_unique_id TEXT,
                corrected_time_stamp INTEGER,
                time_stamp INTEGER,
                accumulated_sound_pressure REAL,
                accumulated_view_time REAL,
                rtc_reset_counter INTEGER
            )
            """
        ]
        // 固定基准时间，便于断言；每行间隔 1 小时。
        let baseMillis: Int64 = 1_763_000_000_000
        for index in 0..<logRows {
            let corrected = baseMillis + Int64(index) * 3_600_000
            let fallback = baseMillis / 1000 + Int64(index) * 3_600
            let pressure = Double(index + 1) * 12.5
            mainStatements.append(
                """
                INSERT INTO sl_log_data
                VALUES ('SYNTH-DEVICE-A', \(corrected), \(fallback), \(pressure), \(index * 60), \(index / 2))
                """
            )
        }
        if includeDeviceTable {
            mainStatements.append(
                """
                CREATE TABLE sl_device (
                    unique_id TEXT,
                    name TEXT,
                    color INTEGER
                )
                """
            )
            mainStatements.append(
                "INSERT INTO sl_device VALUES ('SYNTH-DEVICE-A', 'SYNTH WH-1000XM5', 7)"
            )
        }
        try makeDatabase(at: mainDB, statements: mainStatements)
        produced.append(mainDB)

        let headphonesDB = root.appendingPathComponent("your_headphones.db")
        var headphoneStatements = [
            """
            CREATE TABLE yh_use_time (
                start_time INTEGER,
                end_time INTEGER,
                device_unique_id TEXT
            )
            """
        ]
        for index in 0..<useTimeRows {
            let start = baseMillis + Int64(index) * 7_200_000
            // 每次会话时长 (index + 1) * 30 分钟。
            let end = start + Int64(index + 1) * 1_800_000
            headphoneStatements.append(
                "INSERT INTO yh_use_time VALUES (\(start), \(end), 'SYNTH-DEVICE-A')"
            )
        }
        try makeDatabase(at: headphonesDB, statements: headphoneStatements)
        produced.append(headphonesDB)

        return produced
    }

    /// 生成一个完整的合成备份 ZIP，返回其 URL。
    static func makeBackupArchive(
        logRows: Int = 3,
        useTimeRows: Int = 2,
        includeRealm: Bool = false
    ) throws -> URL {
        let root = try makeTemporaryDirectory { root in
            _ = try makeBackupLayout(root: root, logRows: logRows, useTimeRows: useTimeRows)
            if includeRealm {
                let realm = root.appendingPathComponent("synthetic.realm")
                try Data("SYNTHETIC-REALM-PLACEHOLDER".utf8).write(to: realm)
            }
        }
        defer { try? FileManager.default.removeItem(at: root) }

        let archiveURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("SoundArchiveFixture-\(UUID().uuidString).zip")

        let entries = try FileManager.default
            .contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
            .map { (path: "Library/Application Support/databases/\($0.lastPathComponent)", fileURL: $0) }

        try makeArchive(at: archiveURL, entries: entries)
        return archiveURL
    }
}
