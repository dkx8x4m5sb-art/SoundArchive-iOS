import Foundation
import SwiftData
import CryptoKit
import Realm
import Realm.Dynamic
import Realm.Private

struct CloudBackupImportReport: Sendable {
    var inserted = 0
    var duplicates = 0
    var devices = 0
    var tables = 0
    var warnings: [String] = []
}

enum CloudBackupImportError: LocalizedError {
    case realmOpenFailed(String)
    case invalidRealm(String)
    case sqliteFailed(String)
    case unsupportedFormat

    var errorDescription: String? {
        switch self {
        case .realmOpenFailed(let message):
            return "无法打开云端备份数据库：\(message)"
        case .invalidRealm(let message):
            return "云端备份内容不是可识别的 Realm 数据库：\(message)"
        case .sqliteFailed(let message):
            return "云端 SQLite 备份解析失败：\(message)"
        case .unsupportedFormat:
            return "云端备份既不是 SQLite 也不是 Realm 数据库，无法识别。"
        }
    }
}

/// 解析 Sound Connect 云端备份（Realm 文件）并写入本地 SwiftData 档案。
///
/// 只读打开下载到临时目录的副本，不修改云端或原始备份。云端 Realm 表名带 `class_` 前缀，
/// 字段为驼峰命名；这里统一转为蛇形命名后沿用与本地 SQLite 导入一致的指标口径。
/// 去重键包含 `mediaKey` 与表名，重复同步同一份云端备份不会重复入库。
@MainActor
final class CloudRealmImporter {
    private let maxRowsPerTable = 50_000

