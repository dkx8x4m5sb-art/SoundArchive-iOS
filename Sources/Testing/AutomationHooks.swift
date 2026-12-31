import Foundation
import SwiftUI
import SwiftData

/// 自动化测试入口。
///
/// 仅在设置了对应环境变量时生效，正常使用时不会触发任何行为：
/// - `SOUND_ARCHIVE_TEST_ZIP`：启动后自动导入该路径的 ZIP。
/// - `SOUND_ARCHIVE_TEST_TOUR`：启动后依次切换我的设备、探索的四个分区与菜单，便于录屏覆盖全部界面。
/// - `SOUND_ARCHIVE_TEST_TAB`：启动后直接切到指定页面（0 为我的设备，1–4 为探索的四个分区，5 为菜单），用于逐页截图。
/// - `SOUND_ARCHIVE_TEST_RESULT`：把导入结果以 JSON 写入该路径，供 CI 断言。
enum AutomationHooks {
    static var zipPath: String? {
        environmentValue("SOUND_ARCHIVE_TEST_ZIP")
    }

    static var tourEnabled: Bool {
        let value = environmentValue("SOUND_ARCHIVE_TEST_TOUR")
        return value == "1" || value?.lowercased() == "true"
    }

    /// 仅在设置了 `SOUND_ARCHIVE_TEST_TAB` 时生效：启动后直接切到指定页面（0 为我的设备，1–4 为探索分区，5 为菜单）。
    static var initialTab: Int? {
        guard let value = environmentValue("SOUND_ARCHIVE_TEST_TAB") else { return nil }
        return Int(value)
    }

    static var resultPath: String? {
        environmentValue("SOUND_ARCHIVE_TEST_RESULT")
    }

    private static func environmentValue(_ key: String) -> String? {
        let value = ProcessInfo.processInfo.environment[key]
        guard let value, !value.isEmpty else { return nil }
        return value
    }

    /// 自动导入指定 ZIP。文件不存在时返回说明文字，便于在告警中看到原因。
    @MainActor
    static func autoImport(into context: ModelContext) async -> String? {
        guard let path = zipPath else { return nil }
        let url = URL(fileURLWithPath: path)
        guard FileManager.default.fileExists(atPath: url.path) else {
            let message = "测试入口：找不到文件 \(path)"
            writeResult(["status": "missing-file", "message": message])
            return message
        }
        do {
            let report = try ArchiveImporter().importZIP(url, into: context)
            writeResult([
                "status": "ok",
                "inserted": report.inserted,
                "duplicates": report.duplicates,
                "warnings": report.warnings,
                "discoveredFiles": report.discoveredFiles
            ])
            return "导入完成\n新增：\(report.inserted)\n重复：\(report.duplicates)\n提示：\(report.warnings.joined(separator: "\n"))"
        } catch {
            writeResult([
                "status": "failed",
                "message": error.localizedDescription
            ])
            return "导入失败：\(error.localizedDescription)"
        }
    }

    /// 把结果写成 JSON。仅在设置了 `SOUND_ARCHIVE_TEST_RESULT` 时执行。
    private static func writeResult(_ payload: [String: Any]) {
        guard let path = resultPath else { return }
        guard let data = try? JSONSerialization.data(
            withJSONObject: payload, options: [.sortedKeys]
        ) else { return }
        try? data.write(to: URL(fileURLWithPath: path))
    }
}
