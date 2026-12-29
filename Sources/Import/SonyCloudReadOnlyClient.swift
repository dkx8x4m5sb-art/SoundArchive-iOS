import Foundation

struct SonyCloudProbeResult: Identifiable, Sendable {
    let id = UUID()
    let title: String
    let endpoint: String
    let statusCode: Int?
    let success: Bool
    let summary: String
}

struct SonyCloudProbeReport: Sendable {
    let results: [SonyCloudProbeResult]
    let propertyIDs: [String]
}

enum SonyCloudAPIError: LocalizedError {
    case invalidURL
    case missingCredentials(String)
    case httpStatus(Int, String)
    case invalidResponse(String)

    var errorDescription: String? {
        switch self {
        case .invalidURL: return "接口地址无效。"
        case .missingCredentials(let field): return "缺少只读请求凭据：\(field)"
        case .httpStatus(let code, let endpoint): return "\(endpoint) 返回 HTTP \(code)。"
        case .invalidResponse(let message): return "响应格式无法识别：\(message)"
        }
    }
}

/// Sony Sound Connect 中国区接口的只读探测器。
/// 不包含上传、恢复、覆盖或删除方法；不持久化任何令牌。
struct SonyCloudReadOnlyClient {
    private let session: URLSession
    private let host = "https://hc.sens.bda.ndmdhs.com"

    init(session: URLSession = .shared) {
        self.session = session
    }

    func probe(accessToken: String, anonymousShare: String) async throws -> SonyCloudProbeReport {
        let token = accessToken.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !token.isEmpty else { throw SonyCloudAPIError.missingCredentials("Access Token") }
        let share = anonymousShare.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !share.isEmpty else { throw SonyCloudAPIError.missingCredentials("x-anon-share") }

        var results: [SonyCloudProbeResult] = []
        var anonID = ""
        var anonToken = ""
        do {
            let path = "/anoid?usage=HPC_Backup"
            let (data, response) = try await requestAnonymousIdentity(path: path, bearer: token, anonymousShare: share)
            let object = try jsonObject(data, endpoint: path)
            anonID = object["anoid"] as? String ?? ""
            anonToken = object["anoid_token"] as? String ?? ""
            guard !anonID.isEmpty, !anonToken.isEmpty else {
                throw SonyCloudAPIError.invalidResponse("匿名身份响应缺少必要字段")
            }
            results.append(.init(title: "匿名备份身份", endpoint: path, statusCode: response.statusCode,
                                 success: true, summary: "获取匿名身份成功；具体凭据已隐藏。"))
        } catch {
            results.append(.init(title: "匿名备份身份", endpoint: "/anoid?usage=HPC_Backup", statusCode: statusCode(from: error),
                                 success: false, summary: safeMessage(error)))
            return SonyCloudProbeReport(results: results, propertyIDs: [])
        }
        for (title, path) in [
            ("主数据 Realm 备份元数据", "/media_data/sl_realm_backup_file/meta_data"),
            ("耳机使用数据备份元数据", "/media_data/yh_backup_file/meta_data")
        ] {
            do {
                let (data, response) = try await request(path: path, bearer: token)
                let object = try jsonObject(data, endpoint: path)
                let keys = object.keys.sorted().joined(separator: "、")
                results.append(.init(title: title, endpoint: path, statusCode: response.statusCode,
                                     success: true, summary: "读取成功；顶层字段：\(keys.isEmpty ? "无" : keys)"))
            } catch {
                results.append(.init(title: title, endpoint: path, statusCode: statusCode(from: error),
                                     success: false, summary: safeMessage(error)))
            }
        }

        let propertyPath = "/data/property?data_usage=Backup_Sensitive"
        var propertyIDs: [String] = []
        do {
            let (data, response) = try await request(path: propertyPath, anonymousID: anonID, anonymousToken: anonToken)
            let object = try jsonObject(data, endpoint: propertyPath)
            propertyIDs = object["data_ids"] as? [String] ?? []
            results.append(.init(title: "设置备份属性索引", endpoint: propertyPath, statusCode: response.statusCode,
                                 success: true, summary: "读取成功；发现 \(propertyIDs.count) 个属性 ID。"))
        } catch {
            results.append(.init(title: "设置备份属性索引", endpoint: propertyPath, statusCode: statusCode(from: error),
                                 success: false, summary: safeMessage(error)))
        }

        // 仅对服务端返回的 ID 发起 GET，不写入或修改任何数据。
        for id in propertyIDs.prefix(20) {
            guard UUID(uuidString: id) != nil else { continue }
            let path = "/data/property/\(id)"
            do {
                let (data, response) = try await request(path: path, anonymousID: anonID, anonymousToken: anonToken)
                let object = try jsonObject(data, endpoint: path)
                let propertyData = object["property_data"] as? [String: Any] ?? [:]
                let names = propertyData.keys.sorted().joined(separator: "、")
                results.append(.init(title: "设置备份属性详情", endpoint: path, statusCode: response.statusCode,
                                     success: true, summary: "读取成功；属性字段：\(names.isEmpty ? "无" : names)。未在日志中记录具体设置值。"))
            } catch {
                results.append(.init(title: "设置备份属性详情", endpoint: path, statusCode: statusCode(from: error),
                                     success: false, summary: safeMessage(error)))
            }
        }

        return SonyCloudProbeReport(results: results, propertyIDs: propertyIDs)
    }

