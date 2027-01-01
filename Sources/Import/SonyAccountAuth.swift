import CryptoKit
import Foundation

/// Sound Connect 中国区 Sony 账号 OAuth2 配置。
///
/// 中国区授权服务器为 `https://v1.api-auth.seeds.sony.com.cn/`，
/// 授权页会跳转到 `login.sonystyle.com.cn` 完成手机号 + 验证码（或密码）登录，
/// 登录成功后以 `headphonesconnect://signin?code=…` 回调。
struct SonyAuthConfig: Sendable {
    let authBaseURL: URL
    let clientID: String
    let redirectURI: String
    let scope: String
    let country: String

    var redirectScheme: String {
        URLComponents(string: redirectURI)?.scheme ?? "headphonesconnect"
    }

    static func cn(clientID: String = SonyAuthConfig.configuredClientID) -> SonyAuthConfig {
        SonyAuthConfig(
            authBaseURL: URL(string: "https://v1.api-auth.seeds.sony.com.cn/")!,
            clientID: clientID,
            redirectURI: "headphonesconnect://signin",
            scope: "openid profile",
            country: "cn"
        )
    }

    /// 从 Info.plist（由 project.yml 的 info.properties.SonyAuthClientID 生成）读取授权客户端标识。
    /// 未配置或仍是占位符时返回空字符串，登录页会提示缺少配置。
    static var configuredClientID: String {
        if let value = ProcessInfo.processInfo.environment["SONY_AUTH_CLIENT_ID"], !value.isEmpty {
            return value
        }
        let raw = Bundle.main.object(forInfoDictionaryKey: "SonyAuthClientID") as? String ?? ""
        let value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if value.isEmpty || value.hasPrefix("REPLACE") { return "" }
        return value
    }
}

/// PKCE 参数集合（code_verifier / code_challenge / state / nonce）。
struct SonyPKCE: Sendable {
    let verifier: String
    let challenge: String
    let state: String
    let nonce: String

    init(
        verifier: String = SonyPKCE.randomURLSafeString(byteCount: 64),
        state: String = SonyPKCE.randomURLSafeString(byteCount: 32),
        nonce: String = SonyPKCE.randomURLSafeString(byteCount: 32)
    ) {
        self.verifier = verifier
        self.challenge = SonyPKCE.challenge(for: verifier)
        self.state = state
        self.nonce = nonce
    }

    static func challenge(for verifier: String) -> String {
        let digest = SHA256.hash(data: Data(verifier.utf8))
        return base64URL(Data(digest))
    }

    static func randomURLSafeString(byteCount: Int) -> String {
        var generator = SystemRandomNumberGenerator()
        let bytes = (0..<byteCount).map { _ in UInt8.random(in: 0...255, using: &generator) }
        return base64URL(Data(bytes))
    }

    static func base64URL(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
}

enum SonyOAuthError: LocalizedError {
    case missingClientID
    case invalidAuthorizationURL
    case invalidTokenResponse
    case httpStatus(Int, String)

    var errorDescription: String? {
        switch self {
        case .missingClientID:
            return "未配置 SonyAuthClientID，无法发起 Sony 账号登录。"
        case .invalidAuthorizationURL:
            return "无法生成 Sony 授权地址。"
        case .invalidTokenResponse:
            return "Token 响应格式无法识别。"
        case .httpStatus(let code, let message):
            return message.isEmpty ? "Token 接口返回 HTTP \(code)。" : "Token 接口返回 HTTP \(code)：\(message)"
        }
    }
}

struct SonyTokenResponse: Codable, Sendable {
    let accessToken: String
    let refreshToken: String?
    let idToken: String?
    let tokenType: String?
    let expiresIn: Int?
}

/// Sony Seeds 授权服务器的 OAuth2 授权码 + PKCE 客户端。
struct SonyOAuthClient: Sendable {
    let config: SonyAuthConfig
    private let session: URLSession

    init(config: SonyAuthConfig, session: URLSession = .shared) {
        self.config = config
        self.session = session
    }

    /// 续期使用登录时的客户端标识。沿用会话及其他配置，包括测试的本机网络桩。
    func withClientID(_ value: String?) -> SonyOAuthClient {
        guard let value, !value.isEmpty, value != config.clientID else { return self }
        let local = SonyAuthConfig(authBaseURL: config.authBaseURL, clientID: value,
                                   redirectURI: config.redirectURI, scope: config.scope, country: config.country)
        return SonyOAuthClient(config: local, session: session)
    }