    func importData(_ data: Data, mediaKey: String, into context: ModelContext) throws -> CloudBackupImportReport {
        var report = CloudBackupImportReport()
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("SoundArchive-Cloud-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let fileURL = directory.appendingPathComponent("\(mediaKey).realm")
        try data.write(to: fileURL)

        let config = RLMRealmConfiguration()
        config.fileURL = fileURL
        // This is a downloaded copy in a temporary directory, not the cloud original
        // or the Sound Connect local database. Allow Realm to upgrade this copy if needed.
        config.readOnly = false
        config.dynamic = true

        let realm: RLMRealm
        do {
            realm = try RLMRealm(configuration: config)
        } catch {
            throw CloudBackupImportError.realmOpenFailed(error.localizedDescription)
        }

        for schema in realm.schema.objectSchema {
            let className = schema.className
            report.tables += 1
            let objects = realm.allObjects(className)
            let total = Int(objects.count)
            let count = min(total, maxRowsPerTable)
            if total > maxRowsPerTable {
                report.warnings.append("\(className) 记录数 \(total) 超过上限，仅处理前 \(maxRowsPerTable) 条。")
            }
            for index in 0..<count {
                let object = objects[UInt(index)]
                let row = objectToRow(object)
                guard !row.isEmpty else { continue }
                try ingest(row: row, table: className, mediaKey: mediaKey, context: context, report: &report)
            }
        }
        return report
    }

    // MARK: - Realm 动态读取

    private func objectToRow(_ object: RLMObjectBase, depth: Int = 0) -> [String: Any] {
        guard let schema = RLMObjectBaseObjectSchema(object) else { return [:] }
        var row: [String: Any] = [:]
        for property in schema.properties {
            let value = RLMObjectBaseObjectForKeyedSubscript(object, property.name)
            if let converted = convert(value, depth: depth) {
                row[Self.snakeCase(property.name)] = converted
            }
        }
        return row
    }

    private func convert(_ value: Any?, depth: Int = 0) -> Any? {
        guard let value, !(value is NSNull), depth <= 3 else { return nil }
        if let date = value as? Date {
            return Int(date.timeIntervalSince1970 * 1000)
        }
        if let object = value as? RLMObjectBase {
            let row = objectToRow(object, depth: depth + 1)
            return row.isEmpty ? nil : row
        }
        if let array = value as? RLMArray<RLMObject> {
            var items: [Any] = []
            let count = min(Int(array.count), 200)
            for index in 0..<count {
                items.append(convert(array[UInt(index)], depth: depth + 1) ?? NSNull())
            }
            return items
        }
        if let results = value as? RLMResults<RLMObject> {
            var items: [Any] = []
            let count = min(Int(results.count), 200)
            for index in 0..<count {
                items.append(convert(results[UInt(index)], depth: depth + 1) ?? NSNull())
            }
            return items
        }
        if let data = value as? Data {
            return data.base64EncodedString()
        }
        if let uuid = value as? UUID {
            return uuid.uuidString
        }
        if let string = value as? String {
            return string
        }
        if let number = value as? NSNumber {
            return number
        }
        return String(describing: value)
    }

    nonisolated static func snakeCase(_ name: String) -> String {
        var result = ""
        for character in name {
            if character.isUppercase {
                if !result.isEmpty { result.append("_") }
                result.append(contentsOf: character.lowercased())
            } else {
                result.append(character)
            }
        }
        return result
    }

    // MARK: - 映射入库

    private func ingest(row: [String: Any], table: String, mediaKey: String,
                        context: ModelContext, report: inout CloudBackupImportReport) throws {
        let cleanTable = table.hasPrefix("class_") ? String(table.dropFirst("class_".count)) : table
        let source = "云备份/\(mediaKey)/\(cleanTable)"
        var date = Date.distantPast
        var category = "原始数据"
        var metric = cleanTable
        var value = 0.0
        var unit = ""

        let deviceInfo = row["n_sl_device"] as? [String: Any]
            ?? row["device_information"] as? [String: Any]
            ?? row["device"] as? [String: Any]
        var deviceID = string(deviceInfo?["device_id"] ?? deviceInfo?["unique_id"])
        var deviceName = string(deviceInfo?["device_name"] ?? deviceInfo?["name"])
        if deviceID.isEmpty { deviceID = string(row["device_id"] ?? row["unique_id"]) }
        if deviceName.isEmpty { deviceName = string(row["device_name"] ?? row["name"]) }
        if let plain = row["device_information"] as? String, !plain.isEmpty, deviceID.isEmpty {
            deviceID = plain
        }
        var color = deviceInfo.map { Int(number($0["model_color"] ?? $0["color"])) } ?? 0
        if color == 0 { color = Int(number(row["model_color"] ?? row["color"])) }

        if cleanTable.hasPrefix("NSlLogData") || cleanTable.hasPrefix("NSlCurrentData") {
            date = timestamp(row["corrected_time_stamp"] ?? row["time_stamp"]) ?? .distantPast
            let pressure = row["accumulated_sound_pressure"]
            let viewTime = row["accumulated_view_time"]
            if pressure != nil || viewTime != nil {
                if let pressure {
                    try insertRecord(table: cleanTable, variant: "pressure", row: row,
                                     category: "声音压力", metric: "accumulated_sound_pressure",
                                     value: number(pressure), unit: "原始计数", date: date,
                                     deviceID: deviceID, deviceName: deviceName, source: source,
                                     context: context, report: &report)
                }
                if let viewTime {
                    try insertRecord(table: cleanTable, variant: "view_time", row: row,
                                     category: "聆听时长", metric: "accumulated_view_time",
                                     value: number(viewTime), unit: "原始计数（待核实）", date: date,
                                     deviceID: deviceID, deviceName: deviceName, source: source,
                                     context: context, report: &report)
                }
                if deviceInfo != nil {
                    upsertDevice(id: deviceID, name: deviceName, color: color, context: context, report: &report)
                }
                return
            }
        } else if cleanTable == "YhUseTime" {
            category = "使用记录"
            metric = "duration"
            unit = "分钟"
            let start = number(row["start_time"])
            let end = number(row["end_time"])
            date = timestamp(row["start_time"]) ?? .distantPast
            if start > 0, end > start {
                value = (end - start) / 60000
            } else {
                value = number(row["accumulated_time"]) / 60000
            }
        } else if cleanTable == "YhHeadphonesUsageDay" {
            category = "每日使用"
            metric = "usage_day"
            unit = "天"
            value = 1
            date = usageDayDate(row) ?? .distantPast
        } else if cleanTable == "YhBadge" {
            category = "徽章"
            metric = string(row["badge_type"])
            value = number(row["level"])
            date = timestamp(row["obtained_time"]) ?? .distantPast
        } else if cleanTable == "YhDevice" || cleanTable == "NSlDevice" {
            category = "设备档案"
            metric = "device_profile"
            upsertDevice(id: deviceID, name: deviceName, color: color, context: context, report: &report)
        } else {
            date = genericDate(row) ?? .distantPast
        }

        try insertRecord(table: cleanTable, variant: "", row: row, category: category, metric: metric,
                         value: value, unit: unit, date: date, deviceID: deviceID, deviceName: deviceName,
                         source: source, context: context, report: &report)
    }

    private func usageDayDate(_ row: [String: Any]) -> Date? {
        let calendar = Calendar(identifier: .gregorian)
        let year = Int(number(row["year"]))
        guard year > 1970, year < 3000 else { return nil }
        let month = Int(number(row["month"]))
        let day = Int(number(row["day"]))
        if month >= 1, month <= 12, day >= 1, day <= 31 {
            var components = DateComponents()
            components.year = year
            components.month = month
            components.day = day
            if let date = calendar.date(from: components) { return date }
        }
        let dayOfYear = Int(number(row["day_of_year"]))
        if dayOfYear >= 1, dayOfYear <= 366 {
            var components = DateComponents()
            components.year = year
            components.month = 1
            components.day = 1
            if let start = calendar.date(from: components) {
                return calendar.date(byAdding: .day, value: dayOfYear - 1, to: start)
            }
        }
        return nil
    }

    private func genericDate(_ row: [String: Any]) -> Date? {
        for key in ["last_count_time", "time_stamp", "updated_time", "created_time"] {
            if let date = timestamp(row[key]) { return date }
        }
        return nil
    }

    private func insertRecord(table: String, variant: String, row: [String: Any],
                              category: String, metric: String, value: Double, unit: String,
                              date: Date, deviceID: String, deviceName: String, source: String,
                              context: ModelContext, report: inout CloudBackupImportReport) throws {
        let payload = json(row)
        let material = "\(variant)|\(table)|\(payload)"
        let digest = SHA256.hash(data: Data(material.utf8)).map { String(format: "%02x", $0) }.joined()
        let descriptor = FetchDescriptor<ArchiveRecord>(predicate: #Predicate { $0.dedupKey == digest })
        if try context.fetchCount(descriptor) > 0 {
            report.duplicates += 1
            return
        }
        context.insert(ArchiveRecord(timestamp: date, deviceID: deviceID, deviceName: deviceName,
                                     category: category, metric: metric, value: value, unit: unit,
                                     source: source, dedupKey: digest, payloadJSON: payload))
        report.inserted += 1
    }

    private func upsertDevice(id: String, name: String, color: Int,
                              context: ModelContext, report: inout CloudBackupImportReport) {
        guard !id.isEmpty else { return }
        let descriptor = FetchDescriptor<ArchiveDevice>(predicate: #Predicate { $0.deviceID == id })
        let existing = (try? context.fetch(descriptor))?.first
        if let existing {
            if !name.isEmpty, existing.name != name { existing.name = name }
            if color != 0, existing.colorCode != color { existing.colorCode = color }
        } else {
            context.insert(ArchiveDevice(deviceID: id, name: name.isEmpty ? "Sony 耳机" : name,
                                         colorCode: color, firmware: ""))
            report.devices += 1
        }
    }

    // MARK: - 类型转换

    private func number(_ value: Any?) -> Double {
        if let number = value as? NSNumber { return number.doubleValue }
        if let string = value as? String { return Double(string) ?? 0 }
        return 0
    }

    private func string(_ value: Any?) -> String {
        guard let value, !(value is NSNull) else { return "" }
        if let string = value as? String { return string }
        if let number = value as? NSNumber { return number.stringValue }
        return String(describing: value)
    }

    private func timestamp(_ value: Any?) -> Date? {
        if let date = value as? Date { return date }
        let raw = number(value)
        guard raw > 0 else { return nil }
        let millis = raw > 100_000_000_000 ? raw : raw * 1000
        return Date(timeIntervalSince1970: millis / 1000)
    }

    private func json(_ object: [String: Any]) -> String {
        let safe: Any
        if JSONSerialization.isValidJSONObject(object) {
            safe = object
        } else {
            safe = ["raw": String(describing: object)]
        }
        let data = (try? JSONSerialization.data(withJSONObject: safe, options: [.sortedKeys])) ?? Data("{}".utf8)
        return String(data: data, encoding: .utf8) ?? "{}"
    }
}