    private func request(path: String, bearer: String) async throws -> (Data, HTTPURLResponse) {
        var request = URLRequest(url: try makeURL(path: path))
        request.httpMethod = "GET"
        request.timeoutInterval = 20
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("v1", forHTTPHeaderField: "x-api-version")
        request.setValue("Bearer \(bearer)", forHTTPHeaderField: "Authorization")
        return try await perform(request, endpoint: path)
    }

    private func requestAnonymousIdentity(path: String, bearer: String, anonymousShare: String) async throws -> (Data, HTTPURLResponse) {
        var request = URLRequest(url: try makeURL(path: path))
        request.httpMethod = "GET"
        request.timeoutInterval = 20
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("v1", forHTTPHeaderField: "x-api-version")
        request.setValue("Bearer \(bearer)", forHTTPHeaderField: "Authorization")
        request.setValue(anonymousShare, forHTTPHeaderField: "x-anon-share")
        return try await perform(request, endpoint: path)
    }

    private func request(path: String, anonymousID: String, anonymousToken: String) async throws -> (Data, HTTPURLResponse) {
        var request = URLRequest(url: try makeURL(path: path))
        request.httpMethod = "GET"
        request.timeoutInterval = 20
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("v1", forHTTPHeaderField: "x-api-version")
        request.setValue(anonymousID, forHTTPHeaderField: "x-anon-anoid")
        request.setValue(anonymousToken, forHTTPHeaderField: "x-anon-anoid_token")
        return try await perform(request, endpoint: path)
    }

    private func makeURL(path: String) throws -> URL {
        guard let url = URL(string: host + path) else { throw SonyCloudAPIError.invalidURL }
        return url
    }

    private func perform(_ request: URLRequest, endpoint: String) async throws -> (Data, HTTPURLResponse) {
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw SonyCloudAPIError.invalidResponse("非 HTTP 响应")
        }
        guard (200...299).contains(http.statusCode) else {
            throw SonyCloudAPIError.httpStatus(http.statusCode, endpoint)
        }
        return (data, http)
    }

    private func jsonObject(_ data: Data, endpoint: String) throws -> [String: Any] {
        guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw SonyCloudAPIError.invalidResponse(endpoint)
        }
        return object
    }

    private func statusCode(from error: Error) -> Int? {
        if let apiError = error as? SonyCloudAPIError,
           case .httpStatus(let code, _) = apiError { return code }
        return nil
    }

    private func safeMessage(_ error: Error) -> String {
        // URLSession errors and HTTP status only; never print headers, tokens or response bodies.
        if let value = error as? SonyCloudAPIError { return value.localizedDescription }
        return "网络请求失败：\((error as NSError).localizedDescription)"
    }
}
