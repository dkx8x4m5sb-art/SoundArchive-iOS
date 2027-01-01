import SwiftUI
import Charts

struct ListeningReportView: View {
    let snapshot: UsageAnalytics.Snapshot
    var fixedDeviceID: String? = nil
    private var filterID: String? { fixedDeviceID ?? deviceID }
    @State private var range = ListeningReport.Range.week
    @State private var deviceID: String?
    @State private var offset = 0
    @State private var report: ListeningReport?

    private struct Selection: Hashable, Sendable {
        var device: String?
        var range: ListeningReport.Range
        var offset: Int
        var count: Int
        var last: Date?
        var total: Double
    }

    private var selection: Selection {
        Selection(device: filterID, range: range, offset: offset,
                  count: snapshot.sessions.count, last: snapshot.sessions.last?.start, total: snapshot.totalMinutes)
    }

    private var devices: [UsageAnalytics.DeviceSummary] { snapshot.summaries.filter { $0.sessionCount > 0 } }

    var body: some View {
        VStack(spacing: 14) {
            HStack {
                Text("使用时长").font(.headline)
                Spacer()
                if fixedDeviceID == nil, devices.count > 1 {
                    Menu {
                        Picker("设备", selection: $deviceID) {
                            Text("全部设备").tag(String?.none)
                            ForEach(devices) { item in Text(item.name).tag(Optional(item.id)) }
                        }
                    } label: {
                        HStack {
                            Text(devices.first { $0.id == deviceID }?.name ?? "全部设备")
                            Image(systemName: "chevron.down").font(.caption.bold())
                        }
                        .font(.subheadline).frame(minHeight: 40)
                    }
                }
            }
            Picker("时间范围", selection: $range) {
                ForEach(ListeningReport.Range.allCases, id: \.self) { Text($0.rawValue).tag($0) }
            }.pickerStyle(.segmented)

            if let report {
                HStack {
                    Button { offset -= 1 } label: {
                        Image(systemName: "chevron.left").frame(width: 44, height: 44)
                    }.accessibilityLabel("上一时段")
                        .disabled(report.start <= (devices.first { $0.id == filterID }?.firstUsed ?? snapshot.sessions.first?.start ?? report.start))
                    Spacer(minLength: 0)
                    Text("\(ArchiveFormat.day(report.start)) – \(endLabel(report))")
                        .font(.subheadline).lineLimit(1).minimumScaleFactor(0.75)
                    Spacer(minLength: 0)
                    Button { offset += 1 } label: {
                        Image(systemName: "chevron.right").frame(width: 44, height: 44)
                    }.disabled(offset >= 0).accessibilityLabel("下一时段")
                }.buttonStyle(.borderless)
                ListeningTrend(report: report)

                Divider()
                if !report.recent.isEmpty {
                    DisclosureGroup("最近的使用时段") {
                        ForEach(report.recent) { session in
                            VStack(alignment: .leading, spacing: 4) {
                                let model = snapshot.summaries.first { $0.id == session.deviceID }?.name ?? SonyModel.name(session.deviceName)
                                Text(model).font(.subheadline.weight(.medium))
                                LabeledContent(ArchiveFormat.dayTime(session.start), value: ArchiveFormat.minutes(session.minutes))
                                    .font(.footnote).foregroundStyle(.secondary)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.vertical, 5)
                        }
                    }.font(.subheadline).buttonStyle(.borderless)
                } else {
                    Text("没有使用时段").font(.subheadline).foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            } else {
                ProgressView().frame(height: 230)
            }
        }
        .buttonStyle(.borderless)
        .padding(18)
        .frostedCard(cornerRadius: 24)
        .onChange(of: range) { _, _ in offset = 0 }
        .onChange(of: deviceID) { _, _ in offset = 0 }
        .task(id: selection) {
            let filter = selection
            let items = snapshot.sessions
            let result = await Task.detached(priority: .userInitiated) {
                let calendar = Calendar.current
                // 截止到数据中最后的使用日期，不把旧备份误标为“本周”。
                let anchor = items.lazy.filter { filter.device == nil || $0.deviceID == filter.device }
                    .map { $0.start.addingTimeInterval(max(0, $0.minutes * 60 - 0.001)) }.max() ?? Date.now
                var end = calendar.date(byAdding: filter.range.unit, value: filter.range.count * filter.offset, to: anchor) ?? anchor
                if filter.range == .year && filter.offset < 0, let month = calendar.dateInterval(of: .month, for: end) {
                    end = month.end.addingTimeInterval(-1)
                }
                return ListeningReport(sessions: items, range: filter.range, endingAt: end, deviceID: filter.device)
            }.value
            if !Task.isCancelled { report = result }
        }
    }

    private func endLabel(_ report: ListeningReport) -> String {
        if Calendar.current.isDate(report.start, equalTo: report.lastDay, toGranularity: .year) {
            return ArchiveFormat.shortDay(report.lastDay)
        }
        return ArchiveFormat.day(report.lastDay)
    }
}

struct ListeningTrend: View {
    let report: ListeningReport
    @State private var selection: String?
    @Environment(\.dynamicTypeSize) private var typeSize

