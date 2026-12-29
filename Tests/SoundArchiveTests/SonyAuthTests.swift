import XCTest
@testable import SoundArchive

final class SonyAuthTests: XCTestCase {
    /// RFC 7636 附录 B 的标准向量：验证 S256 challenge 计算正确。
    func testPKCEChallengeMatchesRFC7636Vector() {
        let pkce = SonyPKCE(verifier: "dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk")
        XCTAssertEqual(pkce.challenge, "E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM")
    }

    func testRandomPKCEValuesAreURLSafe() {
        let pkce = SonyPKCE()
        for value in [pkce.verifier, pkce.challenge, pkce.state, pkce.nonce] {
            XCTAssertFalse(value.isEmpty)
            XCTAssertNil(value.rangeOfCharacter(from: CharacterSet(charactersIn: "+/=")))
        }
        XCTAssertGreaterThanOrEqual(pkce.verifier.count, 43)
        XCTAssertNotEqual(pkce.state, SonyPKCE().state)
    }

    func testAuthorizationURLContainsRequiredParameters() throws {
        let config = SonyAuthConfig.cn(clientID: "test-client")
        let client = SonyOAuthClient(config: config)
        let pkce = SonyPKCE(verifier: "verifier", state: "state-1", nonce: "nonce-1")
        let url = try client.makeAuthorizationURL(pkce: pkce)

        let components = try XCTUnwrap(URLComponents(url: url, resolvingAgainstBaseURL: false))
        XCTAssertEqual(components.host, "v1.api-auth.seeds.sony.com.cn")
        XCTAssertEqual(components.path, "/user/authorize")

        let items = Dictionary(uniqueKeysWithValues: (components.queryItems ?? []).map { ($0.name, $0.value ?? "") })
        XCTAssertEqual(items["client_id"], "test-client")
        XCTAssertEqual(items["redirect_uri"], "headphonesconnect://signin")
        XCTAssertEqual(items["response_mode"], "query")
        XCTAssertEqual(items["response_type"], "code")
        XCTAssertEqual(items["scope"], "openid profile")
        XCTAssertEqual(items["country"], "cn")
        XCTAssertEqual(items["prompt"], "login")
        XCTAssertEqual(items["state"], "state-1")
        XCTAssertEqual(items["nonce"], "nonce-1")
        XCTAssertEqual(items["code_challenge_method"], "S256")
        XCTAssertEqual(items["code_challenge"], pkce.challenge)
        XCTAssertNotNil(items["claims"])
    }

    func testMissingClientIDThrows() {
        let client = SonyOAuthClient(config: .cn(clientID: ""))
        XCTAssertThrowsError(try client.makeAuthorizationURL(pkce: SonyPKCE())) { error in
            guard case SonyOAuthError.missingClientID = error else {
                return XCTFail("应抛出 missingClientID，实际：\(error)")
            }
        }
    }

    func testCallbackCodeExtraction() {
        let client = SonyOAuthClient(config: .cn(clientID: "test-client"))
        XCTAssertEqual(
            client.authorizationCode(from: URL(string: "headphonesconnect://signin?code=abc123&state=xyz")!),
            "abc123"
        )
        XCTAssertNil(client.authorizationCode(from: URL(string: "https://example.com/?code=abc123")!))
        XCTAssertNil(client.authorizationCode(from: URL(string: "headphonesconnect://signin?state=xyz")!))
    }

    func testTokenResponseDecoding() throws {
        let json = #"{"access_token":"at-1","refresh_token":"rt-1","id_token":"it-1","token_type":"Bearer","expires_in":3600}"#
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        let token = try decoder.decode(SonyTokenResponse.self, from: Data(json.utf8))
        XCTAssertEqual(token.accessToken, "at-1")
        XCTAssertEqual(token.refreshToken, "rt-1")
        XCTAssertEqual(token.idToken, "it-1")
        XCTAssertEqual(token.tokenType, "Bearer")
        XCTAssertEqual(token.expiresIn, 3600)
    }

    func testTokenErrorMessageExtraction() {
        let data = Data(#"{"error":"invalid_grant","error_description":"code expired"}"#.utf8)
        XCTAssertEqual(SonyOAuthClient.errorMessage(from: data), "code expired")
        XCTAssertEqual(SonyOAuthClient.errorMessage(from: Data(#"{"error":"invalid_request"}"#.utf8)), "invalid_request")
        XCTAssertEqual(SonyOAuthClient.errorMessage(from: Data("not json".utf8)), "")
    }
}
