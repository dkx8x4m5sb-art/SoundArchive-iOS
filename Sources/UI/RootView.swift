import SwiftUI
import SwiftData
import Charts
import UniformTypeIdentifiers

private struct MetricSummary: Identifiable {
    enum Kind {
        case minutes
        case pressure
        case days
    }

    let id: String
    let title: String
    let subtitle: String
    let symbol: String
    /// 已按「设备 + 时间 + 数值」去重，避免本地与云端各导入一次造成重复。
    let records: [ArchiveRecord]
    let headline: String
    let detail: String
    let kind: Kind

    var latestDate: Date? { records.map(\.timestamp).max() }

    func format(_ value: Double) -> String {
        switch kind {
        case .minutes:
            return ArchiveFormat.minutes(value)
        case .pressure:
            return ArchiveFormat.compact(value) + " 原始计数"
        case .days:
            return "\(Int(value)) 天"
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

struct RootView: View {
    @Environment(\.modelContext) private var context
    @Query(sort: \ArchiveRecord.timestamp, order: .reverse) private var records: [ArchiveRecord]
    @Query(sort: \ImportSession.importedAt, order: .reverse) private var sessions: [ImportSession]
    @Query(sort: \ArchiveDevice.name) private var devices: [ArchiveDevice]
    @State private var showImporter = false
    @State private var isImporting = false
    @State private var alertMessage: String?
    @State private var selectedTab = 0
    @State private var showExporter = false
    @State private var exportDocument = ArchiveExportDocument(data: Data())

    private var validRecords: [ArchiveRecord] { records.filter { $0.timestamp > .distantPast } }
    private var summaries: [UsageAnalytics.DeviceSummary] {
        UsageAnalytics.deviceSummaries(records: validRecords, devices: devices)
    }
    private var sessionsList: [UsageAnalytics.Session] {
        UsageAnalytics.sessions(from: validRecords)
    }
    private var totalMinutes: Double { sessionsList.reduce(0) { $0 + $1.minutes } }
    private var totalSessions: Int { sessionsList.count }
    private var totalActiveDays: Int { summaries.reduce(0) { $0 + $1.activeDays } }
    private var activeDeviceCount: Int { summaries.filter { $0.sessionCount > 0 || $0.activeDays > 0 }.count }

    var body: some View {
        TabView(selection: $selectedTab) {
            overview.tabItem { Label("总览", systemImage: "square.grid.2x2") }.tag(0)
            metricLibrary.tabItem { Label("指标", systemImage: "chart.xyaxis.line") }.tag(1)
            analytics.tabItem { Label("统计", systemImage: "chart.bar.xaxis") }.tag(2)
            deviceLibrary.tabItem { Label("设备", systemImage: "headphones") }.tag(3)
            dataCenter.tabItem { Label("数据中心", systemImage: "externaldrive") }.tag(4)
        }
        .tint(.primary)
        .task { await runAutomationIfNeeded() }
        .sheet(isPresented: $showImporter) {
            // 用 UIDocumentPickerViewController + asCopy 取代 .fileImporter：
            // 后者不暴露 asCopy，无法让系统先把 iCloud 文件物化并复制进沙盒。
            DocumentPicker(
                contentTypes: [.zip, .data],
                onPick: { url in
                    showImporter = false
                    Task { await performImport(url) }
                },
                onCancel: { showImporter = false }
            )
            .ignoresSafeArea()
        }
        .fileExporter(isPresented: $showExporter, document: exportDocument, contentType: .json,
                      defaultFilename: "SoundArchive-Backup") { result in
            switch result {
            case .success(let url): alertMessage = "档案已导出：\(url.lastPathComponent)"
            case .failure(let error): alertMessage = "导出失败：\(error.localizedDescription)"
            }
        }
        .alert("Sound Archive", isPresented: Binding(get: { alertMessage != nil }, set: { if !$0 { alertMessage = nil } })) {
            Button("确定", role: .cancel) { alertMessage = nil }
        } message: { Text(alertMessage ?? "") }
    }

    // MARK: - 总览

    private var overview: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 22) {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("SOUND ARCHIVE").font(.caption.weight(.bold)).tracking(2.2).foregroundStyle(.secondary)
                        Text("耳机数据档案").font(.largeTitle.bold())
                        Text("本地保存、追踪与分析").font(.subheadline).foregroundStyle(.secondary)
                    }.padding(.top, 8)

                    heroCard

                    VStack(alignment: .leading, spacing: 12) {
                        sectionHeading("各设备使用情况", subtitle: "按累计使用时长排序，点进设备查看明细")
                        if summaries.isEmpty {
                            emptyPanel("尚无使用数据", detail: "导入 Sound Connect 数据包或同步云端备份后显示。", symbol: "headphones")
                        } else {
                            ForEach(summaries) { summary in
                                NavigationLink {
                                    DeviceDetailView(deviceID: summary.id, title: summary.name,
                                                     profile: devices.first { $0.deviceID == summary.id },
                                                     records: validRecords.filter { $0.deviceID == summary.id })
                                } label: {
                                    DeviceSummaryRow(summary: summary, maxMinutes: summaries.first?.totalMinutes ?? 0)
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }

                    VStack(alignment: .leading, spacing: 12) {
                        sectionHeading("数据指标", subtitle: "每项指标都可单独查看时间线")
                        if metrics.isEmpty {
                            emptyPanel("尚无指标数据", detail: "导入数据包后，这里会显示可分析的指标。", symbol: "chart.xyaxis.line")
                        } else {
                            ForEach(metrics) { metric in
                                NavigationLink { MetricTimelineView(metric: metric) } label: { MetricRow(metric: metric) }
                                    .buttonStyle(.plain)
                            }
                        }
                    }

                    VStack(alignment: .leading, spacing: 12) {
                        sectionHeading("最近导入", subtitle: "本机导入历史")
                        if let latest = sessions.first {
                            HStack(spacing: 12) {
                                Image(systemName: "checkmark.circle.fill").font(.title2).foregroundStyle(.secondary)
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(latest.sourceName).font(.subheadline.weight(.semibold)).lineLimit(1)
                                    Text("新增 \(latest.recordCount) 条 · 重复 \(latest.duplicateCount) 条").font(.caption).foregroundStyle(.secondary)
                                }
                                Spacer(minLength: 0)
                                Text(ArchiveFormat.relativeDay(latest.importedAt)).font(.caption2).foregroundStyle(.secondary)
                            }
                            .padding(15)
                            .frostedCard(cornerRadius: 18)
                        } else {
                            emptyPanel("还没有导入记录", detail: "导入官方 App 导出的 ZIP 文件开始建立档案。", symbol: "tray")
                        }
                    }
                }.padding(.horizontal, 18).padding(.bottom, 28)
            }
            .background(Color(uiColor: .systemGroupedBackground))
            .navigationTitle("总览").navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .topBarTrailing) { Button { showImporter = true } label: { Image(systemName: "plus") } } }
        }
    }

    private var heroCard: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("累计使用时长").font(.caption).foregroundStyle(.secondary)
            Text(ArchiveFormat.minutes(totalMinutes))
                .font(.system(size: 34, weight: .semibold, design: .rounded))
                .contentTransition(.numericText())
                .lineLimit(1)
                .minimumScaleFactor(0.6)
            HStack(spacing: 0) {
                heroStat("使用次数", value: "\(totalSessions) 次")
                Divider().frame(height: 28)
                heroStat("使用天数", value: "\(totalActiveDays) 天")
                Divider().frame(height: 28)
                heroStat("活跃设备", value: "\(activeDeviceCount) 台")
            }
            if let last = sessionsList.last?.start {
                Text("最近一次使用：\(ArchiveFormat.dayTime(last))")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .padding(18)
        .frame(maxWidth: .infinity, alignment: .leading)
        .frostedCard(cornerRadius: 22)
    }

    private func heroStat(_ title: String, value: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(value).font(.subheadline.weight(.semibold)).monospacedDigit().lineLimit(1).minimumScaleFactor(0.7)
            Text(title).font(.caption2).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 4)
    }

    // MARK: - 指标

    private var metricLibrary: some View {
        NavigationStack {
            List {
                Section {
                    NavigationLink { AllRecordsView(records: validRecords) } label: {
                        Label("浏览全部原始记录", systemImage: "list.bullet.rectangle")
                    }
                }
                Section { Text("使用时长来自每次佩戴的起止时间；每日使用为 Sound Connect 记录的使用天数；声音压力与聆听快照为原始计数，跨本地与云端来源已按设备、时间、数值去重。")
                    .font(.footnote).foregroundStyle(.secondary) }
                Section("可用指标") {
                    ForEach(metrics) { metric in
                        NavigationLink { MetricTimelineView(metric: metric) } label: { MetricRow(metric: metric) }
                    }
                }
                if metrics.isEmpty { ContentUnavailableView("暂无指标", systemImage: "chart.xyaxis.line", description: Text("导入数据后自动识别指标。")) }
            }.navigationTitle("指标分析")
        }
    }

    private var metrics: [MetricSummary] {
        var result: [MetricSummary] = []

        let durationRecords = deduplicate(validRecords, metric: "duration")
        if !durationRecords.isEmpty {
            let total = durationRecords.reduce(0) { $0 + $1.value }
            let count = durationRecords.count
            let avg = count > 0 ? total / Double(count) : 0
            result.append(MetricSummary(id: "duration", title: "使用时长",
                                        subtitle: "共 \(count) 次使用时段", symbol: "clock",
                                        records: durationRecords,
                                        headline: ArchiveFormat.minutes(total),
                                        detail: "平均每次 \(ArchiveFormat.minutes(avg))",
                                        kind: .minutes))
        }

        let viewRecords = deduplicate(validRecords, metric: "accumulated_view_time")
        if !viewRecords.isEmpty {
            let total = viewRecords.reduce(0) { $0 + $1.value }
            result.append(MetricSummary(id: "accumulated_view_time", title: "累计聆听时长",
                                        subtitle: "\(viewRecords.count) 条聆听快照，按分钟换算", symbol: "headphones",
                                        records: viewRecords,
                                        headline: ArchiveFormat.minutes(total),
                                        detail: "来自 Safe Listening 聆听快照",
                                        kind: .minutes))
        }

        let pressureRecords = deduplicate(validRecords, metric: "accumulated_sound_pressure")
        if !pressureRecords.isEmpty {
            let total = pressureRecords.reduce(0) { $0 + $1.value }
            result.append(MetricSummary(id: "accumulated_sound_pressure", title: "声音压力",
                                        subtitle: "\(pressureRecords.count) 条快照，原始计数", symbol: "waveform",
                                        records: pressureRecords,
                                        headline: ArchiveFormat.compact(total) + " 原始计数",
                                        detail: "非分贝值，仅用于相对比较",
                                        kind: .pressure))
        }

        let dayRecords = deduplicate(validRecords, metric: "usage_day")
        if !dayRecords.isEmpty {
            result.append(MetricSummary(id: "usage_day", title: "每日使用记录",
                                        subtitle: "有使用记录的日期", symbol: "calendar",
                                        records: dayRecords,
                                        headline: "\(dayRecords.count) 天",
                                        detail: "按设备与日期去重",
                                        kind: .days))
        }

        let ascRecords = deduplicate(validRecords, metric: "asc_duration")
        if !ascRecords.isEmpty {
            let total = ascRecords.reduce(0) { $0 + $1.value }
            result.append(MetricSummary(id: "asc_duration", title: "自适应声音控制",
                                        subtitle: "\(ascRecords.count) 次记录", symbol: "waveform.path",
                                        records: ascRecords,
                                        headline: ArchiveFormat.minutes(total),
                                        detail: "按分钟换算",
                                        kind: .minutes))
        }
        return result
    }

    private func deduplicate(_ records: [ArchiveRecord], metric: String) -> [ArchiveRecord] {
        var seen = Set<String>()
        var result: [ArchiveRecord] = []
        for record in records where record.metric == metric {
            let key: String
            switch metric {
            case "duration":
                key = "\(record.deviceID)|\(Int((record.timestamp.timeIntervalSince1970 / 60).rounded()))|\(Int(record.value.rounded()))"
            case "usage_day":
                key = "\(record.deviceID)|\(Int(Calendar.current.startOfDay(for: record.timestamp).timeIntervalSince1970))"
            default:
                key = "\(record.deviceID)|\(Int(record.timestamp.timeIntervalSince1970))|\(Int(record.value.rounded()))"
            }
            if seen.insert(key).inserted { result.append(record) }
        }
        return result.sorted { $0.timestamp < $1.timestamp }
    }

    // MARK: - 统计

    private var analytics: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 22) {
                    VStack(alignment: .leading, spacing: 5) {
                        Text("使用统计").font(.largeTitle.bold())
                        Text("基于已导入的本地记录，不会上传数据").font(.subheadline).foregroundStyle(.secondary)
                    }
                    LazyVGrid(columns: [.init(.flexible()), .init(.flexible())], spacing: 12) {
                        summaryTile("累计使用", value: ArchiveFormat.minutes(totalMinutes), symbol: "clock")
                        summaryTile("使用次数", value: "\(totalSessions) 次", symbol: "repeat")
                        summaryTile("使用天数", value: "\(totalActiveDays) 天", symbol: "calendar")
                        summaryTile("活跃设备", value: "\(activeDeviceCount) 台", symbol: "headphones")
                    }

                    VStack(alignment: .leading, spacing: 12) {
                        Text("设备使用排行").font(.headline)
                        if summaries.isEmpty {
                            emptyPanel("暂无使用数据", detail: "导入使用记录后显示各设备对比。", symbol: "chart.bar")
                        } else {
                            VStack(spacing: 14) {
                                ForEach(summaries) { summary in
                                    deviceRankRow(summary)
                                }
                            }
                            .padding(16)
                            .frostedCard()
                        }
                    }

                    VStack(alignment: .leading, spacing: 12) {
                        Text("月度使用时长").font(.headline)
                        let monthly = UsageAnalytics.monthlyMinutes(sessionsList)
                        if monthly.isEmpty {
                            emptyPanel("暂无使用时长", detail: "导入使用记录后生成月度趋势。", symbol: "chart.bar")
                        } else {
                            Chart(monthly) { item in
                                BarMark(x: .value("月份", item.id, unit: .month), y: .value("小时", ArchiveFormat.hoursValue(item.minutes)))
                                    .foregroundStyle(Color.primary.opacity(0.85))
                                    .cornerRadius(4)
                            }
                            .chartYAxis { AxisMarks(position: .leading) { value in
                                AxisGridLine()
                                AxisValueLabel {
                                    if let hours = value.as(Double.self) { Text("\(Int(hours)) 时").font(.caption2) }
                                }
                            }}
                            .frame(height: 210)
                            .padding(14)
                            .frostedCard()
                        }
                    }

                    VStack(alignment: .leading, spacing: 12) {
                        Text("星期分布").font(.headline)
                        let weekday = UsageAnalytics.weekdayMinutes(sessionsList)
                        if weekday.allSatisfy({ $0.minutes == 0 }) {
                            emptyPanel("暂无使用时长", detail: "导入使用记录后显示星期分布。", symbol: "chart.bar")
                        } else {
                            Chart(weekday) { item in
                                BarMark(x: .value("星期", item.label), y: .value("小时", ArchiveFormat.hoursValue(item.minutes)))
                                    .foregroundStyle(Color.primary.opacity(0.85))
                                    .cornerRadius(4)
                            }
                            .chartYAxis { AxisMarks(position: .leading) { value in
                                AxisGridLine()
                                AxisValueLabel {
                                    if let hours = value.as(Double.self) { Text("\(Int(hours)) 时").font(.caption2) }
                                }
                            }}
                            .frame(height: 190)
                            .padding(14)
                            .frostedCard()
                        }
                    }
                }.padding(18)
            }.background(Color(uiColor: .systemGroupedBackground)).navigationTitle("统计")
        }
    }

    private func deviceRankRow(_ summary: UsageAnalytics.DeviceSummary) -> some View {
        let ratio = totalMinutes > 0 ? summary.totalMinutes / totalMinutes : 0
        return VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline) {
                Text(summary.name).font(.subheadline.weight(.semibold)).lineLimit(1)
                Spacer(minLength: 8)
                Text(ArchiveFormat.minutes(summary.totalMinutes)).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                Text(ArchiveFormat.percent(ratio)).font(.caption2.monospacedDigit()).foregroundStyle(.tertiary).frame(width: 46, alignment: .trailing)
            }
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule().fill(Color.primary.opacity(0.08))
                    Capsule().fill(Color.primary.opacity(0.75))
                        .frame(width: max(4, geo.size.width * ratio))
                }
            }.frame(height: 6)
            Text("\(summary.sessionCount) 次 · \(summary.activeDays) 天 · 最近 \(summary.lastUsedText)")
                .font(.caption2).foregroundStyle(.secondary)
        }
    }

    // MARK: - 设备

    private var deviceLibrary: some View {
        NavigationStack {
            List {
                if summaries.isEmpty {
                    ContentUnavailableView("暂无设备档案", systemImage: "headphones", description: Text("导入包含设备记录的 ZIP 后显示。"))
                } else {
                    ForEach(summaries) { summary in
                        NavigationLink {
                            DeviceDetailView(deviceID: summary.id, title: summary.name,
                                             profile: devices.first { $0.deviceID == summary.id },
                                             records: validRecords.filter { $0.deviceID == summary.id })
                        } label: {
                            HStack(spacing: 13) {
                                Image(systemName: "headphones").font(.title2).frame(width: 48, height: 48)
                                    .background(.quaternary, in: RoundedRectangle(cornerRadius: 14))
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(summary.name).font(.headline)
                                    Text("\(summary.sessionCount) 次 · \(summary.activeDays) 天 · 最近 \(summary.lastUsedText)")
                                        .font(.caption).foregroundStyle(.secondary)
                                }
                                Spacer()
                                Text(ArchiveFormat.minutes(summary.totalMinutes))
                                    .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                            }.padding(.vertical, 3)
                        }
                    }
                }
            }.navigationTitle("设备档案")
        }
    }

    // MARK: - 数据中心

    private var dataCenter: some View {
        NavigationStack {
            List {
                Section("本地数据") {
                    Button { showImporter = true } label: { Label("导入 Sound Connect ZIP", systemImage: "doc.zipper") }
                    Button { prepareExport() } label: { Label("导出档案数据 JSON", systemImage: "square.and.arrow.up") }
                    Text("导入仅在本机读取 ZIP 中的 SQLite 数据库。JSON 导出包含已解析记录、设备档案、导入历史和原始行负载；未解析的 Realm 原文件不包含在内，不会修改 Sound Connect 数据。")
                        .font(.caption).foregroundStyle(.secondary)
                    if isImporting { HStack { ProgressView(); Text("正在解析数据…").font(.footnote) } }
                }
                Section("Sony 耳机") {
                    NavigationLink { HeadphoneControlView() } label: { Label("耳机连接与控制", systemImage: "headphones") }
                    Text("通过系统蓝牙连接耳机后，读取电量与降噪状态，并可切换降噪 / 通透 / 关闭。iOS 同一时间只允许一个 App 占用控制会话，使用前请先退出 Sony Sound Connect。")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Section("中国区 Sony 云端") {
                    NavigationLink { CloudBackupSyncView() } label: { Label("云端备份同步", systemImage: "arrow.triangle.2.circlepath") }
                    Text("仅在你主动进入并点击操作后发起请求。云端备份同步只读下载云端备份并导入本机，不会上传、修改或覆盖云端数据。")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Section("导入历史") {
                    if sessions.isEmpty { Text("暂无导入历史").foregroundStyle(.secondary) }
                    ForEach(sessions) { session in
                        VStack(alignment: .leading, spacing: 4) {
                            Text(session.sourceName).font(.subheadline.weight(.medium))
                            Text("新增 \(session.recordCount) · 重复 \(session.duplicateCount)")
                                .font(.caption).foregroundStyle(.secondary)
                            Text(ArchiveFormat.dayTime(session.importedAt))
                                .font(.caption2).foregroundStyle(.tertiary)
                        }.padding(.vertical, 3)
                    }
                }
            }.navigationTitle("数据中心")
        }
    }

    // MARK: - 共用组件

    private func summaryTile(_ title: String, value: String, symbol: String) -> some View {
        VStack(alignment: .leading, spacing: 11) {
            Image(systemName: symbol).font(.title3).foregroundStyle(.secondary)
            Text(value).font(.system(size: 26, weight: .semibold, design: .rounded))
                .contentTransition(.numericText())
                .lineLimit(1).minimumScaleFactor(0.6)
            Text(title).font(.caption).foregroundStyle(.secondary)
        }.frame(maxWidth: .infinity, alignment: .leading).padding(16)
            .frostedCard(cornerRadius: 19)
    }

    private func sectionHeading(_ title: String, subtitle: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title).font(.title3.bold())
            Text(subtitle).font(.caption).foregroundStyle(.secondary)
        }
    }

    private func emptyPanel(_ title: String, detail: String, symbol: String) -> some View {
        HStack(spacing: 12) {
            Image(systemName: symbol).font(.title2).foregroundStyle(.secondary).frame(width: 40)
            VStack(alignment: .leading, spacing: 4) { Text(title).font(.subheadline.weight(.semibold)); Text(detail).font(.caption).foregroundStyle(.secondary) }
        }.padding(16).frame(maxWidth: .infinity, alignment: .leading)
            .frostedCard(cornerRadius: 18)
    }

    private func prepareExport() {
        let formatter = ISO8601DateFormatter()
        let recordObjects: [[String: Any]] = validRecords.map { record in
            ["timestamp": formatter.string(from: record.timestamp), "device_id": record.deviceID,
             "device_name": record.deviceName, "category": record.category, "metric": record.metric,
             "value": record.value, "unit": record.unit, "source": record.source,
             "dedup_key": record.dedupKey, "payload_json": record.payloadJSON]
        }
        let deviceObjects: [[String: Any]] = devices.map { device in
            ["device_id": device.deviceID, "name": device.name, "color_code": device.colorCode,
             "firmware": device.firmware,
             "first_seen": device.firstSeen.map { formatter.string(from: $0) } ?? "",
             "last_seen": device.lastSeen.map { formatter.string(from: $0) } ?? ""]
        }
        let sessionObjects: [[String: Any]] = sessions.map { session in
            ["imported_at": formatter.string(from: session.importedAt), "source_name": session.sourceName,
             "record_count": session.recordCount, "duplicate_count": session.duplicateCount,
             "warnings_json": session.warningsJSON]
        }
        let root: [String: Any] = ["format": "SoundArchiveBackup", "version": 3,
                                   "exported_at": formatter.string(from: .now),
                                   "records": recordObjects, "devices": deviceObjects,
                                   "import_sessions": sessionObjects]
        do {
            exportDocument = ArchiveExportDocument(data: try JSONSerialization.data(withJSONObject: root, options: [.prettyPrinted, .sortedKeys]))
            showExporter = true
        } catch { alertMessage = "无法生成导出文件：\(error.localizedDescription)" }
    }

    @MainActor
    private func performImport(_ url: URL) async {
        isImporting = true
        defer { isImporting = false }
        // 先经协调读取落到自管临时目录，再解析。
        // 直接读选择器返回的 URL 会在 iCloud 文件未下载、同步中或被驱逐时失败。
        var staged: URL?
        do {
            let local = try PickedFile.materialize(url)
            staged = local
            let report = try ArchiveImporter().importZIP(local, into: context)
            let warningText = report.warnings.isEmpty ? "无" : report.warnings.joined(separator: "\n")
            alertMessage = "导入完成\n新增：\(report.inserted) 条\n重复：\(report.duplicates) 条\n发现文件：\(report.discoveredFiles.count) 个\n提示：\(warningText)"
        } catch { alertMessage = "导入失败：\(error.localizedDescription)" }
        if let staged { try? FileManager.default.removeItem(at: staged) }
    }

    /// 仅在设置了自动化环境变量时执行：可选自动导入，再依次切换标签页供录屏使用。
    @MainActor
    private func runAutomationIfNeeded() async {
        if let message = await AutomationHooks.autoImport(into: context), !AutomationHooks.tourEnabled {
            // 巡览模式不弹窗：弹窗会盖住界面并遮挡标签栏，导致巡览截图全被遮住。
            alertMessage = message
        }
        if let tab = AutomationHooks.initialTab {
            selectedTab = tab
            return
        }
        guard AutomationHooks.tourEnabled else { return }
        for tab in 0...4 {
            try? await Task.sleep(nanoseconds: 4_000_000_000)
            selectedTab = tab
        }
    }
}

