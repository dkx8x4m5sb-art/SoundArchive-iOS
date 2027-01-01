import Foundation

/// 云端备份条目（来自 `GET /media_data`）。
struct SonyCloudBackupMedia: Identifiable, Hashable, Sendable {
    let key: String
    let modifiedAt: Date?

    var id: String { key }

    var displayName: String {
        switch key {
        case "sl_realm_backup_file": return "Safe Listening 备份"
        case "yh_backup_file": return "Your Headphones 备份（使用记录）"
        case "backupfile_brir_atms": return "空间音频 BRIR 备份（ATMS）"
        case "backupfile_brir_gamighp": return "空间音频 BRIR 备份（GAMIGHP）"
        case "backupfile_brir_h13": return "空间音频 BRIR 备份（H13）"
        default: return key
        }
    }

    /// 目前可解析并导入本地档案的备份。其余 BRIR 参数备份只列出，不解析。
    var isImportable: Bool {
        key == "sl_realm_backup_file" || key == "yh_backup_file"
    }

    var detail: String {
        var parts = [key]
        if let modifiedAt {
            parts.append("修改于 \(ArchiveFormat.dayTime(modifiedAt))")
        }
        return parts.joined(separator: " · ")
    }
}

enum SonyCloudBackupError: LocalizedError {
    case invalidResponse(String)
    case httpStatus(Int, String)
    case invalidDownloadURL
    case invalidUploadURL
    case emptyDownload
    case emptyUpload
    case tooLarge(Int)

    var errorDescription: String? {
        switch self {
        case .invalidResponse(let endpoint):
            return "\(endpoint) 响应格式无法识别。"
        case .httpStatus(let code, let endpoint):
            return "\(endpoint) 返回 HTTP \(code)。"
        case .invalidDownloadURL:
            return "云端没有返回有效的 HTTPS 下载地址。"
        case .invalidUploadURL:
            return "云端没有返回有效的 HTTPS 上传地址。"
        case .emptyDownload:
            return "云端返回的备份内容为空。"
        case .emptyUpload:
            return "拒绝上传空的备份内容。"
        case .tooLarge(let bytes):
            return "备份文件超过安全上限（\(bytes) 字节），已停止下载。"
        }
    }
}

/// 云端备份只读客户端。
///
/// 已验证的中国区接口（均只需登录得到的 Access Token，不需要 `x-anon-share`）：
/// - `GET /media_data`：列出备份（media_data_key + modified_time）
/// - `GET /media_data/{key}/meta_data`：读取备份内部元数据
/// - `GET /media_data/{key}/download_url`：取得限时 HTTPS 下载地址
///
/// 该客户端只发起 GET 请求，不包含上传、修改或删除云端备份的方法。
struct SonyCloudBackupClient: Sendable {
    static let maxDownloadBytes = 40 * 1024 * 1024

    private let session: URLSession
    private let host = "https://hc.sens.bda.ndmdhs.com"

    init(session: URLSession = .shared) {
        self.session = session
    }

    func fetchMedias(accessToken: String) async throws -> [SonyCloudBackupMedia] {
        let data = try await getJSON(path: "/media_data", accessToken: accessToken, endpoint: "/media_data")
        return try Self.parseMedias(data)
    }

    func fetchDownloadURL(forKey key: String, accessToken: String) async throws -> URL {
        let encoded = key.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? key
        let path = "/media_data/\(encoded)/download_url"
        let data = try await getJSON(path: path, accessToken: accessToken, endpoint: path)
        return try Self.parseDownloadURL(data)
    }

    func download(key: String, accessToken: String) async throws -> Data {
        let url = try await fetchDownloadURL(forKey: key, accessToken: accessToken)
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData)
        request.httpMethod = "GET"
        request.timeoutInterval = 180
        request.setValue("application/octet-stream", forHTTPHeaderField: "Accept")
        // Use a file download task rather than buffering the entire response in data(for:).
        let (location, response) = try await session.download(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw SonyCloudBackupError.invalidResponse("/media_data/\(key)/data")
        }
        guard (200..<300).contains(http.statusCode) else {
            throw SonyCloudBackupError.httpStatus(http.statusCode, "备份文件下载")
        }
        defer { try? FileManager.default.removeItem(at: location) }
        let attributes = try FileManager.default.attributesOfItem(atPath: location.path)
        let byteCount = (attributes[.size] as? NSNumber)?.intValue ?? 0
        guard byteCount > 0 else { throw SonyCloudBackupError.emptyDownload }
        guard byteCount <= Self.maxDownloadBytes else {
            throw SonyCloudBackupError.tooLarge(byteCount)
        }
        return try Data(contentsOf: location, options: .mappedIfSafe)
    }

    // MARK: - 解析（拆出为静态方法便于单元测试）

    static func parseMedias(_ data: Data) throws -> [SonyCloudBackupMedia] {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let items = object["medias"] as? [[String: Any]] else {
            throw SonyCloudBackupError.invalidResponse("/media_data")
        }
        let withFraction = ISO8601DateFormatter()
        withFraction.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let plain = ISO8601DateFormatter()
        plain.formatOptions = [.withInternetDateTime]

        var seen = Set<String>()
        let medias: [SonyCloudBackupMedia] = try items.map { item in
            // 列表异常不能被当成没有备份，尤其不能据此发起创建。
            guard let key = item["media_data_key"] as? String, !key.isEmpty,
                  key == key.trimmingCharacters(in: .whitespacesAndNewlines), seen.insert(key).inserted else {
                throw SonyCloudBackupError.invalidResponse("/media_data")
            }
            let raw = item["modified_time"] as? String ?? ""
            let date = withFraction.date(from: raw) ?? plain.date(from: raw)
            return SonyCloudBackupMedia(key: key, modifiedAt: date)
        }
        return medias.sorted { lhs, rhs in
            if lhs.isImportable != rhs.isImportable { return lhs.isImportable }
            return lhs.key < rhs.key
        }
    }

    static func parseDownloadURL(_ data: Data) throws -> URL {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let string = object["download_url"] as? String,
              let url = URL(string: string),
              url.scheme?.lowercased() == "https",
              url.host != nil else {
            throw SonyCloudBackupError.invalidDownloadURL
        }
        return url
    }

    // MARK: - 请求

    /// 把服务端返回的错误信息拼进错误描述，便于在界面上直接看到原因。
    static func errorDetail(endpoint: String, data: Data) -> String {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return endpoint }
        let message = (object["message"] as? String)
            ?? (object["error_description"] as? String)
            ?? (object["error"] as? String)
            ?? ""
        return message.isEmpty ? endpoint : "\(endpoint)（\(message)）"
    }

    private func getJSON(path: String, accessToken: String, endpoint: String) async throws -> Data {
        let token = accessToken.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !token.isEmpty else { throw SonyCloudBackupError.httpStatus(401, endpoint) }
        guard let url = URL(string: host + path) else {
            throw SonyCloudBackupError.invalidResponse(endpoint)
        }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData)
        request.httpMethod = "GET"
        request.timeoutInterval = 30
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("v1", forHTTPHeaderField: "x-api-version")
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")

        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw SonyCloudBackupError.invalidResponse(endpoint)
        }
        guard (200..<300).contains(http.statusCode) else {
            throw SonyCloudBackupError.httpStatus(http.statusCode, Self.errorDetail(endpoint: endpoint, data: data))
        }
        return data
    }
}
