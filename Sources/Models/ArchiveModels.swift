import Foundation
import SwiftData

@Model
final class ArchiveRecord {
    var id: UUID
    var timestamp: Date
    var deviceID: String
    var deviceName: String
    var category: String
    var metric: String
    var value: Double
    var unit: String
    var source: String
    @Attribute(.unique) var dedupKey: String
    var payloadJSON: String

    init(timestamp: Date, deviceID: String = "", deviceName: String = "",
         category: String, metric: String, value: Double = 0, unit: String = "",
         source: String, dedupKey: String, payloadJSON: String = "{}") {
        self.id = UUID()
        self.timestamp = timestamp
        self.deviceID = deviceID
        self.deviceName = deviceName
        self.category = category
        self.metric = metric
        self.value = value
        self.unit = unit
        self.source = source
        self.dedupKey = dedupKey
        self.payloadJSON = payloadJSON
    }
}

@Model
final class ArchiveDevice {
    @Attribute(.unique) var deviceID: String
    var name: String
    var colorCode: Int
    var firmware: String
    var firstSeen: Date?
    var lastSeen: Date?

    init(deviceID: String, name: String, colorCode: Int = 0, firmware: String = "") {
        self.deviceID = deviceID
        self.name = name
        self.colorCode = colorCode
        self.firmware = firmware
    }
}

@Model
final class ImportSession {
    var id: UUID
    var importedAt: Date
    var sourceName: String
    var recordCount: Int
    var duplicateCount: Int
    var warningsJSON: String

    init(sourceName: String, recordCount: Int, duplicateCount: Int, warnings: [String]) {
        self.id = UUID()
        self.importedAt = .now
        self.sourceName = sourceName
        self.recordCount = recordCount
        self.duplicateCount = duplicateCount
        self.warningsJSON = (try? String(data: JSONSerialization.data(withJSONObject: warnings), encoding: .utf8)) ?? "[]"
    }
}
