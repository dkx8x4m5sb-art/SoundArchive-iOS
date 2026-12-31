import Foundation

/// 基于纯值类型的统计快照。把 SwiftData 记录复制成 `RecordValue` 后，可在后台线程一次性
/// 汇总出首页与「使用数据」页需要的全部结果，避免在视图 body 里反复遍历数万条记录。
extension UsageAnalytics {
    struct RecordValue: Sendable, Hashable {
        let timestamp: Date
        let deviceID: String
        let deviceName: String
        let category: String
        let metric: String
        let value: Double
    }

    struct DeviceValue: Sendable, Hashable {
        let id: String
        let name: String
    }

    enum MetricKind: Sendable {
        case minutes
        case pressure
        case days
    }

    struct MetricSnapshot: Identifiable, Sendable {
        let id: String
        let title: String
        let symbol: String
        let kind: MetricKind
        let records: [RecordValue]
        /// 累计值：时长类为分钟，压力为原始计数，day 类为天数。
        let totalValue: Double
        let recordCount: Int

        var latestDate: Date? { records.last?.timestamp }

        var subtitle: String {
            switch id {
            case "duration": return "共 \(recordCount) 次使用时段"
            case "accumulated_view_time": return "\(recordCount) 条聆听快照，按分钟换算"
            case "accumulated_sound_pressure": return "\(recordCount) 条快照，原始计数"
            case "usage_day": return "有使用记录的日期"
            case "asc_duration": return "\(recordCount) 次记录"
            default: return "\(recordCount) 条记录"
            }
        }

        var headline: String {
            switch kind {
            case .minutes: return ArchiveFormat.minutes(totalValue)
            case .pressure: return ArchiveFormat.compact(totalValue) + " 原始计数"
            case .days: return "\(recordCount) 天"
            }
        }

        var detail: String {
            switch id {
            case "duration":
                let avg = recordCount > 0 ? totalValue / Double(recordCount) : 0
                return "平均每次 \(ArchiveFormat.minutes(avg))"
            case "accumulated_view_time": return "来自 Safe Listening 聆听快照"
            case "accumulated_sound_pressure": return "非分贝值，仅用于相对比较"
            case "usage_day": return "按设备与日期去重"
            case "asc_duration": return "按分钟换算"
            default: return ""
            }
        }

        func format(_ value: Double) -> String {
            switch kind {
            case .minutes: return ArchiveFormat.minutes(value)
            case .pressure: return ArchiveFormat.compact(value) + " 原始计数"
            case .days: return "\(Int(value)) 天"
            }
        }

        func axisLabel(_ value: Double) -> String {
            switch kind {
            case .minutes:
                if value >= 60 { return "\(Int((value / 60).rounded())) 时" }
                return "\(Int(value)) 分"
            case .pressure:
                return ArchiveFormat.compact(value)
            case .days:
                return "\(Int(value)) 天"
            }
        }
    }

    /// 首页使用数据摘要（只统计时长、次数、天数与最近使用）。
    struct OverallTotals: Sendable {
        let totalMinutes: Double
        let sessionCount: Int
        let activeDays: Int
        let lastUsed: Date?
    }

    struct Snapshot: Sendable {
        let totalMinutes: Double
        let totalSessions: Int
        let totalActiveDays: Int
        let activeDeviceCount: Int
        let sessions: [Session]
        let summaries: [DeviceSummary]
        let metrics: [MetricSnapshot]
        let daily30: [DailyPoint]
        let monthly: [MonthlyPoint]
        let weekday: [WeekdayPoint]
    }

    // MARK: - 值类型会话

    static func sessions(fromValues records: [RecordValue]) -> [Session] {
        var seen = Set<String>()
        var result: [Session] = []
        for record in records where record.metric == "duration" && record.value > 0 && record.value <= 60 * 24 * 366 && record.timestamp > .distantPast {
            let minuteKey = Int((record.timestamp.timeIntervalSince1970 / 60).rounded())
            let key = "\(record.deviceID)|\(minuteKey)|\(Int(record.value.rounded()))"
            guard seen.insert(key).inserted else { continue }
            result.append(Session(id: key, deviceID: record.deviceID,
                                  deviceName: record.deviceName,
                                  start: record.timestamp, minutes: record.value))
        }
        return result.sorted { $0.start < $1.start }
    }

    // MARK: - 设备汇总（值类型，单次遍历）

