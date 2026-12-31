import Foundation
import Observation
import Security

/// 会话存储后端（默认使用钥匙串；单元测试可注入内存实现）。
protocol SonySessionStorage {
    func load() -> Data?
    func save(_ data: Data)
    func delete()
}

/// 钥匙串存储：只保存一份 JSON 会话记录，设备解锁后可读，不随备份迁移到其他设备。
struct SonyKeychain: SonySessionStorage {
    let service: String
    private let account = "session"

    private var baseQuery: [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
    }

    func load() -> Data? {
        var query = baseQuery
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        guard status == errSecSuccess else { return nil }
        return item as? Data
    }

    func save(_ data: Data) {
        delete()
        var query = baseQuery
        query[kSecValueData as String] = data
        query[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        SecItemAdd(query as CFDictionary, nil)
    }

    func delete() {
        SecItemDelete(baseQuery as CFDictionary)
    }
}

/// 账号脱敏：保留前 3 位与后 4 位，中间用星号代替（例如 138****1234）。
enum SonyAccountMask {
    static func mask(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        let characters = Array(trimmed)
        if characters.count <= 2 {
            return String(repeating: "*", count: characters.count)
        }
        if characters.count < 7 {
            return String(characters.first!)
                + String(repeating: "*", count: characters.count - 2)
                + String(characters.last!)
        }
        let head = String(characters.prefix(3))
        let tail = String(characters.suffix(4))
        let stars = max(4, characters.count - 7)
        return head + String(repeating: "*", count: stars) + tail
    }
}

/// 从 Access Token（JWT）载荷中提取可用于展示的账号标识。
enum SonyTokenClaims {
    static func accountIdentifier(fromJWT token: String) -> String? {
        let parts = token.split(separator: ".")
        guard parts.count >= 2 else { return nil }
        var payload = String(parts[1])
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        while payload.count % 4 != 0 { payload += "=" }
        guard let data = Data(base64Encoded: payload),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        for key in ["phone_number", "preferred_username", "email", "idp_identifier_id", "sub"] {
            if let value = object[key] as? String, !value.isEmpty { return value }
        }
        return nil
    }
}

enum SonySessionError: LocalizedError {
    case notSignedIn
    case expired

    var errorDescription: String? {
        switch self {
        case .notSignedIn:
            return "尚未登录 Sony 账号。"
        case .expired:
            return "登录已过期，请重新登录 Sony 账号。"
        }
    }
}

/// Sony 账号会话：在 App 内各页面共享，并保存在本机钥匙串中。
/// Access Token 过期前会用 Refresh Token 自动续期，避免同步到一半提示未登录。
@MainActor
@Observable
final class SonySessionStore {
    static let shared = SonySessionStore()

    private(set) var accessToken: String = ""
    private(set) var refreshToken: String = ""
    private(set) var expiresAt: Date = .distantPast
    /// 已脱敏的账号名（例如 138****1234），只保存脱敏结果。
    private(set) var accountLabel: String = ""

    var isSignedIn: Bool { !accessToken.isEmpty }

    private struct Record: Codable {
        var accessToken: String
        var refreshToken: String
        var expiresAt: TimeInterval
        var accountLabel: String
    }

    private let storage: any SonySessionStorage
    private let client: SonyOAuthClient

    init(storage: any SonySessionStorage = SonyKeychain(service: "com.dkx8x4m5sb.soundarchive.sony-session"),
         config: SonyAuthConfig = .cn(),
         client: SonyOAuthClient? = nil) {
        self.storage = storage
        self.client = client ?? SonyOAuthClient(config: config)
        load()
    }

    /// 登录成功后保存会话。`account` 可来自登录页输入框，缺失时回退到 Token 内的账号标识。
    func signIn(response: SonyTokenResponse, account: String?) {
        accessToken = response.accessToken
        if let refresh = response.refreshToken, !refresh.isEmpty {
            refreshToken = refresh
        }
        expiresAt = Date().addingTimeInterval(TimeInterval(response.expiresIn ?? 1800))
        let raw = (account ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let identifier = raw.isEmpty ? (SonyTokenClaims.accountIdentifier(fromJWT: response.accessToken) ?? "") : raw
        accountLabel = SonyAccountMask.mask(identifier)
        persist()
    }

    /// 返回可用的 Access Token；接近过期时先用 Refresh Token 续期。
    func validAccessToken() async throws -> String {
        guard !accessToken.isEmpty else { throw SonySessionError.notSignedIn }
        if expiresAt.timeIntervalSinceNow > 60 { return accessToken }
        guard !refreshToken.isEmpty else {
            signOut()
            throw SonySessionError.expired
        }
        do {
            let response = try await client.refresh(refreshToken: refreshToken)
            accessToken = response.accessToken
            if let refresh = response.refreshToken, !refresh.isEmpty {
                refreshToken = refresh
            }
            expiresAt = Date().addingTimeInterval(TimeInterval(response.expiresIn ?? 1800))
            persist()
            return accessToken
        } catch let error as SonyOAuthError {
            if case .httpStatus(let code, _) = error, code == 400 || code == 401 {
                signOut()
                throw SonySessionError.expired
            }
            throw error
        }
    }

    func signOut() {
        accessToken = ""
        refreshToken = ""
        expiresAt = .distantPast
        accountLabel = ""
        storage.delete()
    }

    private func load() {
        guard let data = storage.load(),
              let record = try? JSONDecoder().decode(Record.self, from: data),
              !record.accessToken.isEmpty else { return }
        accessToken = record.accessToken
        refreshToken = record.refreshToken
        expiresAt = Date(timeIntervalSince1970: record.expiresAt)
        accountLabel = record.accountLabel
    }

    private func persist() {
        let record = Record(accessToken: accessToken,
                            refreshToken: refreshToken,
                            expiresAt: expiresAt.timeIntervalSince1970,
                            accountLabel: accountLabel)
        guard let data = try? JSONEncoder().encode(record) else { return }
        storage.save(data)
    }
}
