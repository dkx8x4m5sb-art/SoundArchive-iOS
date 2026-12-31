import Foundation

/// 统一的中文日期、时长与数量格式化。
/// 不依赖系统语言环境，避免出现 “Sep 23, 2025 at 00:13” 这类英文格式。
enum ArchiveFormat {
    private static let locale = Locale(identifier: "zh_CN")

    nonisolated(unsafe) private static let dayFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.dateFormat = "yyyy年M月d日"
        return formatter
    }()

    nonisolated(unsafe) private static let dayTimeFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.dateFormat = "yyyy年M月d日 HH:mm"
        return formatter
    }()

    nonisolated(unsafe) private static let shortDayFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.dateFormat = "M月d日"
        return formatter
    }()

    nonisolated(unsafe) private static let monthFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.dateFormat = "yyyy年M月"
        return formatter
    }()

    /// 2025年10月11日
    static func day(_ date: Date) -> String {
        dayFormatter.string(from: date)
    }

    /// 2025年10月11日 08:52
    static func dayTime(_ date: Date) -> String {
        dayTimeFormatter.string(from: date)
    }

    /// 10月11日
    static func shortDay(_ date: Date) -> String {
        shortDayFormatter.string(from: date)
    }

    /// 2025年10月
    static func month(_ date: Date) -> String {
        monthFormatter.string(from: date)
    }

    nonisolated(unsafe) private static let weekdayFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.dateFormat = "EEEE"
        return formatter
    }()

    /// 星期四
    static func weekday(_ date: Date) -> String {
        weekdayFormatter.string(from: date)
    }

    /// 今天 / 昨天 / 3 天前 / 2025年10月11日
    static func relativeDay(_ date: Date) -> String {
        let calendar = Calendar.current
        if calendar.isDateInToday(date) { return "今天" }
        if calendar.isDateInYesterday(date) { return "昨天" }
        if let days = calendar.dateComponents([.day], from: calendar.startOfDay(for: date), to: calendar.startOfDay(for: .now)).day,
           days > 0, days < 7 {
            return "\(days) 天前"
        }
        return day(date)
    }

    /// 把分钟数转成可读时长：451 小时 43 分 / 43 分钟 / 不到 1 分钟
    static func minutes(_ value: Double) -> String {
        guard value.isFinite, value > 0 else { return "0 分钟" }
        if value < 1 { return "不到 1 分钟" }
        let rounded = Int(value.rounded())
        let hours = rounded / 60
        let mins = rounded % 60
        if hours == 0 { return "\(mins) 分钟" }
        if mins == 0 { return "\(hours) 小时" }
        return "\(hours) 小时 \(mins) 分"
    }

    /// 图表轴用的短时长：451.7 小时 / 43 分钟
    static func compactMinutes(_ value: Double) -> String {
        guard value.isFinite, value > 0 else { return "0" }
        if value >= 60 { return String(format: "%.1f 小时", value / 60) }
        return String(format: "%.0f 分钟", value)
    }

    /// 小时数（保留一位小数）：451.7
    static func hoursValue(_ minutes: Double) -> Double {
        (minutes / 60 * 10).rounded() / 10
    }

    /// 千分位整数：1,234,567
    static func count(_ value: Double) -> String {
        guard value.isFinite else { return "0" }
        return value.formatted(.number.precision(.fractionLength(0)))
    }

    /// 大数缩写：12.39 亿 / 1234.5 万 / 1,234
    static func compact(_ value: Double) -> String {
        guard value.isFinite else { return "0" }
        let magnitude = Swift.abs(value)
        if magnitude >= 100_000_000 { return String(format: "%.2f 亿", value / 100_000_000) }
        if magnitude >= 10_000 { return String(format: "%.1f 万", value / 10_000) }
        return value.formatted(.number.precision(.fractionLength(0)))
    }

    /// 百分比：12.3%
    static func percent(_ ratio: Double) -> String {
        String(format: "%.1f%%", ratio * 100)
    }

    static var chineseLocale: Locale { locale }
}
