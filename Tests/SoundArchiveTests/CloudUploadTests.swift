import XCTest
import os
@testable import SoundArchive

/// 所有请求都由本机的 URLProtocol 拦截。这里不访问 Sony 账号或网络。
@MainActor
final class CloudUploadTests: XCTestCase {
    private static let metadata = Data(#"{"meta_data_key":"custom","meta_data":[{"internal_key":"{\"format_version\":5,\"total_usage_time\":123,\"last_modified_time\":5}","other":"preserve"},{"value":"second"}]}"#.utf8)
    private static let grant = Data(#"{"upload_url":"https://storage.example.invalid/file"}"#.utf8)
    private let blob = Data("synthetic".utf8)
    private let key = SonyBackupDomain.usage.rawValue
    private var folder: URL!
    private var session: URLSession!
    private var uploader: SonyCloudBackupUploader!

    override func setUp() async throws {
        folder = try FixtureBuilder.makeTemporaryDirectory { _ in }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StubURLProtocol.self]
        session = URLSession(configuration: configuration)
        uploader = SonyCloudBackupUploader(session: session, journalDirectory: folder)
    }

    override func tearDown() async throws {
        session.invalidateAndCancel()
        StubURLProtocol.handler = nil
        if let folder { try? FileManager.default.removeItem(at: folder) }
    }

    func testMetadataPreservesOfficialFieldsAndSecondaryEntries() throws {
        let data = try SonyCloudBackupUploader.metadataBody(key: key, existing: Self.metadata, timestamp: 99)
        let object = try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(object["meta_data_key"] as? String, "custom")
        let list = try XCTUnwrap(object["meta_data"] as? [[String: Any]])
        XCTAssertEqual(list.count, 2)
        XCTAssertEqual(list.last?["value"] as? String, "second")
        XCTAssertEqual(list.first?["other"] as? String, "preserve")
        let detail = SonyCloudBackupUploader.parseInternalKey(list.first?["internal_key"] as? String)
        XCTAssertEqual(detail["format_version"] as? Int, 5)
        XCTAssertEqual(detail["total_usage_time"] as? Int, 123)
        XCTAssertEqual(detail["last_modified_time"] as? Int, 99)
    }

    func testDeniedUploadURLNeverFallsBackToCreation() async throws {
        let metadata = Self.metadata
        StubURLProtocol.handler = { request in
            XCTAssertEqual(request.httpMethod, "GET")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer example")
            if request.url?.lastPathComponent == "meta_data" { return (200, metadata) }
            XCTAssertEqual(request.url?.lastPathComponent, "upload_url")
            return (403, Data())
        }
        do {
            try await uploader.upload(data: blob, key: key, account: "A", accessToken: "example") {}
            XCTFail("权限错误应停止上传")
        } catch SonyCloudBackupError.httpStatus(let code, _) {
            XCTAssertEqual(code, 403)
        }
        XCTAssertFalse(uploader.hasPendingMetadata(account: "A", key: key))
    }

    private func interruptAfterFileUpload(creating: Bool) async throws {
        let metadata = Self.metadata
        let grant = Self.grant
        StubURLProtocol.handler = { request in
            if request.url?.host == "storage.example.invalid" {
                XCTAssertNil(request.value(forHTTPHeaderField: "Authorization"))
                XCTAssertEqual(request.httpMethod, "PUT")
                XCTAssertEqual(request.value(forHTTPHeaderField: "Content-Type"), "binary/octet-stream")
                return (200, Data())
            }
            switch (request.httpMethod, request.url?.lastPathComponent) {
            case ("GET", "meta_data") where !creating: return (200, metadata)
            case ("GET", "upload_url") where !creating: return (200, grant)
            case ("POST", "media_data") where creating: return (201, grant)
            case ("PUT", "meta_data"): return (503, Data())
            default: XCTFail("意外的云端请求"); return (400, Data())
            }
        }
        do {
            try await uploader.upload(data: blob, key: key, account: "A", accessToken: "example", creating: creating) {}
            XCTFail("元数据写入失败时不能标记完成")
        } catch SonyCloudBackupError.httpStatus(let code, _) {
            XCTAssertEqual(code, 503)
        }
        XCTAssertTrue(uploader.hasPendingMetadata(account: "A", key: key))
        XCTAssertFalse(uploader.hasPendingMetadata(account: "B", key: key))
    }

    func testRetryAfterRelaunchCompletesOnlyMatchingMetadata() async throws {
        for creating in [false, true] {
            try await interruptAfterFileUpload(creating: creating)
            let metadata = Self.metadata
            let retried = OSAllocatedUnfairLock(initialState: 0)
            StubURLProtocol.handler = { request in
                XCTAssertEqual(request.url?.lastPathComponent, "meta_data")
                if request.httpMethod == "GET" { return creating ? (404, Data()) : (200, metadata) }
                XCTAssertEqual(request.httpMethod, "PUT")
                retried.withLock { $0 += 1 }
                return (204, Data())
            }
            let fresh = SonyCloudBackupUploader(session: session, journalDirectory: folder)
            try await fresh.recoverMetadata(account: "A", key: key, cloud: blob, accessToken: "renewed") {}
            XCTAssertFalse(fresh.hasPendingMetadata(account: "A", key: key))
            XCTAssertEqual(retried.withLock { $0 }, 1)
        }
    }

    func testStaleAccountAndFileCannotReceivePriorMetadata() async throws {
        try await interruptAfterFileUpload(creating: false)
        StubURLProtocol.handler = { _ in XCTFail("不应访问云端"); return (403, Data()) }
        try await uploader.recoverMetadata(account: "B", key: key, cloud: blob, accessToken: "example") {}
        XCTAssertTrue(uploader.hasPendingMetadata(account: "A", key: key))
        try await uploader.recoverMetadata(account: "A", key: key, cloud: Data([4]), accessToken: "example") {}
        XCTAssertFalse(uploader.hasPendingMetadata(account: "A", key: key))
    }
}