    private var point: ListeningReport.Bucket? {
        guard let raw = selection, let selection = Int(raw), report.points.indices.contains(selection) else { return nil }
        return report.points[selection]
    }
    private var ticks: [Int] {
        switch report.range {
        case .week: return Array(0...6)
        case .month: return [0, 7, 14, 21, 29]
        case .year: return [0, 3, 6, 9, 11]
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(ArchiveFormat.minutes(point?.minutes ?? report.minutes))
                .font(.largeTitle.bold().monospacedDigit())
                .fontDesign(.rounded)
                .lineLimit(1).minimumScaleFactor(0.6)
                .contentTransition(.numericText())
            HStack(spacing: 6) {
                Image(systemName: point == nil ? "calendar" : "chart.bar.fill")
                    .foregroundStyle(Color.accentColor)
                Text(caption).foregroundStyle(.secondary).lineLimit(1).minimumScaleFactor(0.75)
            }.font(.footnote)

            chart
                .onChange(of: report.start) { _, _ in selection = nil }
                .onChange(of: report.range) { _, _ in selection = nil }
            Divider()
            let layout = typeSize.isAccessibilitySize
                ? AnyLayout(VStackLayout(alignment: .leading, spacing: 14))
                : AnyLayout(HStackLayout(alignment: .top, spacing: 6))
            layout {
                statistic("活跃天数", "\(report.activeDays) 天")
                statistic("使用次数", "\(report.sessionCount) 次")
                statistic("活跃日均", ArchiveFormat.minutes(report.average))
            }
        }
    }

    private var chart: some View {
        Chart(report.points) { item in
            BarMark(x: .value("时段", String(item.id)), y: .value("时长", item.minutes), width: .ratio(0.68))
                .cornerRadius(report.range == .month ? 2 : 5)
                .foregroundStyle(Color.accentColor.opacity(point == nil || point?.id == item.id ? 1 : 0.22).gradient)
                .accessibilityLabel(longDate(item.start))
                .accessibilityValue(ArchiveFormat.minutes(item.minutes))
        }
        .chartXScale(domain: report.points.map { String($0.id) })
        .chartXAxis {
            AxisMarks(values: ticks.map { String($0) }) { value in
                AxisValueLabel(centered: false) {
                    if let raw = value.as(String.self), let index = Int(raw), report.points.indices.contains(index) {
                        Text(shortDate(report.points[index].start)).font(.caption2).fixedSize()
                    }
                }
            }
        }
        .chartYAxis {
            AxisMarks(position: .trailing, values: .automatic(desiredCount: 4)) { value in
                AxisGridLine(stroke: StrokeStyle(lineWidth: 0.5, dash: [3, 3]))
                AxisValueLabel {
                    if let minutes = value.as(Double.self) { Text(ArchiveFormat.compactMinutes(minutes)) }
                }
            }
        }
        .chartXSelection(value: $selection)
        .frame(height: 174)
        .accessibilityLabel("使用时长趋势")
    }

    private var caption: String {
        if let point { return longDate(point.start) }
        if let previous = report.previousMinutes {
            let diff = report.minutes - previous
            if abs(diff) < 1 { return "与前 \(report.range.rawValue) 基本持平" }
            return "较前 \(report.range.rawValue)\(diff > 0 ? "多" : "少") \(ArchiveFormat.minutes(abs(diff)))"
        }
        if let peak = report.peak, peak.minutes > 0 {
            return "\(longDate(peak.start)) 最多，使用 \(ArchiveFormat.minutes(peak.minutes))"
        }
        return "这段时间没有使用记录"
    }

    private func longDate(_ date: Date) -> String {
        report.range == .year ? ArchiveFormat.month(date) : ArchiveFormat.shortDay(date)
    }

    private func shortDate(_ date: Date) -> String {
        switch report.range {
        case .week: return "周" + String(ArchiveFormat.weekday(date).suffix(1))
        case .month: return "\(Calendar.current.component(.day, from: date))日"
        case .year: return "\(Calendar.current.component(.month, from: date))月"
        }
    }

    private func statistic(_ title: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.caption).foregroundStyle(.secondary)
            Text(value).font(.subheadline.bold().monospacedDigit()).lineLimit(1).minimumScaleFactor(0.7)
        }.frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityElement(children: .combine)
    }
}
