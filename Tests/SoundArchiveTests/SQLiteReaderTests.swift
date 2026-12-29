import XCTest
import SQLite3
@testable import SoundArchive

/// SQLiteReader 的读取行为测试。数据全部由 FixtureBuilder 合成。
final class SQLiteReaderTests: XCTestCase {

    private var directory: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("SQLiteReaderTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let directory { try? FileManager.default.removeItem(at: directory) }
        directory = nil
        try super.tearDownWithError()
    }

    /// 建表、插入、读取的最小闭环。
    func testReadsRowsAndColumns() throws {
        let url = directory.appendingPathComponent("basic.db")
        try FixtureBuilder.makeDatabase(at: url, statements: [
            "CREATE TABLE sample (id INTEGER, title TEXT, ratio REAL)",
            "INSERT INTO sample VALUES (1, 'alpha', 1.5)",
            "INSERT INTO sample VALUES (2, 'beta', 2.5)"
        ])

        let reader = try SQLiteReader(url: url)
        defer { reader.close() }

        XCTAssertEqual(reader.tables(), ["sample"])

        let rows = reader.query("SELECT * FROM \"sample\"")
        XCTAssertEqual(rows.count, 2)

        // 排序不保证，按 id 归一化后断言。
        let sorted = rows.sorted { (($0["id"] as? Int64) ?? 0) < (($1["id"] as? Int64) ?? 0) }
        XCTAssertEqual(sorted[0]["title"] as? String, "alpha")
        XCTAssertEqual(sorted[1]["title"] as? String, "beta")
        XCTAssertEqual(sorted[0]["ratio"] as? Double, 1.5)
    }

    /// `tables()` 必须排除 SQLite 内部表。
    func testTablesExcludesInternalTables() throws {
        let url = directory.appendingPathComponent("internal.db")
        try FixtureBuilder.makeDatabase(at: url, statements: [
            "CREATE TABLE visible (id INTEGER)",
            "CREATE TABLE another (id INTEGER)",
            // AUTOINCREMENT 会创建 sqlite_sequence 内部表。
            "CREATE TABLE withSequence (id INTEGER PRIMARY KEY AUTOINCREMENT, note TEXT)",
            "INSERT INTO withSequence (note) VALUES ('x')"
        ])

        let reader = try SQLiteReader(url: url)
        defer { reader.close() }

        let tables = reader.tables()
        XCTAssertTrue(tables.contains("visible"))
        XCTAssertTrue(tables.contains("another"))
        XCTAssertFalse(tables.contains("sqlite_sequence"), "内部表不应出现在结果中")
    }

    /// NULL 值应映射为 NSNull，而不是被丢弃或崩溃。
    func testNullColumnBecomesNSNull() throws {
        let url = directory.appendingPathComponent("nulls.db")
        try FixtureBuilder.makeDatabase(at: url, statements: [
            "CREATE TABLE t (id INTEGER, maybe TEXT)",
            "INSERT INTO t VALUES (1, NULL)"
        ])

        let reader = try SQLiteReader(url: url)
        defer { reader.close() }

        let rows = reader.query("SELECT * FROM \"t\"")
        XCTAssertEqual(rows.count, 1)
        XCTAssertTrue(rows[0]["maybe"] is NSNull, "NULL 列应映射为 NSNull")
    }

    /// BLOB 列以 base64 字符串返回，避免测试中处理裸字节。
    func testBlobColumnBecomesBase64() throws {
        let url = directory.appendingPathComponent("blob.db")
        try FixtureBuilder.makeDatabase(at: url, statements: [
            "CREATE TABLE t (id INTEGER, payload BLOB)",
            "INSERT INTO t VALUES (1, x'414243')"
        ])

        let reader = try SQLiteReader(url: url)
        defer { reader.close() }

        let rows = reader.query("SELECT * FROM \"t\"")
        XCTAssertEqual(rows.count, 1)
        // 'ABC' 的 base64。
        XCTAssertEqual(rows[0]["payload"] as? String, "QUJD")
    }

    /// 非法 SQL 应返回空数组而不是抛出。
    func testInvalidQueryReturnsEmpty() throws {
        let url = directory.appendingPathComponent("invalid.db")
        try FixtureBuilder.makeDatabase(at: url, statements: ["CREATE TABLE t (id INTEGER)"])

        let reader = try SQLiteReader(url: url)
        defer { reader.close() }

        XCTAssertTrue(reader.query("SELECT * FROM \"no_such_table\"").isEmpty)
    }

    /// 打开不存在的文件应抛出 open 错误。
    func testOpeningMissingFileThrows() {
        let url = directory.appendingPathComponent("does-not-exist.db")
        XCTAssertThrowsError(try SQLiteReader(url: url))
    }
}
