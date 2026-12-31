import Foundation

/// 按自然日分配时长。跨午夜的会话在图表里分到两天，但使用次数仍然只计一次。
struct ListeningReport: Sendable {
    enum Range: String, CaseIterable, Sendable {
        case week = "7 天", month = "30 天", year = "12 个月"
        var count: Int {
            switch self { case .week: 7; case .month: 30; case .year: 12 }
        }
        var unit: Calendar.Component { self == .year ? .month : .day }
    }

    struct Bucket: Identifiable, Sendable {
        let id: Int
        let start: Date
        let minutes: Double
    }

    let range: Range
    let start: Date
    let lastDay: Date
    let points: [Bucket]
    let minutes: Double
    let previousMinutes: Double?
    let activeDays: Int
    let sessionCount: Int
    let recent: [UsageAnalytics.Session]

    var peak: Bucket? { points.max { $0.minutes < $1.minutes } }
    var average: Double { activeDays > 0 ? minutes / Double(activeDays) : 0 }

    static func dayBuckets(_ sessions: [UsageAnalytics.Session], calendar: Calendar = .current) -> [Date: Double] {
        var buckets = [Date: Double]()
        for session in sessions where session.minutes.isFinite && session.minutes > 0 {
            let end = session.start.addingTimeInterval(session.minutes * 60)
            var cursor = session.start
            // 异常时间戳不应导致无界循环。
            guard session.minutes <= 60 * 24 * 366 else { continue }
            while cursor < end {
                let day = calendar.startOfDay(for: cursor)
                guard let next = calendar.date(byAdding: .day, value: 1, to: day), next > cursor else { break }
                let stop = min(next, end)
                buckets[day, default: 0] += stop.timeIntervalSince(cursor) / 60
                cursor = stop
            }
        }
        return buckets
    }

    init(sessions: [UsageAnalytics.Session], range: Range, endingAt date: Date,
         deviceID: String? = nil, calendar: Calendar = .current) {
        self.range = range
        let endDay = calendar.startOfDay(for: date)
        lastDay = endDay
        let lastBucket = calendar.dateInterval(of: range.unit, for: endDay)?.start ?? endDay
        let first = calendar.date(byAdding: range.unit, value: 1 - range.count, to: lastBucket) ?? lastBucket
        start = first
        let stop = calendar.date(byAdding: .day, value: 1, to: endDay) ?? endDay
        let prior = calendar.date(byAdding: range.unit, value: -range.count, to: first) ?? first
        let filtered = sessions.filter { deviceID == nil || $0.deviceID == deviceID }
        let days = Self.dayBuckets(filtered, calendar: calendar)
        var counts: [Date: Double] = [:]
        var previous = 0.0
        var used = 0
        for (day, value) in days where day >= prior && day < stop {
            if day < first { previous += value; continue }
            used += 1
            let bucket = calendar.dateInterval(of: range.unit, for: day)?.start ?? day
            counts[bucket, default: 0] += value
        }
        points = (0..<range.count).compactMap { index in
            guard let day = calendar.date(byAdding: range.unit, value: index, to: first) else { return nil }
            return Bucket(id: index, start: day, minutes: counts[day, default: 0])
        }
        minutes = points.reduce(0) { $0 + $1.minutes }
        // 12 个月包含尚未结束的当月，避免拿它与完整年度作不对称比较。
        previousMinutes = range != .year && previous > 0 ? previous : nil
        activeDays = used
        let windows = filtered.filter { $0.start < stop && $0.start.addingTimeInterval($0.minutes * 60) > first }
        sessionCount = windows.count
        recent = Array(windows.sorted { $0.start > $1.start }.prefix(5))
    }
}