// MARK: - 行组件

private struct DeviceSummaryRow: View {
    let summary: UsageAnalytics.DeviceSummary
    let maxMinutes: Double

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 12) {
                Image(systemName: "headphones").font(.title3).frame(width: 42, height: 42)
                    .background(.quaternary, in: RoundedRectangle(cornerRadius: 13))
                VStack(alignment: .leading, spacing: 3) {
                    Text(summary.name).font(.subheadline.weight(.semibold))
                    Text("\(summary.sessionCount) 次 · \(summary.activeDays) 天 · 最近 \(summary.lastUsedText)")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Spacer(minLength: 8)
                Text(ArchiveFormat.minutes(summary.totalMinutes))
                    .font(.caption.weight(.medium).monospacedDigit()).foregroundStyle(.secondary)
            }
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule().fill(Color.primary.opacity(0.08))
                    Capsule().fill(Color.primary.opacity(0.7))
                        .frame(width: max(4, geo.size.width * (maxMinutes > 0 ? summary.totalMinutes / maxMinutes : 0)))
                }
            }.frame(height: 5)
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .frostedCard(cornerRadius: 18)
    }
}

private struct MetricRow: View {
    let metric: MetricSummary
    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: metric.symbol).font(.title3).frame(width: 42, height: 42)
                .background(.quaternary, in: RoundedRectangle(cornerRadius: 13))
            VStack(alignment: .leading, spacing: 4) {
                Text(metric.title).font(.subheadline.weight(.semibold))
                Text(metric.subtitle).font(.caption).foregroundStyle(.secondary)
            }
            Spacer(minLength: 8)
            Text(metric.headline)
                .font(.caption.weight(.medium)).foregroundStyle(.secondary)
                .lineLimit(1).minimumScaleFactor(0.7)
        }.padding(.vertical, 4)
    }
}

