import CryptoKit
import Foundation
import Observation
import Security

/// 会话存储后端（默认使用钥匙串；单元测试可注入内存实现）。
protocol SonySessionStorage {
    func load() -> Data?
    func save(_ data: Data)
    func delete()
}

/// 钥匙串存储：保存一份 JSON 会话记录，设备解锁后可读，不随备份迁移到其他设备。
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

/// 一个 Sony 账号的登录会话。`id` 是原始账号标识的哈希，不保存明文手机号。
struct SonyAccount: Codable, Identifiable, Equatable {
    let id: String
    /// 已脱敏的账号名（例如 138****1234），只保存脱敏结果。
    var label: String
    var accessToken: String
    var refreshToken: String
    var expiresAt: TimeInterval
    var clientID: String? = nil
}

/// 多账号会话存储：在 App 内各页面共享，并保存在本机钥匙串中。
/// 支持多个 Sony 账号共存与切换；Access Token 过期前会用 Refresh Token 自动续期。
@MainActor
@Observable
final class SonySessionStore {
    static let shared = SonySessionStore()

    /// 所有已登录账号（按登录顺序）。
    private(set) var accounts: [SonyAccount] = []
    private(set) var activeAccountID: String?

    var currentAccount: SonyAccount? {
        if let activeAccountID, let account = accounts.first(where: { $0.id == activeAccountID }) {
            return account
        }
        return accounts.first
    }

    var isSignedIn: Bool { currentAccount != nil }
    var accessToken: String { currentAccount?.accessToken ?? "" }
    var refreshToken: String { currentAccount?.refreshToken ?? "" }
    var expiresAt: Date {
        currentAccount.map { Date(timeIntervalSince1970: $0.expiresAt) } ?? .distantPast
    }
    /// 当前账号的脱敏名（例如 138****1234）。
    var accountLabel: String { currentAccount?.label ?? "" }

    private struct StorePayload: Codable {
        var accounts: [SonyAccount]
        var activeID: String?
    }

    /// 旧版单会话格式，用于读取并迁移。
    private struct LegacyRecord: Codable {
        var accessToken: String
        var refreshToken: String
        var expiresAt: TimeInterval
        var accountLabel: String
    }

    private let storage: any SonySessionStorage
    private let client: SonyOAuthClient
    @ObservationIgnored private var refreshTasks = [String: Task<String, Error>]()

    init(storage: any SonySessionStorage = SonyKeychain(service: "com.dkx8x4m5sb.soundarchive.sony-session"),
         config: SonyAuthConfig = .cn(),
         client: SonyOAuthClient? = nil) {
        self.storage = storage
        self.client = client ?? SonyOAuthClient(config: config)
        load()
    }

    // MARK: - 登录 / 切换