    static func deviceSummaries(records: [RecordValue], devices: [DeviceValue]) -> [DeviceSummary] {
        let valid = records.filter { $0.timestamp > .distantPast }
        let allSessions = sessions(fromValues: valid)

        var names: [String: String] = [:]
        for device in devices { names[device.id] = device.name }
        for record in valid where !record.deviceID.isEmpty && !record.deviceName.isEmpty {
            if names[record.deviceID] == nil { names[record.deviceID] = record.deviceName }
        }

        var deviceIDs = Set(devices.map(\.id))
        for session in allSessions { deviceIDs.insert(session.deviceID) }

        var daysByDevice: [String: Set<Date>] = [:]
        var badges: [String: Int] = [:]
        var pressureSeen: [String: Set<String>] = [:]
        var pressureTotal: [String: Double] = [:]
        var pressureCount: [String: Int] = [:]
        var viewSeen: [String: Set<String>] = [:]
        var viewTotal: [String: Double] = [:]
        var viewCount: [String: Int] = [:]
        let calendar = Calendar.current

        for record in valid {
            let id = record.deviceID
            if !id.isEmpty {
                switch record.metric {
                case "usage_day":
                    deviceIDs.insert(id)
                    daysByDevice[id, default: []].insert(calendar.startOfDay(for: record.timestamp))
                case "accumulated_sound_pressure":
                    deviceIDs.insert(id)
                    if record.value > 0 {
                        let key = "\(Int(record.timestamp.timeIntervalSince1970))|\(Int(record.value.rounded()))"
                        if pressureSeen[id, default: []].insert(key).inserted {
                            pressureTotal[id, default: 0] += record.value
                            pressureCount[id, default: 0] += 1
                        }
                    }
                case "accumulated_view_time":
                    deviceIDs.insert(id)
                    if record.value > 0 {
                        let key = "\(Int(record.timestamp.timeIntervalSince1970))|\(Int(record.value.rounded()))"
                        if viewSeen[id, default: []].insert(key).inserted {
                            viewTotal[id, default: 0] += record.value
                            viewCount[id, default: 0] += 1
                        }
                    }
                default:
                    break
                }
            }
            if record.category == "徽章" { badges[id, default: 0] += 1 }
        }
        deviceIDs.remove("")

        let groupedSessions = Dictionary(grouping: allSessions, by: \.deviceID)
        let summaries: [DeviceSummary] = deviceIDs.map { id in
            let deviceSessions = groupedSessions[id] ?? []
            let total = deviceSessions.reduce(0) { $0 + $1.minutes }
            let usageDays = (daysByDevice[id] ?? []).union(ListeningReport.dayBuckets(deviceSessions).keys)
            let name = names[id].flatMap { $0.isEmpty ? nil : $0 } ?? "未知设备"
            return DeviceSummary(
                id: id,
                name: SonyModel.name(name),
                totalMinutes: total,
                sessionCount: deviceSessions.count,
                activeDays: usageDays.count,
                firstUsed: deviceSessions.first?.start,
                lastUsed: deviceSessions.last?.start,
                avgMinutes: deviceSessions.isEmpty ? 0 : total / Double(deviceSessions.count),
                longestMinutes: deviceSessions.map(\.minutes).max() ?? 0,
                pressureTotal: pressureTotal[id] ?? 0,
                pressurePoints: pressureCount[id] ?? 0,
                viewMinutes: viewTotal[id] ?? 0,
                badgeCount: badges[id] ?? 0
            )
        }
        return summaries.sorted {
            if $0.totalMinutes != $1.totalMinutes { return $0.totalMinutes > $1.totalMinutes }
            return $0.name < $1.name
        }
    }

    // MARK: - 指标快照

