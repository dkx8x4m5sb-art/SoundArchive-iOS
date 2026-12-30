import XCTest
import SwiftData
import Realm
import Realm.Dynamic
@testable import SoundArchive

// MARK: - 合成 Realm 测试模型（类名与字段名与 Sound Connect 云端备份一致，数值均为虚构）
// 注意：测试目标与 App 一样只链接 Realm（ObjC 动态库），不使用 RealmSwift 产品，
// 否则同一进程会同时加载两个包含 RLM* 类的动态库并导致运行时崩溃。

@objc(class_NSlDevice)
final class FixtureSlDevice: RLMObject {
    @objc dynamic var uniqueId: String = ""
    @objc dynamic var name: String = ""
    @objc dynamic var color: Int = 0
}

@objc(class_NSlLogDataTwsL)
final class FixtureSlLog: RLMObject {
    @objc dynamic var nSlDevice: FixtureSlDevice?
    @objc dynamic var timeStamp: Int64 = 0
    @objc dynamic var rtcResetCounter: Int = 0
    @objc dynamic var accumulatedViewTime: Int = 0
    @objc dynamic var accumulatedSoundPressure: Int = 0
    @objc dynamic var correctedTimeStamp: Int64 = 0
    @objc dynamic var ambientTime: Int = 0
}

@objc(class_YhDevice)
final class FixtureYhDevice: RLMObject {
    @objc dynamic var deviceId: String = ""
    @objc dynamic var deviceName: String = ""
    @objc dynamic var modelColor: Int = 0
}

@objc(class_YhUseTime)
final class FixtureYhUseTime: RLMObject {
    @objc dynamic var startTime: Int64 = 0
    @objc dynamic var endTime: Int64 = 0
    @objc dynamic var accumulatedTime: Int64 = 0
    @objc dynamic var deviceInformation: FixtureYhDevice?
}

@objc(class_YhHeadphonesUsageDay)
final class FixtureUsageDay: RLMObject {
    @objc dynamic var year: Int = 0
    @objc dynamic var month: Int = 0
    @objc dynamic var day: Int = 0
    @objc dynamic var dayOfYear: Int = 0
    @objc dynamic var deviceInformation: FixtureYhDevice?
}

// MARK: - 测试

final class CloudBackupTests: XCTestCase {
    func testParseMediasSortsImportableFirst() throws {
        let json = """
        {"medias":[
          {"media_data_key":"backupfile_brir_atms","modified_time":"2024-01-13T08:26:21+00:00"},
          {"media_data_key":"yh_backup_file","modified_time":"2025-02-24T16:19:38+00:00"},
          {"media_data_key":"sl_realm_backup_file","modified_time":"2025-02-24T16:20:06+00:00"}
        ]}
        """
        let medias = try SonyCloudBackupClient.parseMedias(Data(json.utf8))
        XCTAssertEqual(medias.count, 3)
        XCTAssertEqual(medias[0].key, "sl_realm_backup_file")
        XCTAssertEqual(medias[1].key, "yh_backup_file")
        XCTAssertTrue(medias[0].isImportable)
        XCTAssertTrue(medias[1].isImportable)
        XCTAssertFalse(medias[2].isImportable)
        XCTAssertNotNil(medias[0].modifiedAt)
        XCTAssertFalse(medias[0].displayName.isEmpty)
    }

    func testParseMediasRejectsMalformedPayload() {
        XCTAssertThrowsError(try SonyCloudBackupClient.parseMedias(Data("not json".utf8)))
        XCTAssertThrowsError(try SonyCloudBackupClient.parseMedias(Data("{}".utf8)))
    }

    func testParseDownloadURLRequiresHTTPS() throws {
        let ok = #"{"download_url":"https://example-bucket.s3.amazonaws.com/path/data?X-Amz-Signature=abc"}"#
        let url = try SonyCloudBackupClient.parseDownloadURL(Data(ok.utf8))
        XCTAssertEqual(url.host, "example-bucket.s3.amazonaws.com")

        let insecure = #"{"download_url":"http://example.com/data"}"#
        XCTAssertThrowsError(try SonyCloudBackupClient.parseDownloadURL(Data(insecure.utf8)))

        let missing = #"{"other":"https://example.com"}"#
        XCTAssertThrowsError(try SonyCloudBackupClient.parseDownloadURL(Data(missing.utf8)))
    }

    func testSnakeCaseNormalization() {
        XCTAssertEqual(CloudRealmImporter.snakeCase("accumulatedSoundPressure"), "accumulated_sound_pressure")
        XCTAssertEqual(CloudRealmImporter.snakeCase("nSlDevice"), "n_sl_device")
        XCTAssertEqual(CloudRealmImporter.snakeCase("dayOfYear"), "day_of_year")
        XCTAssertEqual(CloudRealmImporter.snakeCase("deviceName"), "device_name")
    }

