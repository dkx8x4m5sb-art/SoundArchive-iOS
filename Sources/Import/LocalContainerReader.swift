import Foundation
import ZIPFoundation

enum LocalContainerError: LocalizedError {
    case noDatabases

    var errorDescription: String? {
        switch self {
        case .noDatabases:
            return "ZIP 中没有找到 Sound Connect 的 sl_main_data_repository.db 或 your_headphones.db。"
        }
    }
}

/// 读取用户选择的 Sound Connect 容器 ZIP，取出其中可对齐的官方 SQLite 数据库。
///
/// 只在临时目录解压和读取，不修改原始 ZIP；若数据库处于 WAL 模式，会先对临时副本
/// 执行 `wal_checkpoint(TRUNCATE)`，把 `-wal` 里的改动合并进主文件后再读取。
enum LocalContainerReader {
    static let slMain = "sl_main_data_repository.db"
    static let slBackup = "sl_backup_data_repository.db"
    static let yhMain = "your_headphones.db"

    static func readDatabases(from zipURL: URL) throws -> [String: Data] {
        let access = zipURL.startAccessingSecurityScopedResource()
        defer { if access { zipURL.stopAccessingSecurityScopedResource() } }

        let work = FileManager.default.temporaryDirectory
            .appendingPathComponent("SoundArchive-Container-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: work) }

        let archive = try Archive(url: zipURL, accessMode: .read)
        for entry in archive {
            let components = entry.path.split(separator: "/")
            guard !entry.path.hasPrefix("/"),
                  !components.contains(".."),
                  !entry.path.contains("\\") else { continue }
            let destination = work.appendingPathComponent(entry.path).standardizedFileURL
            guard destination.path.hasPrefix(work.standardizedFileURL.path + "/") else { continue }
            try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(),
                                                    withIntermediateDirectories: true)
            _ = try archive.extract(entry, to: destination)
        }

        let enumerator = FileManager.default.enumerator(at: work, includingPropertiesForKeys: nil)
        let urls = (enumerator?.allObjects as? [URL]) ?? []
        var result: [String: Data] = [:]
        for name in [slMain, slBackup, yhMain] {
            guard let url = urls.first(where: { $0.lastPathComponent == name }) else { continue }
            if let writer = try? SQLiteWriter(url: url) {
                _ = try? writer.exec("PRAGMA wal_checkpoint(TRUNCATE);")
                writer.close()
            }
            result[name] = try Data(contentsOf: url)
        }
        guard !result.isEmpty else { throw LocalContainerError.noDatabases }
        return result
    }
}