    static func metricSnapshots(from records: [RecordValue]) -> [MetricSnapshot] {
        var duration: [RecordValue] = []; var durationSeen = Set<String>()
        var view: [RecordValue] = []; var viewSeen = Set<String>()
        var pressure: [RecordValue] = []; var pressureSeen = Set<String>()
        var days: [RecordValue] = []; var daySeen = Set<String>()
        var asc: [RecordValue] = []; var ascSeen = Set<String>()
        let calendar = Calendar.current

        for record in records where record.timestamp > .distantPast {
            switch record.metric {
            case "duration":
                let key = "\(record.deviceID)|\(Int((record.timestamp.timeIntervalSince1970 / 60).rounded()))|\(Int(record.value.rounded()))"
                if durationSeen.insert(key).inserted { duration.append(record) }
            case "accumulated_view_time":
                let key = "\(record.deviceID)|\(Int(record.timestamp.timeIntervalSince1970))|\(Int(record.value.rounded()))"
                if viewSeen.insert(key).inserted { view.append(record) }
            case "accumulated_sound_pressure":
                let key = "\(record.deviceID)|\(Int(record.timestamp.timeIntervalSince1970))|\(Int(record.value.rounded()))"
                if pressureSeen.insert(key).inserted { pressure.append(record) }
            case "usage_day":
                let key = "\(record.deviceID)|\(Int(calendar.startOfDay(for: record.timestamp).timeIntervalSince1970))"
                if daySeen.insert(key).inserted { days.append(record) }
            case "asc_duration":
                let key = "\(record.deviceID)|\(Int(record.timestamp.timeIntervalSince1970))|\(Int(record.value.rounded()))"
                if ascSeen.insert(key).inserted { asc.append(record) }
            default:
                break
            }
        }

        func sorted(_ list: [RecordValue]) -> [RecordValue] { list.sorted { $0.timestamp < $1.timestamp } }
        var result: [MetricSnapshot] = []
        if !duration.isEmpty {
            let list = sorted(duration)
            result.append(MetricSnapshot(id: "duration", title: "使用时长", symbol: "clock", kind: .minutes,
                                         records: list, totalValue: list.reduce(0) { $0 + $1.value }, recordCount: list.count))
        }
        if !view.isEmpty {
            let list = sorted(view)
            result.append(MetricSnapshot(id: "accumulated_view_time", title: "累计聆听时长", symbol: "headphones", kind: .minutes,
                                         records: list, totalValue: list.reduce(0) { $0 + $1.value }, recordCount: list.count))
        }
        if !pressure.isEmpty {
            let list = sorted(pressure)
            result.append(MetricSnapshot(id: "accumulated_sound_pressure", title: "声音压力", symbol: "waveform", kind: .pressure,
                                         records: list, totalValue: list.reduce(0) { $0 + $1.value }, recordCount: list.count))
        }
        if !days.isEmpty {
            let list = sorted(days)
            result.append(MetricSnapshot(id: "usage_day", title: "每日使用记录", symbol: "calendar", kind: .days,
                                         records: list, totalValue: Double(list.count), recordCount: list.count))
        }
        if !asc.isEmpty {
            let list = sorted(asc)
            result.append(MetricSnapshot(id: "asc_duration", title: "自适应声音控制", symbol: "waveform.path", kind: .minutes,
                                         records: list, totalValue: list.reduce(0) { $0 + $1.value }, recordCount: list.count))
        }
        return result
    }

    // 跨设备按自然日去重，包含只有使用日标记、没有时段的日期。
    static func activeDayCount(_ records: [RecordValue], _ sessions: [Session]) -> Int {
        let calendar = Calendar.current
        var days = Set(ListeningReport.dayBuckets(sessions).keys)
        for item in records where item.metric == "usage_day" && item.timestamp > .distantPast {
            days.insert(calendar.startOfDay(for: item.timestamp))
        }
        return days.count
    }

    // MARK: - 快照构建

    static func buildSnapshot(records: [RecordValue], devices: [DeviceValue]) -> Snapshot {
        let valid = records.filter { $0.timestamp > .distantPast }
        let allSessions = sessions(fromValues: valid)
        let summaries = deviceSummaries(records: valid, devices: devices)
        return Snapshot(
            totalMinutes: allSessions.reduce(0) { $0 + $1.minutes },
            totalSessions: allSessions.count,
            totalActiveDays: activeDayCount(valid, allSessions),
            activeDeviceCount: summaries.filter { $0.sessionCount > 0 || $0.activeDays > 0 }.count,
            sessions: allSessions,
            summaries: summaries,
            metrics: metricSnapshots(from: valid),
            daily30: dailyMinutes(allSessions, days: 30),
            monthly: monthlyMinutes(allSessions),
            weekday: weekdayMinutes(allSessions)
        )
    }

    static func buildOverallTotals(records: [RecordValue], devices: [DeviceValue]) -> OverallTotals {
        let valid = records.filter { $0.timestamp > .distantPast }
        let allSessions = sessions(fromValues: valid)
        return OverallTotals(
            totalMinutes: allSessions.reduce(0) { $0 + $1.minutes },
            sessionCount: allSessions.count,
            activeDays: activeDayCount(valid, allSessions),
            lastUsed: allSessions.last?.start
        )
    }
}