// MARK: - 指标时间线

private struct MetricTimelineView: View {
    let metric: MetricSummary
    @State private var range = "全部"
    @State private var selectedDeviceID = "all"
    private let ranges = ["全部", "30 天", "90 天", "一年"]

    private struct Point: Identifiable {
        let id: Date
        let date: Date
        let value: Double
    }

    private var deviceOptions: [DeviceOption] {
        let names = Dictionary(grouping: metric.records, by: \.deviceID)
            .map { id, values in
                DeviceOption(id: id, name: values.first(where: { !$0.deviceName.isEmpty })?.deviceName ?? (id.isEmpty ? "未知设备" : id))
            }
            .sorted { $0.name < $1.name }
        return [DeviceOption(id: "all", name: "全部设备")] + names
    }

    private var points: [Point] {
        let selected = selectedDeviceID == "all" ? metric.records : metric.records.filter { $0.deviceID == selectedDeviceID }
        let calendar = Calendar.current
        let daily = Dictionary(grouping: selected) { calendar.startOfDay(for: $0.timestamp) }
            .map { Point(id: $0.key, date: $0.key, value: $0.value.reduce(0) { $0 + $1.value }) }
            .sorted { $0.date < $1.date }
        let days: Int? = range == "30 天" ? 30 : (range == "90 天" ? 90 : (range == "一年" ? 365 : nil))
        guard let days, let cutoff = calendar.date(byAdding: .day, value: -days, to: .now) else { return daily }
        return daily.filter { $0.date >= cutoff }
    }