    @MainActor
    func testRealmBackupImportMapsRecordsAndDeduplicates() throws {
        let container = try ModelContainer(
            for: ArchiveRecord.self, ArchiveDevice.self, ImportSession.self,
            configurations: ModelConfiguration(isStoredInMemoryOnly: true)
        )
        let context = ModelContext(container)

        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("CloudBackupTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let fixtureURL = directory.appendingPathComponent("fixture.realm")
        let copyURL = directory.appendingPathComponent("fixture-copy.realm")
        let configuration = RLMRealmConfiguration()
        configuration.fileURL = fixtureURL
        configuration.schemaVersion = 0
        configuration.objectClasses = [
            FixtureSlDevice.self, FixtureSlLog.self,
            FixtureYhDevice.self, FixtureYhUseTime.self, FixtureUsageDay.self
        ]
        let realm = try RLMRealm(configuration: configuration)
        realm.beginWriteTransaction()
        let slDevice = FixtureSlDevice()
        realm.add(slDevice)
        setValues(slDevice, ["uniqueId": "SL-TEST-1", "name": "WH-1000XM5", "color": 2])

        let log = FixtureSlLog()
        realm.add(log)
        setValues(log, ["nSlDevice": slDevice, "timeStamp": 1_700_000_100_000,
                        "correctedTimeStamp": 1_700_000_100_000,
                        "accumulatedSoundPressure": 12345, "accumulatedViewTime": 6789,
                        "rtcResetCounter": 1])

        let yhDevice = FixtureYhDevice()
        realm.add(yhDevice)
        setValues(yhDevice, ["deviceId": "YH-TEST-1", "deviceName": "WF-1000XM3", "modelColor": 1])

        let useTime = FixtureYhUseTime()
        realm.add(useTime)
        setValues(useTime, ["startTime": 1_700_000_000_000, "endTime": 1_700_000_060_000,
                            "accumulatedTime": 60_000, "deviceInformation": yhDevice])

        let usageDayFixture = FixtureUsageDay()
        realm.add(usageDayFixture)
        setValues(usageDayFixture, ["year": 2025, "dayOfYear": 32, "deviceInformation": yhDevice])
        try realm.commitWriteTransaction()
        for schema in realm.schema.objectSchema {
            let props = schema.properties.map { "\($0.name):\($0.type.rawValue)" }.joined(separator: ",")
            print("DBG|schema|\(schema.className)|\(props)")
        }
        let deviceObjects = realm.allObjects("class_YhDevice")
        if deviceObjects.count > 0 {
            let firstDevice = deviceObjects[0]
            print("DBG|readback|deviceId=\(String(describing: RLMObjectBaseObjectForKeyedSubscript(firstDevice, "deviceId")))|deviceName=\(String(describing: RLMObjectBaseObjectForKeyedSubscript(firstDevice, "deviceName")))")
        }
        try realm.writeCopy(to: copyURL, encryptionKey: nil)
        let data = try Data(contentsOf: copyURL)

        let importer = CloudRealmImporter()
        let first = try importer.importData(data, mediaKey: "yh_backup_file", into: context)
        // sl log 行产出压力 + 聆听时长 2 条；sl device / yh device 各 1 条设备档案；
        // yh use time 1 条；usage day 1 条，共 6 条。
        XCTAssertEqual(first.inserted, 6)
        XCTAssertEqual(first.duplicates, 0)
        XCTAssertEqual(first.devices, 2)
        XCTAssertEqual(first.tables, 5)
        XCTAssertTrue(first.warnings.isEmpty)

        let records = try context.fetch(FetchDescriptor<ArchiveRecord>())
        XCTAssertEqual(records.count, 6)
        print("DBG|report|inserted=\(first.inserted) dup=\(first.duplicates) dev=\(first.devices) tables=\(first.tables) warn=\(first.warnings)")
        for record in records {
            print("DBG|record|\(record.category)|\(record.metric)|\(record.deviceID)|\(record.deviceName)|\(record.payloadJSON)")
        }

        let duration = try XCTUnwrap(records.first { $0.metric == "duration" })
        XCTAssertEqual(duration.value, 1.0, accuracy: 0.001)
        XCTAssertEqual(duration.unit, "分钟")
        XCTAssertEqual(duration.source, "云备份/yh_backup_file/YhUseTime")
        XCTAssertFalse(duration.payloadJSON.isEmpty)
        XCTAssertTrue(duration.payloadJSON.contains("device_information"))

        let pressure = try XCTUnwrap(records.first { $0.metric == "accumulated_sound_pressure" })
        XCTAssertEqual(pressure.value, 12345)
        XCTAssertEqual(pressure.deviceID, "SL-TEST-1")
        XCTAssertEqual(pressure.deviceName, "WH-1000XM5")
        XCTAssertEqual(pressure.timestamp.timeIntervalSince1970, 1_700_000_100, accuracy: 0.01)

        let viewTime = try XCTUnwrap(records.first { $0.metric == "accumulated_view_time" })
        XCTAssertEqual(viewTime.value, 6789)

        let usageDay = try XCTUnwrap(records.first { $0.metric == "usage_day" })
        XCTAssertEqual(usageDay.value, 1)
        let components = Calendar(identifier: .gregorian).dateComponents([.year, .month, .day], from: usageDay.timestamp)
        XCTAssertEqual(components.year, 2025)
        XCTAssertEqual(components.month, 2)
        XCTAssertEqual(components.day, 1)

        let devices = try context.fetch(FetchDescriptor<ArchiveDevice>())
        XCTAssertEqual(Set(devices.map(\.deviceID)), ["SL-TEST-1", "YH-TEST-1"])
        XCTAssertEqual(devices.first { $0.deviceID == "YH-TEST-1" }?.name, "WF-1000XM3")
        XCTAssertEqual(devices.first { $0.deviceID == "SL-TEST-1" }?.colorCode, 2)

        // 同一份备份重复同步：全部判定为重复，不新增记录或设备。
        let second = try importer.importData(data, mediaKey: "yh_backup_file", into: context)
        XCTAssertEqual(second.inserted, 0)
        XCTAssertEqual(second.duplicates, 6)
        XCTAssertEqual(second.devices, 0)
        XCTAssertEqual(try context.fetch(FetchDescriptor<ArchiveRecord>()).count, 6)
    }

    private func setValues(_ object: RLMObjectBase, _ values: [String: Any]) {
        for (key, value) in values {
            RLMObjectBaseSetObjectForKeyedSubscript(object, key, value)
        }
    }
}
