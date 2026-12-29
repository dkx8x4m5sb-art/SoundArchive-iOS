import SwiftUI
import SwiftData
import Charts
import UniformTypeIdentifiers

private struct MetricSummary: Identifiable {
    let id: String
    let title: String
    let unit: String
    let symbol: String
    let records: [ArchiveRecord]
    let isCumulative: Bool

    var latest: Double { records.sorted { $0.timestamp < $1.timestamp }.last?.value ?? 0 }
    var count: Int { records.count }
}

private struct UsageMonth: Identifiable {
    let month: Date
    let minutes: Double
    var id: Date { month }
}

private struct DeviceUsage: Identifiable {
    let name: String
    let minutes: Double
    var id: String { name }
}

private struct DeviceOption: Identifiable {
    let id: String
    let name: String
}

private struct TimelinePoint: Identifiable {
    let id = UUID()
    let date: Date
    let value: Double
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
    private var usageRecords: [ArchiveRecord] { validRecords.filter { $0.metric == "duration" } }
    private var metrics: [MetricSummary] {
        let definitions: [(String, String, String, Bool)] = [
            ("accumulated_sound_pressure", "累计声音压力", "waveform", true),
            ("accumulated_view_time", "累计聆听时长", "headphones", true),
            ("duration", "单次使用时长", "clock", false),
            ("asc_duration", "自适应声音控制时长", "waveform.path", false),
            ("usage_day", "每日使用记录", "calendar", false)
        ]
        return definitions.compactMap { key, title, symbol, cumulative in
            let values = validRecords.filter { $0.metric == key }.sorted { $0.timestamp < $1.timestamp }
            guard !values.isEmpty else { return nil }
            return MetricSummary(id: key, title: title,
                                 unit: key == "duration" ? "分钟" : (key == "accumulated_view_time" ? "原始计数（待核实）" : (key == "usage_day" ? "天" : "原始计数")),
                                 symbol: symbol, records: values, isCumulative: cumulative)
        }
    }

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

