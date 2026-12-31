import XCTest
@testable import SoundArchive

final class ListeningReportTests: XCTestCase {
    private var calendar: Calendar {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(secondsFromGMT: 0)!
        return cal
    }

    private func date(_ month: Int, _ day: Int, _ hour: Int = 0, _ minute: Int = 0) -> Date {
        calendar.date(from: DateComponents(year: 2025, month: month, day: day, hour: hour, minute: minute))!
    }

    private func item(_ name: String, _ start: Date, _ minutes: Double) -> UsageAnalytics.Session {
        UsageAnalytics.Session(id: UUID().uuidString, deviceID: name, deviceName: name, start: start, minutes: minutes)
    }

    func testSessionCrossesMidnightAndMonth() {
        let records = [item("A", date(1, 31, 23, 40), 50)]
        let week = ListeningReport(sessions: records, range: .week, endingAt: date(2, 1), calendar: calendar)
        XCTAssertEqual(week.sessionCount, 1)
        XCTAssertEqual(week.activeDays, 2)
        XCTAssertEqual(week.minutes, 50)
        XCTAssertEqual(week.average, 25)
        XCTAssertEqual(week.points.map(\.minutes), [0, 0, 0, 0, 0, 20, 30])
        let year = ListeningReport(sessions: records, range: .year, endingAt: date(2, 1), calendar: calendar)
        XCTAssertEqual(year.points.count, 12)
        XCTAssertEqual(year.points[10].minutes, 20)
        XCTAssertEqual(year.points[11].minutes, 30)
        XCTAssertNil(year.previousMinutes)
    }

    func testComparisonPeriodAndPerDeviceData() {
        let records = [
            item("A", date(2, 1), 90), item("A", date(2, 8), 20),
            item("B", date(2, 8), 50), item("B", date(2, 15), 60)
        ]
        let all = ListeningReport(sessions: records, range: .week, endingAt: date(2, 14), calendar: calendar)
        XCTAssertEqual(all.minutes, 70)
        XCTAssertEqual(all.activeDays, 1)
        XCTAssertEqual(all.sessionCount, 2)
        XCTAssertEqual(all.previousMinutes, 90)
        let b = ListeningReport(sessions: records, range: .week, endingAt: date(2, 14), deviceID: "B", calendar: calendar)
        XCTAssertEqual(b.minutes, 50)
        XCTAssertNil(b.previousMinutes)
        XCTAssertEqual(b.peak?.id, 0)
    }

    func testEmptyRangeAndDST() throws {
        let empty = ListeningReport(sessions: [], range: .month, endingAt: date(2, 1), calendar: calendar)
        XCTAssertEqual(empty.points.count, 30)
        XCTAssertEqual(empty.minutes, 0)
        XCTAssertEqual(empty.average, 0)
        var local = calendar
        local.timeZone = try XCTUnwrap(TimeZone(identifier: "America/Los_Angeles"))
        let start = try XCTUnwrap(local.date(from: DateComponents(year: 2025, month: 3, day: 9)))
        let days = ListeningReport.dayBuckets([item("A", start, 24 * 60)], calendar: local)
        XCTAssertEqual(days.count, 2)
        XCTAssertEqual(days[start], 23 * 60)
    }
}