    private var total: Double { points.reduce(0) { $0 + $1.value } }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                VStack(alignment: .leading, spacing: 6) {
                    Text(metric.title).font(.largeTitle.bold())
                    Text(metric.subtitle).font(.subheadline).foregroundStyle(.secondary)
                }
                if deviceOptions.count > 2 {
                    Picker("设备", selection: $selectedDeviceID) {
                        ForEach(deviceOptions) { option in Text(option.name).tag(option.id) }
                    }.pickerStyle(.menu)
                }
                Picker("时间范围", selection: $range) { ForEach(ranges, id: \.self) { Text($0).tag($0) } }
                    .pickerStyle(.segmented)
                HStack(spacing: 10) {
                    statBox("记录数", value: "\(points.count)")
                    statBox("累计", value: metric.format(total))
                    statBox("日均", value: points.isEmpty ? "—" : metric.format(total / Double(points.count)))
                }
                VStack(alignment: .leading, spacing: 10) {
                    Text("时间线").font(.headline)
                    if points.isEmpty {
                        ContentUnavailableView("该时间范围没有数据", systemImage: "chart.xyaxis.line")
                    } else {
                        Chart(points) { point in
                            BarMark(x: .value("日期", point.date, unit: .day), y: .value("数值", point.value))
                                .foregroundStyle(Color.primary.opacity(0.85))
                                .cornerRadius(3)
                        }
                        .chartYAxis { AxisMarks(position: .leading) { value in
                            AxisGridLine()
                            AxisValueLabel {
                                if let v = value.as(Double.self) { Text(metric.axisLabel(v)).font(.caption2) }
                            }
                        }}
                        .chartXAxis { AxisMarks(values: .automatic(desiredCount: 4)) { value in
                            AxisGridLine()
                            AxisTick()
                            AxisValueLabel {
                                if let date = value.as(Date.self) { Text(ArchiveFormat.shortDay(date)).font(.caption2) }
                            }
                        }}
                        .frame(height: 240)
                        .padding(14)
                        .frostedCard()
                    }
                }
                VStack(alignment: .leading, spacing: 10) {
                    Text("原始数据").font(.headline)
                    ForEach(metric.records.sorted { $0.timestamp > $1.timestamp }.prefix(300)) { record in
                        HStack {
                            VStack(alignment: .leading, spacing: 3) {
                                Text(ArchiveFormat.dayTime(record.timestamp))
                                    .font(.subheadline.weight(.medium))
                                Text(record.deviceName.isEmpty ? record.source : record.deviceName)
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                            Spacer()
                            Text(metric.format(record.value))
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }.padding(.vertical, 7)
                        Divider()
                    }
                }
            }.padding(18)
        }.navigationTitle("指标时间线").navigationBarTitleDisplayMode(.inline)
    }

    private func statBox(_ title: String, value: String) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(title).font(.caption).foregroundStyle(.secondary)
            Text(value).font(.subheadline.weight(.semibold)).lineLimit(1).minimumScaleFactor(0.6)
        }
        .frame(maxWidth: .infinity, alignment: .leading).padding(12)
        .frostedCard(cornerRadius: 14)
    }
}