    private var overview: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 22) {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("SOUND ARCHIVE").font(.caption.weight(.bold)).tracking(2.2).foregroundStyle(.secondary)
                        Text("耳机数据档案").font(.largeTitle.bold())
                        Text("本地保存、追踪与分析").font(.subheadline).foregroundStyle(.secondary)
                    }.padding(.top, 8)

                    LazyVGrid(columns: [.init(.flexible()), .init(.flexible())], spacing: 12) {
                        summaryTile("数据记录", value: validRecords.count.formatted(), symbol: "square.stack.3d.up")
                        summaryTile("使用时段", value: usageRecords.count.formatted(), symbol: "clock")
                        summaryTile("设备档案", value: devices.count.formatted(), symbol: "headphones")
                        summaryTile("导入批次", value: sessions.count.formatted(), symbol: "archivebox")
                    }

                    VStack(alignment: .leading, spacing: 12) {
                        sectionHeading("数据指标", subtitle: "每项指标均可单独查看时间线")
                        if metrics.isEmpty { emptyPanel("尚无指标数据", detail: "导入 Sound Connect 数据包后，这里会显示可分析的指标。", symbol: "chart.xyaxis.line") }
                        else {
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
                                Text(latest.importedAt, style: .date).font(.caption2).foregroundStyle(.secondary)
                            }.padding(15).glassEffect(.regular, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
                        } else { emptyPanel("还没有导入记录", detail: "导入官方 App 导出的 ZIP 文件开始建立档案。", symbol: "tray") }
                    }
                }.padding(.horizontal, 18).padding(.bottom, 28)
            }
            .background(Color(uiColor: .systemGroupedBackground))
            .navigationTitle("总览").navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .topBarTrailing) { Button { showImporter = true } label: { Image(systemName: "plus") } } }
        }
    }

    private var metricLibrary: some View {
        NavigationStack {
            List {
                Section {
                    NavigationLink { AllRecordsView(records: validRecords) } label: {
                        Label("浏览全部原始记录", systemImage: "list.bullet.rectangle")
                    }
                }
                Section { Text("累计值会按时间顺序计算相邻快照差值；检测到计数器重置时，不会把负差值计入统计。原始值仍保留在记录中。")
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

    private var analytics: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 22) {
                    VStack(alignment: .leading, spacing: 5) {
                        Text("统计分析").font(.largeTitle.bold())
                        Text("基于已导入的本地记录，不会上传数据").font(.subheadline).foregroundStyle(.secondary)
                    }
                    HStack(spacing: 10) {
                        summaryTile("累计使用", value: totalUsageText, symbol: "clock")
                        summaryTile("活跃设备", value: "\(Set(usageRecords.map(\.deviceID).filter { !$0.isEmpty }).count)", symbol: "headphones")
                    }
                    VStack(alignment: .leading, spacing: 12) {
                        Text("月度使用时长").font(.headline)
                        if monthlyUsage.isEmpty { emptyPanel("暂无使用时长", detail: "导入使用记录后生成月度趋势。", symbol: "chart.bar") }
                        else {
                            Chart(monthlyUsage) { item in
                                BarMark(x: .value("月份", item.month, unit: .month), y: .value("分钟", item.minutes))
                                    .cornerRadius(5)
                            }.frame(height: 230)
                        }
                    }
                    VStack(alignment: .leading, spacing: 12) {
                        Text("设备使用分布").font(.headline)
                        if deviceUsage.isEmpty { emptyPanel("暂无设备使用分布", detail: "需要可关联设备标识的使用记录。", symbol: "chart.pie") }
                        else {
                            Chart(deviceUsage) { item in
                                SectorMark(angle: .value("分钟", item.minutes), innerRadius: .ratio(0.58), angularInset: 2)
                                    .foregroundStyle(by: .value("设备", item.name))
                            }.frame(height: 230)
                            ForEach(deviceUsage) { item in
                                HStack { Text(item.name).font(.subheadline); Spacer(); Text("\(item.minutes.formatted(.number.precision(.fractionLength(0...1)))) 分钟").font(.caption).foregroundStyle(.secondary) }
                            }
                        }
                    }
                }.padding(18)
            }.background(Color(uiColor: .systemGroupedBackground)).navigationTitle("统计")
        }
    }

    private var deviceLibrary: some View {
        NavigationStack {
            List {
                if devices.isEmpty {
                    ContentUnavailableView("暂无设备档案", systemImage: "headphones", description: Text("导入包含 StoredDevice 或设备记录的 ZIP 后显示。"))
                } else {
                    ForEach(devices, id: \.deviceID) { device in
                        NavigationLink { DeviceDetailView(device: device, records: validRecords.filter { $0.deviceID == device.deviceID }) } label: {
                            HStack(spacing: 13) {
                                Image(systemName: "headphones").font(.title2).frame(width: 48, height: 48)
                                    .background(.quaternary, in: RoundedRectangle(cornerRadius: 14))
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(device.name).font(.headline)
                                    Text(device.firmware.isEmpty ? "固件版本未知" : "固件 \(device.firmware)")
                                        .font(.caption).foregroundStyle(.secondary)
                                }
                                Spacer()
                                Text("\(validRecords.filter { $0.deviceID == device.deviceID }.count) 条")
                                    .font(.caption).foregroundStyle(.secondary)
                            }.padding(.vertical, 3)
                        }
                    }
                }
            }.navigationTitle("设备档案")
        }
    }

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
                Section("中国区 Sony 云端") {
                    NavigationLink { SonyCloudProbeView() } label: { Label("只读接口测试", systemImage: "icloud.and.arrow.down") }
                    NavigationLink { CloudBackupSyncView() } label: { Label("云端备份同步", systemImage: "arrow.triangle.2.circlepath") }
                    Text("仅在你主动进入并点击操作后发起请求。接口探测不执行备份、恢复、覆盖或删除；云端备份同步只读下载云端备份并导入本机，不会上传或覆盖云端数据。匿名身份接口可能创建临时服务端身份，尚不能视为零副作用。")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Section("导入历史") {
                    if sessions.isEmpty { Text("暂无导入历史").foregroundStyle(.secondary) }
                    ForEach(sessions) { session in
                        VStack(alignment: .leading, spacing: 4) {
                            Text(session.sourceName).font(.subheadline.weight(.medium))
                            Text("新增 \(session.recordCount) · 重复 \(session.duplicateCount)")
                                .font(.caption).foregroundStyle(.secondary)
                            Text(session.importedAt, format: .dateTime.year().month().day().hour().minute())
                                .font(.caption2).foregroundStyle(.tertiary)
                        }.padding(.vertical, 3)
                    }
                }
            }.navigationTitle("数据中心")
        }
    }

    private var monthlyUsage: [UsageMonth] {
        let grouped = Dictionary(grouping: usageRecords) { Calendar.current.dateInterval(of: .month, for: $0.timestamp)?.start ?? $0.timestamp }
        return grouped.map { UsageMonth(month: $0.key, minutes: $0.value.reduce(0) { $0 + $1.value }) }.sorted { $0.month < $1.month }
    }

    private var deviceUsage: [DeviceUsage] {
        Dictionary(grouping: usageRecords, by: { $0.deviceName.isEmpty ? "未知设备" : $0.deviceName })
            .map { DeviceUsage(name: $0.key, minutes: $0.value.reduce(0) { $0 + $1.value }) }
            .sorted { $0.minutes > $1.minutes }
    }

    private var totalUsageText: String {
        let total = usageRecords.reduce(0) { $0 + $1.value }
        return total >= 60 ? "\(Int(total / 60)) 小时" : "\(Int(total)) 分钟"
    }

    private func summaryTile(_ title: String, value: String, symbol: String) -> some View {
        VStack(alignment: .leading, spacing: 11) {
            Image(systemName: symbol).font(.title3).foregroundStyle(.secondary)
            Text(value).font(.system(size: 29, weight: .semibold, design: .rounded)).contentTransition(.numericText())
            Text(title).font(.caption).foregroundStyle(.secondary)
        }.frame(maxWidth: .infinity, alignment: .leading).padding(16)
            .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 19, style: .continuous))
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
            .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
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

