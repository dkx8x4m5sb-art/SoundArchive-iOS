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
        /// 聆听快照累计，按分钟换算。
        let viewMinutes: Double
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
        var seen = Set<String>()
        var result: [Session] = []
        for record in records where record.metric == "duration" && record.value > 0 && record.timestamp > .distantPast {
            let minuteKey = Int((record.timestamp.timeIntervalSince1970 / 60).rounded())
            let key = "\(record.deviceID)|\(minuteKey)|\(Int(record.value.rounded()))"
            guard seen.insert(key).inserted else { continue }
            result.append(Session(id: key, deviceID: record.deviceID,
                                  deviceName: record.deviceName,
                                  start: record.timestamp, minutes: record.value))
        }
        return result.sorted { $0.start < $1.start }
    }

    // MARK: - 设备汇总

    static func deviceSummaries(records: [ArchiveRecord], devices: [ArchiveDevice]) -> [DeviceSummary] {
        let valid = records.filter { $0.timestamp > .distantPast }
        let allSessions = sessions(from: valid)

        var names: [String: String] = [:]
        for device in devices { names[device.deviceID] = device.name }
        for record in valid where !record.deviceID.isEmpty && !record.deviceName.isEmpty {
            if names[record.deviceID] == nil { names[record.deviceID] = record.deviceName }
        }

        var deviceIDs = Set<String>()
        for session in allSessions { deviceIDs.insert(session.deviceID) }
        for record in valid where record.metric == "usage_day" { deviceIDs.insert(record.deviceID) }
        for record in valid where record.metric == "accumulated_sound_pressure" { deviceIDs.insert(record.deviceID) }
        for device in devices { deviceIDs.insert(device.deviceID) }
        deviceIDs.remove("")

        let groupedSessions = Dictionary(grouping: allSessions, by: \.deviceID)
        let usageDays = deduplicatedDays(valid)
        let badges = Dictionary(grouping: valid.filter { $0.category == "徽章" }, by: \.deviceID)

        let summaries: [DeviceSummary] = deviceIDs.map { id in
            let sessions = groupedSessions[id] ?? []
            let total = sessions.reduce(0) { $0 + $1.minutes }
            let days = usageDays[id]?.count ?? 0
            let sessionDays = Set(sessions.map { Calendar.current.startOfDay(for: $0.start) }).count
            let pressure = deduplicatedSum(valid, metric: "accumulated_sound_pressure", deviceID: id)
            let viewTime = deduplicatedSum(valid, metric: "accumulated_view_time", deviceID: id)
            let name = names[id].flatMap { $0.isEmpty ? nil : $0 } ?? "未知设备"
            return DeviceSummary(
                id: id,
                name: name,
                totalMinutes: total,
                sessionCount: sessions.count,
                activeDays: max(days, sessionDays),
                firstUsed: sessions.first?.start,
                lastUsed: sessions.last?.start,
                avgMinutes: sessions.isEmpty ? 0 : total / Double(sessions.count),
                longestMinutes: sessions.map(\.minutes).max() ?? 0,
                pressureTotal: pressure.total,
                pressurePoints: pressure.count,
                viewMinutes: viewTime.total,
                badgeCount: badges[id]?.count ?? 0
            )
        }
        return summaries.sorted {
            if $0.totalMinutes != $1.totalMinutes { return $0.totalMinutes > $1.totalMinutes }
            return $0.name < $1.name
        }
    }

    /// 每日使用记录（`usage_day`），按设备 + 日期去重。
    private static func deduplicatedDays(_ records: [ArchiveRecord]) -> [String: Set<Date>] {
        var result: [String: Set<Date>] = [:]
        for record in records where record.metric == "usage_day" {
            let day = Calendar.current.startOfDay(for: record.timestamp)
            result[record.deviceID, default: []].insert(day)
        }
        return result
    }

    /// 累计型指标（声音压力、聆听快照）跨来源去重求和。
    private static func deduplicatedSum(_ records: [ArchiveRecord], metric: String, deviceID: String) -> (total: Double, count: Int) {
        var seen = Set<String>()
        var total = 0.0
        var count = 0
        for record in records where record.metric == metric && record.deviceID == deviceID && record.value > 0 {
            let key = "\(Int(record.timestamp.timeIntervalSince1970))|\(Int(record.value.rounded()))"
            guard seen.insert(key).inserted else { continue }
            total += record.value
            count += 1
        }
        return (total, count)
    }

    // MARK: - 趋势

    static func dailyMinutes(_ sessions: [Session], deviceID: String? = nil, days: Int = 30) -> [DailyPoint] {
        let calendar = Calendar.current
        let filtered = deviceID == nil ? sessions : sessions.filter { $0.deviceID == deviceID }
        var buckets: [Date: Double] = [:]
        for session in filtered {
            buckets[calendar.startOfDay(for: session.start), default: 0] += session.minutes
        }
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
        for session in filtered {
            if let start = calendar.dateInterval(of: .month, for: session.start)?.start {
                buckets[start, default: 0] += session.minutes
            }
        }
        return buckets.map { MonthlyPoint(id: $0.key, minutes: $0.value) }.sorted { $0.id < $1.id }
    }

    static func weekdayMinutes(_ sessions: [Session]) -> [WeekdayPoint] {
        let calendar = Calendar.current
        var buckets = [Double](repeating: 0, count: 7)
        for session in sessions {
            let weekday = calendar.component(.weekday, from: session.start) // 1 = 周日
            let index = (weekday + 5) % 7 // 0 = 周一
            buckets[index] += session.minutes
        }
        let labels = ["周一", "周二", "周三", "周四", "周五", "周六", "周日"]
        return (0..<7).map { WeekdayPoint(id: $0, label: labels[$0], minutes: buckets[$0]) }
    }
}
