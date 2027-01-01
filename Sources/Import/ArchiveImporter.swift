import Foundation
import SwiftData
import ZIPFoundation
import CryptoKit

struct ImportReport: Sendable {
    var inserted = 0
    var duplicates = 0
    var warnings: [String] = []
    var discoveredFiles: [String] = []
}

/// 串行处理从文档选择器导入的 ZIP。只把值类型报告带回界面，不跨线程传递 SwiftData 模型。
actor ArchiveImportWorker {
    static let shared = ArchiveImportWorker()

    func importDocument(_ url: URL, container: ModelContainer, ownerID: String?) throws -> ImportReport {
        let local = try PickedFile.materialize(url)
        defer { try? FileManager.default.removeItem(at: local) }
        let context = ModelContext(container)
        context.autosaveEnabled = false
        return try ArchiveImporter().importZIP(local, into: context, ownerID: ownerID)
    }
}

final class ArchiveImporter {
    private var importingOwnerID: String?
    private var insertedKeys = Set<String>()
    private var importingZIP = false
    func importZIP(_ sourceURL: URL, into context: ModelContext, ownerID: String? = nil) throws -> ImportReport {
        importingOwnerID = ownerID
        importingZIP = true
        defer {
            importingOwnerID = nil
            importingZIP = false
            insertedKeys.removeAll()
        }
        let access = sourceURL.startAccessingSecurityScopedResource()
        defer { if access { sourceURL.stopAccessingSecurityScopedResource() } }

        let work = FileManager.default.temporaryDirectory
            .appendingPathComponent("SoundArchive-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: work) }

        let archive = try Archive(url: sourceURL, accessMode: .read)
        for entry in archive {
            // Reject absolute paths and traversal components before extraction.
            let components = entry.path.split(separator: "/")
            guard entry.type != .symlink, !entry.path.hasPrefix("/"),
                  !components.contains(".."),
                  !entry.path.contains("\\") else {
                continue
            }
            let destination = work.appendingPathComponent(entry.path).standardizedFileURL
            guard destination.path.hasPrefix(work.standardizedFileURL.path + "/") else {
                continue
            }
            try FileManager.default.createDirectory(
                at: destination.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            _ = try archive.extract(entry, to: destination)
        }

        var report = ImportReport()
        let enumerator = FileManager.default.enumerator(at: work, includingPropertiesForKeys: nil)
        let urls = (enumerator?.allObjects as? [URL]) ?? []
        report.discoveredFiles = urls.map { $0.lastPathComponent }

        let databaseURLs = urls.filter {
            ["sl_main_data_repository.db", "sl_backup_data_repository.db",
             "your_headphones.db", "MDRAdaptiveSoundControl.sqlite",
             "StoredDevice.sqlite"].contains($0.lastPathComponent)
        }

        var templates: [String: SonyBackupSchema] = [:]
        for dbURL in databaseURLs {
            do {
                try ingestSQLite(url: dbURL, label: dbURL.lastPathComponent,
                                 into: context, report: &report)
                if let domain = SonyBackupDomain(file: dbURL.lastPathComponent),
                   templates[domain.rawValue] == nil || dbURL.lastPathComponent == LocalContainerReader.slMain {
                    templates[domain.rawValue] = try? SonyBackupSchema.capture(from: dbURL, domain: domain)
                }
            } catch {
                report.warnings.append("\(dbURL.lastPathComponent)：\(error)")
            }
        }

        let realmFiles = urls.filter { $0.pathExtension.lowercased() == "realm" }
        if !realmFiles.isEmpty {
            report.warnings.append("发现 \(realmFiles.count) 个 Realm 数据库。当前版本先登记文件，Realm 专用解析器将在后续版本接入；原始文件不会被修改。")
        }

        let session = ImportSession(sourceName: sourceURL.lastPathComponent,
                                     recordCount: report.inserted,
                                     duplicateCount: report.duplicates,
                                     warnings: report.warnings)
        if !templates.isEmpty {
            session.backupSchemaData = try? JSONEncoder().encode(templates)
            session.schemaOwnerID = ownerID
        }
        context.insert(session)
        try context.save()
        return report
    }

    /// 解析单个 SQLite 数据库的全部表并写入档案。本地 ZIP 导入与云端 SQLite 备份导入共用。
    func ingestSQLite(url: URL, label: String, into context: ModelContext,
                      report: inout ImportReport) throws {
        defer { if !importingZIP { insertedKeys.removeAll() } }
        let reader = try SQLiteReader(url: url)
        defer { reader.close() }
        for table in reader.tables() {
            let safeTable = table.replacingOccurrences(of: "\"", with: "\"\"")
            let rows = try reader.checkedQuery("SELECT * FROM \"\(safeTable)\"")
            for row in rows {
                try ingest(row: row, table: table, filename: label,
                           context: context, report: &report)
            }
        }
    }

    private func ingest(row: [String: Any], table: String, filename: String,
                        context: ModelContext, report: inout ImportReport) throws {
        let deviceID = string(row["device_unique_id"] ?? row["device_id"] ?? row["tandem_uniqueId"] ?? row["unique_id"] ?? row["uniqueId"])
        let deviceName = string(row["name"] ?? row["device_name"] ?? row["model_name"])
        var date = Date.distantPast
        var category = "原始数据"
        var metric = table
        var value = 0.0
        var unit = ""

        if table == "sl_log_data" || table == "sl_current_data" {
            let millis = number(row["corrected_time_stamp"])
            let seconds = millis > 10_000_000_000 ? millis / 1000 : (millis > 0 ? millis : number(row["time_stamp"]))
            if seconds > 0 { date = Date(timeIntervalSince1970: seconds) }
            if let pressure = row["accumulated_sound_pressure"], !(pressure is NSNull) {
                category = "声音压力"
                metric = "accumulated_sound_pressure"
                value = number(pressure)
                unit = "原始计数"
                let digest = stableDigest(table: table, row: row)
                try insertRecord(row: row, table: table, category: category, metric: metric,
                                 value: value, unit: unit, date: date, deviceID: deviceID,
                                 deviceName: deviceName, digest: digest, sourceFile: filename,
                                 context: context, report: &report)
            }
            if let listening = row["accumulated_view_time"], !(listening is NSNull) {
                category = "聆听时长"
                metric = "accumulated_view_time"
                value = number(listening)
                unit = "原始计数（待核实）"
                let digest = stableDigest(table: table + "#view_time", row: row)
                try insertRecord(row: row, table: table, category: category, metric: metric,
                                 value: value, unit: unit, date: date, deviceID: deviceID,
                                 deviceName: deviceName, digest: digest, sourceFile: filename,
                                 context: context, report: &report)
            }
            let hasPressure = row["accumulated_sound_pressure"].map { !($0 is NSNull) } ?? false
            let hasViewTime = row["accumulated_view_time"].map { !($0 is NSNull) } ?? false
            if !hasPressure && !hasViewTime {
                category = "原始数据"
                metric = table
            } else { return }
        } else if table == "yh_use_time" || table == "yh_asc_use_time" {
            category = table == "yh_asc_use_time" ? "自适应声音控制记录" : "使用记录"
            metric = table == "yh_asc_use_time" ? "asc_duration" : "duration"
            let start = number(row["start_time"])
            let end = number(row["end_time"])
            if start > 0 { date = Date(timeIntervalSince1970: start / 1000) }
            value = max(0, end - start) / 60000
            unit = "分钟"
        } else if table == "yh_headphones_usage_day" {
            category = "每日使用"
            metric = "usage_day"
            var components = DateComponents()
            components.year = Int(number(row["year"]))
            components.month = Int(number(row["month"]))
            components.day = Int(number(row["day"]))
            date = Calendar(identifier: .gregorian).date(from: components) ?? .distantPast
            value = 1
            unit = "天"
        } else if table == "yh_badge" {
            category = "徽章"
            metric = string(row["badge_type"])
            value = number(row["level"])
            date = Date(timeIntervalSince1970: number(row["obtained_time"]) / 1000)
        } else if table == "ZMDRADAPTIVESOUNDCONTROLSETTINGSDATA" {
            category = "耳机设置"
            metric = string(row["ZKEY"])
            value = 0
        } else if table == "ZSTOREDDEVICE" {
            category = "设备档案"
            metric = "device_profile"
        }

        let digest = stableDigest(table: table, row: row)
        try insertRecord(row: row, table: table, category: category, metric: metric,
                         value: value, unit: unit, date: date, deviceID: deviceID,
                         deviceName: deviceName, digest: digest, sourceFile: filename,
                         context: context, report: &report)

        if table == "ZSTOREDDEVICE" {
            upsertDevice(from: row, context: context)
        } else if table == "sl_device" || table == "yh_device" {
            upsertDevice(from: row, context: context)
        }
    }

    private func insertRecord(row: [String: Any], table: String, category: String, metric: String,
                              value: Double, unit: String, date: Date, deviceID: String,
                              deviceName: String, digest: String, sourceFile: String,
                              context: ModelContext, report: inout ImportReport) throws {
        guard insertedKeys.insert(digest).inserted else { report.duplicates += 1; return }
        let descriptor = FetchDescriptor<ArchiveRecord>(predicate: #Predicate { $0.dedupKey == digest })
        if try context.fetchCount(descriptor) > 0 { report.duplicates += 1; return }
        let record = ArchiveRecord(timestamp: date, deviceID: deviceID, deviceName: deviceName,
                                     category: category, metric: metric, value: value, unit: unit,
                                     source: "\(sourceFile)/\(table)", dedupKey: digest, payloadJSON: json(row))
        if record.backupDomain != nil { record.syncOwnerID = importingOwnerID }
        context.insert(record)
        report.inserted += 1
    }

    private func stableDigest(table: String, row: [String: Any]) -> String {
        let material = "\(table)|\(json(row))"
        return SHA256.hash(data: Data(material.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    private func upsertDevice(from row: [String: Any], context: ModelContext) {
        var profile = row
        if let raw = row["ZDATA"] as? String, let data = raw.data(using: .utf8),
           let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            profile.merge(object) { current, _ in current }
        }
        let id = string(profile["device_unique_id"] ?? profile["device_id"] ?? profile["unique_id"] ?? profile["uniqueId"] ?? profile["tandem_uniqueId"] ?? profile["tandem_unique_id"] ?? profile["BLEAddress"] ?? profile["ble_address"] ?? profile["BLEHash"] ?? profile["ble_hash"] ?? profile["bluetooth_address"])
        let name = string(profile["model_name"] ?? profile["model_series"] ?? profile["model"] ?? profile["name"] ?? profile["device_name"])
        guard !id.isEmpty else { return }
        let descriptor = FetchDescriptor<ArchiveDevice>(predicate: #Predicate { $0.deviceID == id })
        let existing = (try? context.fetch(descriptor))?.first
        let color = Int(number(profile["color"] ?? profile["color_code"] ?? profile["ZCOLOR"]))
        let firmware = string(profile["firmware_version"] ?? profile["firmware"] ?? profile["fw_version"])
        if let existing {
            if !name.isEmpty { existing.name = name }
            if !firmware.isEmpty { existing.firmware = firmware }
            if color != 0 { existing.colorCode = color }
        } else {
            context.insert(ArchiveDevice(deviceID: id, name: name.isEmpty ? "Sony 耳机" : name,
                                         colorCode: color, firmware: firmware))
        }
    }

    private func string(_ value: Any?) -> String {
        guard let value, !(value is NSNull) else { return "" }
        return String(describing: value)
    }

    private func number(_ value: Any?) -> Double {
        if let n = value as? NSNumber { return n.doubleValue }
        if let s = value as? String { return Double(s) ?? 0 }
        return 0
    }

    private func json(_ object: [String: Any]) -> String {
        let data = (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])) ?? Data("{}".utf8)
        return String(data: data, encoding: .utf8) ?? "{}"
    }
}