private struct MetricRow: View {
    let metric: MetricSummary
    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: metric.symbol).font(.title3).frame(width: 42, height: 42)
                .background(.quaternary, in: RoundedRectangle(cornerRadius: 13))
            VStack(alignment: .leading, spacing: 4) {
                Text(metric.title).font(.subheadline.weight(.semibold))
                Text("\(metric.count) 个数据点").font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            Text(metric.latest.formatted(.number.precision(.fractionLength(0...1))) + " " + metric.unit)
                .font(.caption.weight(.medium)).foregroundStyle(.secondary)
        }.padding(.vertical, 4)
    }
}

private struct MetricTimelineView: View {
    let metric: MetricSummary
    @State private var range = "全部"
    @State private var selectedDeviceID = "all"
    private let ranges = ["全部", "30 天", "90 天", "一年"]

    private var deviceOptions: [DeviceOption] {
        let names = Dictionary(grouping: metric.records, by: \.deviceID)
            .map { id, values in DeviceOption(id: id, name: values.first(where: { !$0.deviceName.isEmpty })?.deviceName ?? (id.isEmpty ? "未知设备" : id)) }
            .sorted { $0.name < $1.name }
        return [DeviceOption(id: "all", name: "全部设备")] + names
    }

    private var points: [TimelinePoint] {
        let selected = selectedDeviceID == "all" ? metric.records : metric.records.filter { $0.deviceID == selectedDeviceID }
        let groups = Dictionary(grouping: selected, by: \.deviceID)
        var calculated: [TimelinePoint] = []
        for (_, group) in groups {
            let sorted = group.sorted { $0.timestamp < $1.timestamp }
            var previousValue: Double?
            var previousReset: String?
            for record in sorted where record.timestamp > .distantPast {
                let reset = resetCounter(in: record.payloadJSON)
                let value: Double
                if metric.isCumulative {
                    if let previousValue {
                        if let reset, let previousReset, reset != previousReset { value = max(0, record.value) }
                        else if record.value >= previousValue { value = record.value - previousValue }
                        else { value = max(0, record.value) }
                    } else { value = 0 }
                    previousValue = record.value
                    previousReset = reset
                } else { value = record.value }
                calculated.append(TimelinePoint(date: record.timestamp, value: value))
            }
        }
        let daily = Dictionary(grouping: calculated) { Calendar.current.startOfDay(for: $0.date) }
            .map { TimelinePoint(date: $0.key, value: $0.value.reduce(0) { $0 + $1.value }) }
            .sorted { $0.date < $1.date }
        let days: Int? = range == "30 天" ? 30 : (range == "90 天" ? 90 : (range == "一年" ? 365 : nil))
        guard let days, let cutoff = Calendar.current.date(byAdding: .day, value: -days, to: .now) else { return daily }
        return daily.filter { $0.date >= cutoff }
    }