    /// 登录成功后保存会话。相同账号再次登录会更新令牌并切换到该账号；
    /// 不同账号则新增并共存。`account` 可来自登录页输入框，缺失时回退到 Token 内的账号标识。
    func signIn(response: SonyTokenResponse, account: String?, clientID: String? = nil) {
        let raw = (account ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let identifier = raw.isEmpty
            ? (SonyTokenClaims.accountIdentifier(fromJWT: response.accessToken) ?? "")
            : raw
        // 显示名可由用户输入，归属优先取 Sony 登录凭据中的账号标识。
        let claim = SonyTokenClaims.accountIdentifier(fromJWT: response.accessToken)
        let canonical = Self.accountID(for: claim ?? identifier, fallbackToken: response.accessToken)
        // 旧版会话可能用登录页填写的手机号计算 id。只有登录凭据确认同一账号时才沿用原归属。
        let previous = accounts.first { old in
            old.id == canonical || (claim != nil && SonyTokenClaims.accountIdentifier(fromJWT: old.accessToken) == claim)
        }
        let id = previous?.id ?? canonical
        refreshTasks.removeValue(forKey: id)?.cancel()
        let label = SonyAccountMask.mask(identifier)
        let expires = Date().addingTimeInterval(TimeInterval(response.expiresIn ?? 1800)).timeIntervalSince1970

        if let index = accounts.firstIndex(where: { $0.id == id }) {
            var updated = accounts[index]
            updated.accessToken = response.accessToken
            if let refresh = response.refreshToken, !refresh.isEmpty {
                updated.refreshToken = refresh
            }
            if !label.isEmpty { updated.label = label }
            if let clientID, !clientID.isEmpty { updated.clientID = clientID }
            updated.expiresAt = expires
            accounts[index] = updated
        } else {
            accounts.append(SonyAccount(id: id,
                                        label: label,
                                        accessToken: response.accessToken,
                                        refreshToken: response.refreshToken ?? "",
                                        expiresAt: expires, clientID: clientID))
        }
        activeAccountID = id
        persist()
    }

    /// 切换到已保存的另一个账号。
    func switchTo(_ accountID: String) {
        guard accounts.contains(where: { $0.id == accountID }) else { return }
        activeAccountID = accountID
        persist()
    }

    /// 退出指定账号（只删除该账号，其他账号保留）；若删除的是当前账号，自动切到剩余账号。
    func removeAccount(_ accountID: String) {
        refreshTasks.removeValue(forKey: accountID)?.cancel()
        accounts.removeAll { $0.id == accountID }
        if activeAccountID == accountID {
            activeAccountID = accounts.first?.id
        }
        if accounts.isEmpty {
            activeAccountID = nil
            storage.delete()
        } else {
            persist()
        }
    }

    /// 退出当前账号。
    func signOut() {
        if let id = currentAccount?.id {
            removeAccount(id)
        } else {
            accounts = []
            activeAccountID = nil
            storage.delete()
        }
    }

    /// 退出全部账号。
    func signOutAll() {
        for task in refreshTasks.values { task.cancel() }
        refreshTasks.removeAll()
        accounts = []
        activeAccountID = nil
        storage.delete()
    }

    // MARK: - 令牌续期

    /// 返回当前账号可用的 Access Token；接近过期时先用 Refresh Token 续期。
    func validAccessToken() async throws -> String {
        guard let current = currentAccount else { throw SonySessionError.notSignedIn }
        if current.expiresAt > Date().timeIntervalSince1970 + 60 { return current.accessToken }
        guard !current.refreshToken.isEmpty else {
            removeAccount(current.id)
            throw SonySessionError.expired
        }
        // 启动同步和恢复页面可能同时触发续期。每个账号只提交一次刷新请求。
        if let running = refreshTasks[current.id] { return try await running.value }
        let task = Task { try await self.refreshAccount(current) }
        refreshTasks[current.id] = task
        return try await task.value
    }

    private func refreshAccount(_ current: SonyAccount) async throws -> String {
        defer { if !Task.isCancelled { refreshTasks[current.id] = nil } }
        do {
            try Task.checkCancellation()
            let response = try await client.withClientID(current.clientID).refresh(refreshToken: current.refreshToken)
            try Task.checkCancellation()
            guard let index = accounts.firstIndex(where: { $0.id == current.id }),
                  accounts[index].accessToken == current.accessToken else {
                throw SonySessionError.notSignedIn
            }
            accounts[index].accessToken = response.accessToken
            if let refresh = response.refreshToken, !refresh.isEmpty {
                accounts[index].refreshToken = refresh
            }
            accounts[index].expiresAt = Date()
                .addingTimeInterval(TimeInterval(response.expiresIn ?? 1800))
                .timeIntervalSince1970
            persist()
            return accounts[index].accessToken
        } catch let error as SonyOAuthError {
            try Task.checkCancellation()
            if case .httpStatus(let code, _) = error, code == 400 || code == 401 {
                removeAccount(current.id)
                throw SonySessionError.expired
            }
            throw error
        }
    }

    // MARK: - 持久化

    private static func accountID(for identifier: String, fallbackToken: String) -> String {
        let seed = identifier.isEmpty ? "token:\(fallbackToken)" : identifier
        let digest = SHA256.hash(data: Data(seed.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    private func load() {
        guard let data = storage.load() else { return }
        let decoder = JSONDecoder()
        if let payload = try? decoder.decode(StorePayload.self, from: data) {
            accounts = payload.accounts.filter { !$0.accessToken.isEmpty }
            if let activeID = payload.activeID, accounts.contains(where: { $0.id == activeID }) {
                activeAccountID = activeID
            } else {
                activeAccountID = accounts.first?.id
            }
            return
        }
        // 兼容旧版单会话记录，迁移为一个账号。
        guard let legacy = try? decoder.decode(LegacyRecord.self, from: data),
              !legacy.accessToken.isEmpty else { return }
        let identifier = SonyTokenClaims.accountIdentifier(fromJWT: legacy.accessToken) ?? ""
        let id = Self.accountID(for: identifier, fallbackToken: legacy.accessToken)
        accounts = [SonyAccount(id: id,
                                label: legacy.accountLabel,
                                accessToken: legacy.accessToken,
                                refreshToken: legacy.refreshToken,
                                expiresAt: legacy.expiresAt)]
        activeAccountID = id
        persist()
    }

    private func persist() {
        if accounts.isEmpty {
            storage.delete()
            return
        }
        let payload = StorePayload(accounts: accounts, activeID: activeAccountID ?? accounts.first?.id)
        guard let data = try? JSONEncoder().encode(payload) else { return }
        storage.save(data)
    }
}