private struct DeviceOption: Identifiable {
    let id: String
    let name: String
}

// MARK: - 全部记录

private struct AllRecordsView: View {
    let records: [ArchiveRecord]
    @State private var search = ""

    private var filtered: [ArchiveRecord] {
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
        let values = records.filter { record in
            query.isEmpty || record.metric.localizedCaseInsensitiveContains(query) ||
            record.deviceName.localizedCaseInsensitiveContains(query) ||
            record.deviceID.localizedCaseInsensitiveContains(query) ||
            record.category.localizedCaseInsensitiveContains(query) ||
            record.source.localizedCaseInsensitiveContains(query)
        }
        return values.sorted { $0.timestamp > $1.timestamp }
    }

    var body: some View {
        List {
            ForEach(filtered.prefix(2000)) { record in
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text(record.category).font(.subheadline.weight(.semibold))
                        Spacer()
                        Text(ArchiveFormat.day(record.timestamp)).font(.caption).foregroundStyle(.secondary)
                    }
                    Text(record.deviceName.isEmpty ? record.deviceID : record.deviceName).font(.caption)
                    Text("\(record.metric) · \(record.value.formatted()) \(record.unit)").font(.caption).foregroundStyle(.secondary)
                    Text(record.source).font(.caption2).foregroundStyle(.tertiary)
                }.padding(.vertical, 3)
            }
        }.searchable(text: $search, prompt: "搜索指标、设备或来源")
            .navigationTitle("全部记录")
    }
}

