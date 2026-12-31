import Foundation

/// 云端备份上传客户端。
///
/// 实测的上传流程（三个请求都只需要登录得到的 Bearer Access Token，不需要 `x-anon-share`）：
/// 1. `GET /media_data/{key}/upload_url` 取得 S3 预签名 PUT 地址；确认备份不存在时
///    改用 `POST /media_data`（body：`{"media_data_key": key}`），响应同样带上传地址；
/// 2. `PUT <S3 地址>`，`Content-Type: binary/octet-stream`，请求体为备份文件二进制；
/// 3. `PUT /media_data/{key}/meta_data`，提交 `internal_key`（JSON 字符串，含 `format_version`
///    与毫秒级 `last_modified_time`），返回 204。
///
/// 该客户端只负责上传，不负责合并数据；调用方必须先保存原始云端备份，并核对当前账号。
struct SonyCloudBackupUploader: Sendable {
    static let maxUploadBytes = 40 * 1024 * 1024

    private let session: URLSession
    private let host = "https://hc.sens.bda.ndmdhs.com"

    init(session: URLSession = .shared) {
        self.session = session
    }

    func upload(data: Data, key: String, accessToken: String, creating: Bool = false,
                validate: @Sendable () async throws -> Void) async throws {
        guard !data.isEmpty else { throw SonyCloudBackupError.emptyUpload }
        guard data.count <= Self.maxUploadBytes else { throw SonyCloudBackupError.tooLarge(data.count) }
        guard SonyBackupDomain(rawValue: key) != nil else { throw ArchiveSyncError.unavailable }
        let metadata = try await preparedMetadata(key: key, accessToken: accessToken, creating: creating)
        if creating { try await validate() }
        let url = try await requestUploadURL(key: key, accessToken: accessToken, creating: creating)
        try await validate()
        try Task.checkCancellation()
        var put = URLRequest(url: url)
        put.httpMethod = "PUT"
        put.timeoutInterval = 180
        put.setValue("binary/octet-stream", forHTTPHeaderField: "Content-Type")
        put.setValue("*/*", forHTTPHeaderField: "Accept")
        put.httpBody = data
        let (_, putResponse) = try await session.data(for: put)
        guard let putHTTP = putResponse as? HTTPURLResponse else {
            throw SonyCloudBackupError.invalidResponse("/media_data/\(key)/upload")
        }
        guard (200..<300).contains(putHTTP.statusCode) else {
            throw SonyCloudBackupError.httpStatus(putHTTP.statusCode, "上传备份文件")
        }

        // 文件已送出，使用发起写入的同一账号完成元数据提交。
        try await commitMetadata(metadata, key: key, accessToken: accessToken)
    }

    private func requestUploadURL(key: String, accessToken: String, creating: Bool) async throws -> URL {
        let encoded = key.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? key
        let path = "/media_data/\(encoded)/upload_url"
        if !creating {
            let (status, data) = try await request(method: "GET", path: path, accessToken: accessToken, body: nil)
            guard (200..<300).contains(status) else {
                throw SonyCloudBackupError.httpStatus(status, "获取备份上传地址")
            }
            return try Self.parseUploadURL(data)
        }
        // key 不存在时先创建 media_data 记录，响应中直接带回上传地址。
        let body = try JSONSerialization.data(withJSONObject: ["media_data_key": key])
        let (createStatus, createData) = try await request(method: "POST", path: "/media_data",
                                                           accessToken: accessToken, body: body)
        guard (200..<300).contains(createStatus) else {
            throw SonyCloudBackupError.httpStatus(createStatus, Self.errorDetail(endpoint: "/media_data", data: createData))
        }
        return try Self.parseUploadURL(createData)
    }

    private func preparedMetadata(key: String, accessToken: String, creating: Bool) async throws -> Data {
        let encoded = key.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? key
        let path = "/media_data/\(encoded)/meta_data"

        // 先读取云端已有 meta_data，保留其中 format_version、total_usage_time 等字段。
        var object: [String: Any] = [:]
        if !creating {
            let (status, data) = try await request(method: "GET", path: path, accessToken: accessToken, body: nil)
            guard (200..<300).contains(status),
                  let parsed = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let entries = parsed["meta_data"] as? [[String: Any]],
                  let raw = entries.first?["internal_key"] as? String,
                  !Self.parseInternalKey(raw).isEmpty else { throw ArchiveSyncError.invalidMetadata }
            object = parsed
        }
        let metaKey = (object["meta_data_key"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? "meta_data_key_value"
        var existingEntries = object["meta_data"] as? [[String: Any]] ?? []
        var internalObject = Self.parseInternalKey(existingEntries.first?["internal_key"] as? String)
        let nowMillis = Int64(Date().timeIntervalSince1970 * 1000)
        let defaultFormat: Int = key == "yh_backup_file" ? 5 : 4
        let format = (internalObject["format_version"] as? NSNumber)?.intValue ?? defaultFormat
        internalObject["format_version"] = format
        internalObject["last_modified_time"] = nowMillis
        let internalData = try JSONSerialization.data(withJSONObject: internalObject, options: [.sortedKeys])
        let internalString = String(data: internalData, encoding: .utf8) ?? "{}"

        if existingEntries.isEmpty { existingEntries = [[:]] }
        existingEntries[0]["internal_key"] = internalString
        return try JSONSerialization.data(withJSONObject: ["meta_data_key": metaKey, "meta_data": existingEntries])
    }

    private func commitMetadata(_ bodyData: Data, key: String, accessToken: String) async throws {
        let encoded = key.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? key
        let path = "/media_data/\(encoded)/meta_data"
        let (putStatus, putData) = try await request(method: "PUT", path: path, accessToken: accessToken, body: bodyData)
        guard (200..<300).contains(putStatus) else {
            throw SonyCloudBackupError.httpStatus(putStatus, Self.errorDetail(endpoint: path, data: putData))
        }
    }

    // MARK: - 解析（静态方法便于单元测试）

    static func parseUploadURL(_ data: Data) throws -> URL {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw SonyCloudBackupError.invalidUploadURL
        }
        let candidates = ["upload_url", "uploadUrl", "presigned_url", "url"]
        for name in candidates {
            if let string = object[name] as? String,
               let url = URL(string: string),
               url.scheme?.lowercased() == "https",
               url.host != nil {
                return url
            }
        }
        if let nested = object["data"] as? [String: Any] {
            for name in candidates {
                if let string = nested[name] as? String,
                   let url = URL(string: string),
                   url.scheme?.lowercased() == "https",
                   url.host != nil {
                    return url
                }
            }
        }
        throw SonyCloudBackupError.invalidUploadURL
    }

    static func parseInternalKey(_ raw: String?) -> [String: Any] {
        guard let raw, let data = raw.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return [:]
        }
        return object
    }

    static func errorDetail(endpoint: String, data: Data) -> String {
        SonyCloudBackupClient.errorDetail(endpoint: endpoint, data: data)
    }

    // MARK: - 请求

    private func request(method: String, path: String, accessToken: String, body: Data?) async throws -> (Int, Data) {
        let token = accessToken.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !token.isEmpty else { throw SonyCloudBackupError.httpStatus(401, path) }
        guard let url = URL(string: host + path) else {
            throw SonyCloudBackupError.invalidResponse(path)
        }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData)
        request.httpMethod = method
        request.timeoutInterval = 60
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("v1", forHTTPHeaderField: "x-api-version")
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        if let body {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = body
        }
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw SonyCloudBackupError.invalidResponse(path)
        }
        return (http.statusCode, data)
    }
}
