import XCTest
@testable import SoundArchive

private final class MemorySessionStorage: SonySessionStorage {
    var data: Data?
    func load() -> Data? { data }
    func save(_ data: Data) { self.data = data }
    func delete() { data = nil }
}

/// 仅用于测试的 URLProtocol 桩：按静态 handler 返回固定响应。
private final class StubURLProtocol: URLProtocol {
    nonisolated(unsafe) static var handler: (@Sendable (URLRequest) -> (Int, Data))?

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let handler = Self.handler else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        let (status, data) = handler(request)
        let response = HTTPURLResponse(url: request.url ?? URL(string: "https://example.com")!,
                                       statusCode: status, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

private func base64URL(_ text: String) -> String {
    Data(text.utf8).base64EncodedString()
        .replacingOccurrences(of: "+", with: "-")
        .replacingOccurrences(of: "/", with: "_")
        .replacingOccurrences(of: "=", with: "")
}

@MainActor
final class SonySessionTests: XCTestCase {
    override func tearDown() {
        StubURLProtocol.handler = nil
        super.tearDown()
    }

    // MARK: - 账号脱敏

    func testMaskKeepsHeadAndTail() {
        XCTAssertEqual(SonyAccountMask.mask("13812345678"), "138****5678")
        XCTAssertEqual(SonyAccountMask.mask("138****5678"), "138****5678")
        XCTAssertEqual(SonyAccountMask.mask("123456789012345678"), "123***********5678")
        XCTAssertEqual(SonyAccountMask.mask(" 13812345678 "), "138****5678")
        XCTAssertEqual(SonyAccountMask.mask(""), "")
        XCTAssertEqual(SonyAccountMask.mask("ab"), "**")
    }

    // MARK: - Token 声明解析

    func testTokenClaimsExtractsAccountIdentifier() {
        let header = "eyJhbGciOiJSUzI1NiJ9"
        let phoneJWT = "\(header).\(base64URL(#"{"phone_number":"13812345678"}"#)).sig"
        XCTAssertEqual(SonyTokenClaims.accountIdentifier(fromJWT: phoneJWT), "13812345678")

        let fallbackJWT = "\(header).\(base64URL(#"{"idp_identifier_id":"123456789012345678","sub":"abc"}"#)).sig"
        XCTAssertEqual(SonyTokenClaims.accountIdentifier(fromJWT: fallbackJWT), "123456789012345678")

        XCTAssertNil(SonyTokenClaims.accountIdentifier(fromJWT: "not-a-jwt"))
        XCTAssertNil(SonyTokenClaims.accountIdentifier(fromJWT: "header.@@@.sig"))
    }

    // MARK: - 会话持久化

    func testSignInPersistsSessionAndMaskedAccount() {
        let storage = MemorySessionStorage()
        let store = SonySessionStore(storage: storage, config: .cn(clientID: "test-client"))
        XCTAssertFalse(store.isSignedIn)

        let response = SonyTokenResponse(accessToken: "access-1", refreshToken: "refresh-1",
                                         idToken: nil, tokenType: "Bearer", expiresIn: 1800)
        store.signIn(response: response, account: "13812345678")

        XCTAssertTrue(store.isSignedIn)
        XCTAssertEqual(store.accountLabel, "138****5678")
        XCTAssertEqual(store.refreshToken, "refresh-1")
        XCTAssertNotNil(storage.data)

        // 新实例从存储恢复，模拟重新进入页面 / 重启 App
        let restored = SonySessionStore(storage: storage, config: .cn(clientID: "test-client"))
        XCTAssertTrue(restored.isSignedIn)
        XCTAssertEqual(restored.accessToken, "access-1")
        XCTAssertEqual(restored.accountLabel, "138****5678")

        restored.signOut()
        XCTAssertFalse(restored.isSignedIn)
        XCTAssertEqual(restored.accountLabel, "")
        XCTAssertNil(storage.data)
    }

    func testSignInFallsBackToTokenIdentifierWhenAccountMissing() {
        let storage = MemorySessionStorage()
        let store = SonySessionStore(storage: storage, config: .cn(clientID: "test-client"))
        let jwt = "h.\(base64URL(#"{"idp_identifier_id":"123456789012345678"}"#)).s"
        let response = SonyTokenResponse(accessToken: jwt, refreshToken: "r",
                                         idToken: nil, tokenType: "Bearer", expiresIn: 1800)
        store.signIn(response: response, account: nil)
        XCTAssertEqual(store.accountLabel, "123***********5678")
    }

    // MARK: - 自动续期

    private func makeExpiredStore(storage: MemorySessionStorage, status: Int, body: String) -> (SonySessionStore, URLSession) {
        let record = #"{"accessToken":"old","refreshToken":"refresh-1","expiresAt":1,"accountLabel":"138****5678"}"#
        storage.data = Data(record.utf8)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StubURLProtocol.self]
        let session = URLSession(configuration: configuration)
        StubURLProtocol.handler = { _ in (status, Data(body.utf8)) }
        let client = SonyOAuthClient(config: .cn(clientID: "test-client"), session: session)
        let store = SonySessionStore(storage: storage, config: .cn(clientID: "test-client"), client: client)
        return (store, session)
    }

    func testValidAccessTokenRefreshesExpiredToken() async throws {
        let storage = MemorySessionStorage()
        let body = #"{"access_token":"new-token","token_type":"Bearer","expires_in":1800,"refresh_token_expires_in":2591940,"scope":"openid profile"}"#
        let (store, session) = makeExpiredStore(storage: storage, status: 200, body: body)
        defer { session.invalidateAndCancel() }

        let token = try await store.validAccessToken()
        XCTAssertEqual(token, "new-token")
        XCTAssertEqual(store.accessToken, "new-token")
        // Sony 刷新响应不返回新的 refresh_token，应沿用旧值
        XCTAssertEqual(store.refreshToken, "refresh-1")
        XCTAssertTrue(store.isSignedIn)
        XCTAssertNotNil(storage.data)
    }

    func testValidAccessTokenClearsSessionWhenRefreshRejected() async {
        let storage = MemorySessionStorage()
        let body = #"{"error":"invalid_grant","error_description":"refresh token expired"}"#
        let (store, session) = makeExpiredStore(storage: storage, status: 400, body: body)
        defer { session.invalidateAndCancel() }

        do {
            _ = try await store.validAccessToken()
            XCTFail("过期的 refresh_token 应抛出错误")
        } catch {
            XCTAssertTrue(error is SonySessionError)
            XCTAssertEqual(error.localizedDescription, SonySessionError.expired.localizedDescription)
            XCTAssertFalse(store.isSignedIn)
            XCTAssertNil(storage.data)
        }
    }

    // MARK: - 云端错误详情

    func testCloudErrorDetailIncludesServerMessage() {
        let data = Data(#"{"error_code":"E40100","message":"token expired"}"#.utf8)
        XCTAssertEqual(SonyCloudBackupClient.errorDetail(endpoint: "/media_data", data: data),
                       "/media_data（token expired）")
        XCTAssertEqual(SonyCloudBackupClient.errorDetail(endpoint: "/media_data", data: Data("oops".utf8)),
                       "/media_data")
    }
}