// MARK: - 设备详情

private struct DeviceDetailView: View {
    let deviceID: String
    let title: String
    let profile: ArchiveDevice?
    let records: [ArchiveRecord]

    private var summary: UsageAnalytics.DeviceSummary? {
        UsageAnalytics.deviceSummaries(records: records, devices: []).first { $0.id == deviceID }
    }
    private var sessions: [UsageAnalytics.Session] {
        UsageAnalytics.sessions(from: records).filter { $0.deviceID == deviceID }
    }
    private var daily: [UsageAnalytics.DailyPoint] {
        UsageAnalytics.dailyMinutes(sessions, days: 30)
    }
    private var monthly: [UsageAnalytics.MonthlyPoint] {
        UsageAnalytics.monthlyMinutes(sessions)
    }

    var body: some View {
        List {
            Section("设备信息") {
                LabeledContent("型号", value: profile?.name ?? title)
                LabeledContent("设备标识", value: deviceID)
                if let profile {
                    LabeledContent("固件版本", value: profile.firmware.isEmpty ? "未知" : profile.firmware)
                }
                if let summary, let first = summary.firstUsed {
                    LabeledContent("首次使用", value: ArchiveFormat.day(first))
                }
                if let summary, let last = summary.lastUsed {
                    LabeledContent("最近使用", value: ArchiveFormat.day(last))
                }
            }

            if let summary {
                Section("使用概览") {
                    LazyVGrid(columns: [.init(.flexible()), .init(.flexible())], spacing: 10) {
                        statCard("累计使用", value: ArchiveFormat.minutes(summary.totalMinutes))
                        statCard("使用次数", value: "\(summary.sessionCount) 次")
                        statCard("使用天数", value: "\(summary.activeDays) 天")
                        statCard("平均每次", value: summary.avgText)
                    }
                    .padding(.vertical, 4)
                }

                if sessions.isEmpty {
                    Section("使用趋势") {
                        Text("该设备暂无使用时段记录。").font(.footnote).foregroundStyle(.secondary)
                    }
                } else {
                    Section("最近 30 天") {
                        Chart(daily) { point in
                            BarMark(x: .value("日期", point.id, unit: .day), y: .value("小时", ArchiveFormat.hoursValue(point.minutes)))
                                .foregroundStyle(Color.primary.opacity(0.85))
                                .cornerRadius(3)
                        }
                        .chartYAxis { AxisMarks(position: .leading) { value in
                            AxisGridLine()
                            AxisValueLabel {
                                if let hours = value.as(Double.self) { Text("\(Int(hours)) 时").font(.caption2) }
                            }
                        }}
                        .chartXAxis { AxisMarks(values: .automatic(desiredCount: 4)) { value in
                            AxisGridLine()
                            AxisTick()
                            AxisValueLabel {
                                if let date = value.as(Date.self) { Text(ArchiveFormat.shortDay(date)).font(.caption2) }
                            }
                        }}
                        .frame(height: 180)
                    }
                    Section("月度趋势") {
                        Chart(monthly) { point in
                            BarMark(x: .value("月份", point.id, unit: .month), y: .value("小时", ArchiveFormat.hoursValue(point.minutes)))
                                .foregroundStyle(Color.primary.opacity(0.85))
                                .cornerRadius(4)
                        }
                        .chartYAxis { AxisMarks(position: .leading) { value in
                            AxisGridLine()
                            AxisValueLabel {
                                if let hours = value.as(Double.self) { Text("\(Int(hours)) 时").font(.caption2) }
                            }
                        }}
                        .chartXAxis { AxisMarks(values: .automatic(desiredCount: 4)) { value in
                            AxisGridLine()
                            AxisTick()
                            AxisValueLabel {
                                if let date = value.as(Date.self) { Text(ArchiveFormat.month(date)).font(.caption2) }
                            }
                        }}
                        .frame(height: 190)
                    }
                }

                Section("声音与聆听") {
                    LabeledContent("声音压力累计", value: summary.pressureTotal > 0
                                   ? ArchiveFormat.compact(summary.pressureTotal) + " 原始计数" : "暂无")
                    if summary.pressurePoints > 0 {
                        LabeledContent("声音快照", value: "\(summary.pressurePoints) 条")
                    }
                    LabeledContent("聆听时长", value: summary.viewMinutes > 0
                                   ? ArchiveFormat.minutes(summary.viewMinutes) : "暂无")
                    if summary.badgeCount > 0 {
                        LabeledContent("徽章记录", value: "\(summary.badgeCount) 条")
                    }
                }

                if !sessions.isEmpty {
                    Section("最近使用记录") {
                        ForEach(sessions.suffix(60).reversed()) { session in
                            HStack {
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(ArchiveFormat.dayTime(session.start)).font(.subheadline.weight(.medium))
                                    Text(ArchiveFormat.weekday(session.start)).font(.caption).foregroundStyle(.secondary)
                                }
                                Spacer()
                                Text(ArchiveFormat.minutes(session.minutes))
                                    .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                            }.padding(.vertical, 3)
                        }
                    }
                }
            }
        }
        .navigationTitle(title).navigationBarTitleDisplayMode(.inline)
    }

    private func statCard(_ title: String, value: String) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(title).font(.caption).foregroundStyle(.secondary)
            Text(value).font(.subheadline.weight(.semibold)).lineLimit(1).minimumScaleFactor(0.65)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
        .frostedCard(cornerRadius: 14)
    }
}

private struct ArchiveExportDocument: FileDocument {
    static var readableContentTypes: [UTType] { [.json] }
    let data: Data
    init(data: Data) { self.data = data }
    init(configuration: ReadConfiguration) throws { data = configuration.file.regularFileContents ?? Data() }
    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: data)
    }
}