    func makeAuthorizationURL(pkce: SonyPKCE) throws -> URL {
        guard !config.clientID.isEmpty else { throw SonyOAuthError.missingClientID }
        let claims = #"{"id_token":{"idp_identifier":null},"userinfo":{"idp_identifier":null}}"#
        var components = URLComponents(
            url: config.authBaseURL.appendingPathComponent("user/authorize"),
            resolvingAgainstBaseURL: false
        )
        components?.queryItems = [
            URLQueryItem(name: "client_id", value: config.clientID),
            URLQueryItem(name: "redirect_uri", value: config.redirectURI),
            URLQueryItem(name: "response_mode", value: "query"),
            URLQueryItem(name: "response_type", value: "code"),
            URLQueryItem(name: "scope", value: config.scope),
            URLQueryItem(name: "claims", value: claims),
            URLQueryItem(name: "country", value: config.country),
            URLQueryItem(name: "prompt", value: "login"),
            URLQueryItem(name: "state", value: pkce.state),
            URLQueryItem(name: "nonce", value: pkce.nonce),
            URLQueryItem(name: "code_challenge", value: pkce.challenge),
            URLQueryItem(name: "code_challenge_method", value: "S256")
        ]
        guard let url = components?.url else { throw SonyOAuthError.invalidAuthorizationURL }
        return url
    }

    /// 若回调地址属于本配置的 redirect scheme，则取回其中的授权 code。
    func authorizationCode(from callbackURL: URL) -> String? {
        guard callbackURL.scheme?.lowercased() == config.redirectScheme.lowercased() else { return nil }
        let items = URLComponents(url: callbackURL, resolvingAgainstBaseURL: false)?.queryItems ?? []
        return items.first(where: { $0.name == "code" })?.value
    }

    /// 用授权码 + code_verifier 换取 access_token。不持久化、不打印任何令牌。
    func exchange(code: String, verifier: String) async throws -> SonyTokenResponse {
        guard !config.clientID.isEmpty else { throw SonyOAuthError.missingClientID }
        var body = URLComponents()
        body.queryItems = [
            URLQueryItem(name: "grant_type", value: "authorization_code"),
            URLQueryItem(name: "code", value: code),
            URLQueryItem(name: "redirect_uri", value: config.redirectURI),
            URLQueryItem(name: "client_id", value: config.clientID),
            URLQueryItem(name: "code_verifier", value: verifier)
        ]
        return try await sendTokenRequest(body: body)
    }

    /// 用 refresh_token 续期。Sony 的刷新响应不返回新的 refresh_token，此时继续沿用旧值。
    func refresh(refreshToken: String) async throws -> SonyTokenResponse {
        guard !config.clientID.isEmpty else { throw SonyOAuthError.missingClientID }
        var body = URLComponents()
        body.queryItems = [
            URLQueryItem(name: "grant_type", value: "refresh_token"),
            URLQueryItem(name: "refresh_token", value: refreshToken),
            URLQueryItem(name: "client_id", value: config.clientID)
        ]
        return try await sendTokenRequest(body: body)
    }

    private func sendTokenRequest(body: URLComponents) async throws -> SonyTokenResponse {
        var request = URLRequest(url: config.authBaseURL.appendingPathComponent("token"))
        request.httpMethod = "POST"
        request.timeoutInterval = 30
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.httpBody = body.percentEncodedQuery?.data(using: .utf8)

        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw SonyOAuthError.invalidTokenResponse }
        guard (200..<300).contains(http.statusCode) else {
            throw SonyOAuthError.httpStatus(http.statusCode, Self.errorMessage(from: data))
        }
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        guard let token = try? decoder.decode(SonyTokenResponse.self, from: data),
              !token.accessToken.isEmpty else {
            throw SonyOAuthError.invalidTokenResponse
        }
        return token
    }

    static func errorMessage(from data: Data) -> String {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return "" }
        if let description = object["error_description"] as? String, !description.isEmpty { return description }
        if let error = object["error"] as? String { return error }
        return ""
    }
}
