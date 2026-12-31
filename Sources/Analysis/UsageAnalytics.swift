import Foundation

/// 使用数据聚合：把本地导入与云端同步的记录合并去重后，按设备、日、月、星期汇总。
/// 只读计算，不修改任何记录。
enum UsageAnalytics {
    struct Session: Identifiable, Hashable, Sendable {
        let id: String
        let deviceID: String
        let deviceName: String
        let start: Date
        let minutes: Double
    }

    struct DeviceSummary: Identifiable, Sendable {
        let id: String
        let name: String
        let totalMinutes: Double
        let sessionCount: Int
        let activeDays: Int
        let firstUsed: Date?
        let lastUsed: Date?
        let avgMinutes: Double
        let longestMinutes: Double
        /// 声音压力原始计数累计（非分贝值，仅用于相对比较）。
        let pressureTotal: Double
        let pressurePoints: Int
        /// 聆听快照累计，保留原始单位。
        let viewCount: Double
        let badgeCount: Int

        var avgText: String { sessionCount > 0 ? ArchiveFormat.minutes(avgMinutes) : "—" }
        var lastUsedText: String { lastUsed.map { ArchiveFormat.relativeDay($0) } ?? "暂无" }
    }

    struct DailyPoint: Identifiable, Sendable {
        let id: Date
        let minutes: Double
    }

    struct MonthlyPoint: Identifiable, Sendable {
        let id: Date
        let minutes: Double
    }

    struct WeekdayPoint: Identifiable, Sendable {
        let id: Int
        let label: String
        let minutes: Double
    }

    // MARK: - 会话

    /// 取 `duration` 记录为使用时段，按「设备 + 开始分钟 + 时长」去重，
    /// 避免同一批数据经本地 ZIP 与云端备份各导入一次后被重复计数。
    static func sessions(from records: [ArchiveRecord]) -> [Session] {
        sessions(fromValues: values(records))
    }

    private static func values(_ records: [ArchiveRecord]) -> [RecordValue] {
        records.map { RecordValue(timestamp: $0.timestamp, deviceID: $0.deviceID, deviceName: $0.deviceName,
                                  category: $0.category, metric: $0.metric, value: $0.value,
                                  payload: $0.metric.hasPrefix("accumulated_") ? $0.payloadJSON : nil) }
    }

    static func deviceSummaries(records: [ArchiveRecord], devices: [ArchiveDevice]) -> [DeviceSummary] {
        deviceSummaries(records: values(records), devices: devices.map { DeviceValue(id: $0.deviceID, name: $0.name) })
    }

    // MARK: - 趋势

    static func dailyMinutes(_ sessions: [Session], deviceID: String? = nil, days: Int = 30) -> [DailyPoint] {
        let calendar = Calendar.current
        let filtered = deviceID == nil ? sessions : sessions.filter { $0.deviceID == deviceID }
        let buckets = ListeningReport.dayBuckets(filtered, calendar: calendar)
        guard days > 0 else {
            return buckets.map { DailyPoint(id: $0.key, minutes: $0.value) }.sorted { $0.id < $1.id }
        }
        let today = calendar.startOfDay(for: .now)
        guard let cutoff = calendar.date(byAdding: .day, value: -(days - 1), to: today) else { return [] }
        return (0..<days).compactMap { offset in
            guard let day = calendar.date(byAdding: .day, value: offset, to: cutoff) else { return nil }
            return DailyPoint(id: day, minutes: buckets[day] ?? 0)
        }
    }

    static func monthlyMinutes(_ sessions: [Session], deviceID: String? = nil) -> [MonthlyPoint] {
        let calendar = Calendar.current
        let filtered = deviceID == nil ? sessions : sessions.filter { $0.deviceID == deviceID }
        var buckets: [Date: Double] = [:]
        for (date, minutes) in ListeningReport.dayBuckets(filtered, calendar: calendar) {
            if let start = calendar.dateInterval(of: .month, for: date)?.start {
                buckets[start, default: 0] += minutes
            }
        }
        return buckets.map { MonthlyPoint(id: $0.key, minutes: $0.value) }.sorted { $0.id < $1.id }
    }

    static func weekdayMinutes(_ sessions: [Session]) -> [WeekdayPoint] {
        let calendar = Calendar.current
        var buckets = [Double](repeating: 0, count: 7)
        for (date, minutes) in ListeningReport.dayBuckets(sessions, calendar: calendar) {
            let weekday = calendar.component(.weekday, from: date) // 1 = 周日
            let index = (weekday + 5) % 7 // 0 = 周一
            buckets[index] += minutes
        }
        let labels = ["周一", "周二", "周三", "周四", "周五", "周六", "周日"]
        return (0..<7).map { WeekdayPoint(id: $0, label: labels[$0], minutes: buckets[$0]) }
    }
}