    private func resetCounter(in payload: String) -> String? {
        guard let data = payload.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let value = object["rtc_reset_counter"] else { return nil }
        return String(describing: value)
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                VStack(alignment: .leading, spacing: 6) {
                    Text(metric.title).font(.largeTitle.bold())
                    Text(metric.isCumulative ? "相邻累计快照的增量" : "原始记录值").font(.subheadline).foregroundStyle(.secondary)
                }
                if deviceOptions.count > 2 {
                    Picker("设备", selection: $selectedDeviceID) {
                        ForEach(deviceOptions) { option in Text(option.name).tag(option.id) }
                    }.pickerStyle(.menu)
                }
                Picker("时间范围", selection: $range) { ForEach(ranges, id: \.self) { Text($0).tag($0) } }
                    .pickerStyle(.segmented)
                HStack(spacing: 10) {
                    statBox("数据点", value: points.count.formatted())
                    statBox("合计增量", value: points.reduce(0) { $0 + $1.value }.formatted(.number.precision(.fractionLength(0...1))))
                    statBox("单位", value: metric.unit)
                }
                VStack(alignment: .leading, spacing: 10) {
                    Text("时间线").font(.headline)
                    if points.isEmpty { ContentUnavailableView("该时间范围没有数据", systemImage: "chart.xyaxis.line") }
                    else {
                        Chart(points) { point in
                            AreaMark(x: .value("时间", point.date), y: .value("数值", point.value)).opacity(0.12)
                            LineMark(x: .value("时间", point.date), y: .value("数值", point.value))
                                .interpolationMethod(.catmullRom)
                            PointMark(x: .value("时间", point.date), y: .value("数值", point.value)).symbolSize(13)
                        }.frame(height: 250).chartXAxis { AxisMarks(values: .automatic(desiredCount: 5)) }
                    }
                }
                VStack(alignment: .leading, spacing: 10) {
                    Text("原始数据").font(.headline)
                    ForEach(metric.records.sorted { $0.timestamp > $1.timestamp }.prefix(300)) { record in
                        HStack {
                            VStack(alignment: .leading, spacing: 3) {
                                Text(record.timestamp, format: .dateTime.year().month().day().hour().minute())
                                    .font(.subheadline.weight(.medium))
                                Text(record.deviceName.isEmpty ? record.source : record.deviceName)
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                            Spacer()
                            Text(record.value.formatted(.number.precision(.fractionLength(0...2))) + " " + record.unit)
                                .font(.caption.monospacedDigit())
                        }.padding(.vertical, 7)
                        Divider()
                    }
                }
            }.padding(18)
        }.navigationTitle("指标时间线").navigationBarTitleDisplayMode(.inline)
    }

    private func statBox(_ title: String, value: String) -> some View {
        VStack(alignment: .leading, spacing: 5) { Text(title).font(.caption).foregroundStyle(.secondary); Text(value).font(.subheadline.weight(.semibold)).lineLimit(1).minimumScaleFactor(0.7) }
            .frame(maxWidth: .infinity, alignment: .leading).padding(12)
            .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
    }
}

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
                    HStack { Text(record.category).font(.subheadline.weight(.semibold)); Spacer(); Text(record.timestamp, style: .date).font(.caption).foregroundStyle(.secondary) }
                    Text(record.deviceName.isEmpty ? record.deviceID : record.deviceName).font(.caption)
                    Text("\(record.metric) · \(record.value.formatted()) \(record.unit)").font(.caption).foregroundStyle(.secondary)
                    Text(record.source).font(.caption2).foregroundStyle(.tertiary)
                }.padding(.vertical, 3)
            }
        }.searchable(text: $search, prompt: "搜索指标、设备或来源")
            .navigationTitle("全部记录")
    }
}

private struct DeviceDetailView: View {
    let device: ArchiveDevice
    let records: [ArchiveRecord]
    var body: some View {
        List {
            Section("设备信息") {
                LabeledContent("型号", value: device.name)
                LabeledContent("设备标识", value: device.deviceID)
                LabeledContent("颜色代码", value: "\(device.colorCode)")
                LabeledContent("固件版本", value: device.firmware.isEmpty ? "未知" : device.firmware)
                if let first = device.firstSeen { LabeledContent("首次记录", value: first.formatted(date: .abbreviated, time: .omitted)) }
                if let last = device.lastSeen { LabeledContent("最近记录", value: last.formatted(date: .abbreviated, time: .omitted)) }
            }
            Section("关联数据 · \(records.count) 条") {
                ForEach(records.sorted { $0.timestamp > $1.timestamp }.prefix(300)) { record in
                    VStack(alignment: .leading, spacing: 4) {
                        Text(record.category).font(.subheadline.weight(.semibold))
                        Text(record.timestamp, format: .dateTime.year().month().day().hour().minute()).font(.caption).foregroundStyle(.secondary)
                        Text("\(record.metric)：\(record.value.formatted()) \(record.unit)").font(.caption)
                    }.padding(.vertical, 3)
                }
            }
        }.navigationTitle(device.name).navigationBarTitleDisplayMode(.inline)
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
