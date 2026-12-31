import XCTest
@testable import SoundArchive

final class UsageSnapshotTests: XCTestCase {
    private let base = Calendar.current.date(from: DateComponents(year: 2024, month: 2, day: 3, hour: 12))!

    private func record(_ minuteOffset: Double, _ metric: String, _ value: Double,
                        device: String = "A", name: String? = nil) -> ArchiveRecord {
        ArchiveRecord(timestamp: base.addingTimeInterval(minuteOffset * 60),
                      deviceID: device,
                      deviceName: name ?? (device == "A" ? "WH-1000XM5" : "WF-1000XM5"),
                      category: "测试", metric: metric, value: value, unit: "",
                      source: "test", dedupKey: UUID().uuidString, payloadJSON: "{}")
    }

    private func values(_ records: [ArchiveRecord]) -> [UsageAnalytics.RecordValue] {
        records.map {
            UsageAnalytics.RecordValue(timestamp: $0.timestamp, deviceID: $0.deviceID,
                                       deviceName: $0.deviceName, category: $0.category,
                                       metric: $0.metric, value: $0.value)
        }
    }

    func testSnapshotAggregatesAndDeduplicatesSessionsAndMetrics() {
        let records = [
            record(0, "duration", 30, device: "A"),
            record(0, "duration", 30, device: "A"),        // 同一时段重复导入，只计一次
            record(60, "duration", 45, device: "A"),
            record(0, "duration", 15, device: "B"),
            record(0, "usage_day", 1, device: "A"),
            record(0, "usage_day", 1, device: "A"),        // 同一天重复，只计一次
            record(0, "accumulated_sound_pressure", 100, device: "A"),
            record(60, "accumulated_sound_pressure", 100, device: "A"),
            record(0, "accumulated_sound_pressure", 100, device: "A") // 同时间同值重复
        ]
        let devices = [
            UsageAnalytics.DeviceValue(id: "A", name: "WH-1000XM5"),
            UsageAnalytics.DeviceValue(id: "B", name: "WF-1000XM5")
        ]
        let snapshot = UsageAnalytics.buildSnapshot(records: values(records), devices: devices)

        XCTAssertEqual(snapshot.totalSessions, 3)
        XCTAssertEqual(snapshot.totalMinutes, 90, accuracy: 0.001)
        XCTAssertEqual(snapshot.totalActiveDays, 1) // 同一天使用两台耳机只计一天
        XCTAssertEqual(snapshot.activeDeviceCount, 2)
        XCTAssertEqual(snapshot.summaries.first?.id, "A")
        XCTAssertEqual(snapshot.summaries.first?.totalMinutes ?? 0, 75, accuracy: 0.001)
        XCTAssertEqual(snapshot.summaries.first?.sessionCount, 2)

        let duration = snapshot.metrics.first { $0.id == "duration" }
        XCTAssertEqual(duration?.recordCount, 3)
        XCTAssertEqual(duration?.totalValue ?? 0, 90, accuracy: 0.001)

        let pressure = snapshot.metrics.first { $0.id == "accumulated_sound_pressure" }
        XCTAssertEqual(pressure?.recordCount, 2)
        XCTAssertEqual(pressure?.totalValue ?? 0, 200, accuracy: 0.001)

        let usageDay = snapshot.metrics.first { $0.id == "usage_day" }
        XCTAssertEqual(usageDay?.recordCount, 1)
    }

    func testValueSnapshotMatchesRecordBasedSummaries() {
        let records = [
            record(0, "duration", 30, device: "A"),
            record(60, "duration", 45, device: "A"),
            record(0, "duration", 15, device: "B"),
            record(0, "accumulated_view_time", 60, device: "A"),
            record(0, "accumulated_view_time", 60, device: "A"),
            record(0, "accumulated_sound_pressure", 50, device: "B"),
            record(0, "usage_day", 1, device: "B")
        ]
        let archiveDevices = [
            ArchiveDevice(deviceID: "A", name: "WH-1000XM5"),
            ArchiveDevice(deviceID: "B", name: "WF-1000XM5")
        ]
        let old = UsageAnalytics.deviceSummaries(records: records, devices: archiveDevices)
        let new = UsageAnalytics.deviceSummaries(records: values(records),
                                                 devices: [UsageAnalytics.DeviceValue(id: "A", name: "WH-1000XM5"),
                                                           UsageAnalytics.DeviceValue(id: "B", name: "WF-1000XM5")])
        XCTAssertEqual(old.count, new.count)
        for (lhs, rhs) in zip(old, new) {
            XCTAssertEqual(lhs.id, rhs.id)
            XCTAssertEqual(lhs.name, rhs.name)
            XCTAssertEqual(lhs.totalMinutes, rhs.totalMinutes, accuracy: 0.001)
            XCTAssertEqual(lhs.sessionCount, rhs.sessionCount)
            XCTAssertEqual(lhs.activeDays, rhs.activeDays)
            XCTAssertEqual(lhs.pressureTotal, rhs.pressureTotal, accuracy: 0.001)
            XCTAssertEqual(lhs.pressurePoints, rhs.pressurePoints)
            XCTAssertEqual(lhs.viewMinutes, rhs.viewMinutes, accuracy: 0.001)
        }
    }

    func testOverallTotals() {
        let records = [
            record(0, "duration", 30, device: "A"),
            record(60, "duration", 45, device: "A"),
            record(0, "usage_day", 1, device: "A")
        ]
        let totals = UsageAnalytics.buildOverallTotals(
            records: values(records),
            devices: [UsageAnalytics.DeviceValue(id: "A", name: "WH-1000XM5")]
        )
        XCTAssertEqual(totals.sessionCount, 2)
        XCTAssertEqual(totals.totalMinutes, 75, accuracy: 0.001)
        XCTAssertEqual(totals.activeDays, 1)
        XCTAssertEqual(totals.lastUsed, base.addingTimeInterval(60 * 60))
    }
}
