import SwiftUI
import SwiftData

/// 主界面「我的设备」（参考 Sound Connect 原版）：大标题为当前耳机型号，
/// 依次展示连接与电量、降噪/环境声、均衡器、连接设置与使用数据摘要。
struct HeadphoneHomeView: View {
    let onOpenUsage: () -> Void

    @State private var controller = SonyHeadphoneController.shared

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                heroCard
                if controller.state.isConnected {
                    BatteryCard()
                    NoiseControlCard()
                    EqualizerCard()
                } else {
                    accessoriesCard
                }
                connectionCard
                HomeUsageCard(onOpenUsage: onOpenUsage)
            }
            .padding(.horizontal, 18)
            .padding(.top, 4)
            .padding(.bottom, 32)
        }
        .background(Color(uiColor: .systemGroupedBackground))
        .navigationTitle(controller.displayName)
        .navigationBarTitleDisplayMode(.large)
        .refreshable {
            controller.handleForeground()
        }
        .onAppear {
            controller.handleForeground()
        }
    }

    // MARK: - 顶部设备卡

    private var heroCard: some View {
        VStack(spacing: 14) {
            ZStack {
                Circle()
                    .fill(Color.accentColor.opacity(controller.state.isConnected ? 0.14 : 0.07))
                Image(systemName: controller.state.isConnected ? "headphones" : "headphones.circle")
                    .font(.system(size: 44, weight: .medium))
                    .foregroundStyle(controller.state.isConnected ? Color.accentColor : Color.secondary)
            }
            .frame(width: 96, height: 96)

            VStack(spacing: 4) {
                Text(controller.displayName)
                    .font(.title3.bold())
                    .multilineTextAlignment(.center)
                    .lineLimit(2)
                Text(statusSubtitle)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .lineLimit(2)
            }

            HStack(spacing: 8) {
                Circle()
                    .fill(controller.state.isConnected ? Color.green : Color.secondary.opacity(0.5))
                    .frame(width: 8, height: 8)
                Text(connectionTitle)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .background(Color.primary.opacity(0.06), in: Capsule())
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 22)
        .padding(.horizontal, 16)
        .frostedCard(cornerRadius: 24)
    }

    private var connectionTitle: String {
        switch controller.state {
        case .connected: return "已连接"
        case .connecting: return controller.isAutoReconnecting ? "正在自动重连…" : "正在连接…"
        case .failed: return "连接失败"
        case .disconnected: return "未连接"
        }
    }

    private var statusSubtitle: String {
        switch controller.state {
        case .connected:
            var parts: [String] = []
            let model = controller.connectedModelNumber.isEmpty ? controller.modelName : controller.connectedModelNumber
            if !model.isEmpty, model != controller.displayName { parts.append(model) }
            if !controller.firmwareVersion.isEmpty { parts.append("固件 \(controller.firmwareVersion)") }
            if !controller.protocolVersion.isEmpty { parts.append("协议 \(controller.protocolVersion)") }
            return parts.isEmpty ? "控制会话已打开" : parts.joined(separator: " · ")
        case .connecting:
            if controller.handshake.awaitingReply { return "正在等待耳机确认控制协议" }
            if controller.isAutoReconnecting {
                let reason = controller.lastDisconnectReason
                let detail = reason.isEmpty ? "等待耳机可用" : reason
                return "第 \(max(1, controller.reconnectAttempt)) 次 · \(detail)"
            }
            return "正在打开控制会话"
        case .failed(let message):
            return message
        case .disconnected:
            if controller.manualDisconnect { return "已手动断开，点下方「连接」可恢复控制" }
            return controller.autoConnect
                ? "打开耳机后将自动连接，也可以手动连接"
                : "自动连接已关闭，可在下方手动连接"
        }
    }

    // MARK: - 未连接时的可用耳机

    private var accessoriesCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("可用耳机").font(.headline)
                Spacer()
                Button {
                    controller.refreshAccessories()
                } label: {
                    Image(systemName: "arrow.clockwise").font(.subheadline)
                }
                .foregroundStyle(.secondary)
                .accessibilityLabel("刷新耳机列表")
            }
            if controller.accessories.isEmpty {
                Text("没有发现已连接的 Sony 耳机。请先在系统「设置 → 蓝牙」中连接耳机，并退出 Sony Sound Connect，再回到这里刷新。")
                    .font(.footnote).foregroundStyle(.secondary)
            } else {
                ForEach(Array(controller.accessories.enumerated()), id: \.element.id) { index, info in
                    HStack(spacing: 10) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(info.modelNumber.isEmpty ? info.name : info.modelNumber)
                                .font(.subheadline.weight(.semibold))
                            Text(info.supportsMDR
                                 ? "\(info.name) · 支持控制协议"
                                 : "未声明 Sony 控制协议，无法控制")
                                .font(.caption)
                                .foregroundStyle(info.supportsMDR ? Color.secondary : Color.orange)
                        }
                        Spacer(minLength: 8)
                        Button(controller.state == .connecting ? "连接中…" : "连接") {
                            controller.connect(info)
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                        .disabled(!info.supportsMDR || controller.state == .connecting)
                    }
                    .padding(.vertical, 3)
                    if index < controller.accessories.count - 1 { Divider() }
                }
            }
        }
        .padding(16)
        .frostedCard(cornerRadius: 22)
    }

    // MARK: - 连接设置

    private var connectionCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("连接设置").font(.headline)
            Toggle(isOn: Binding(get: { controller.autoConnect }, set: { controller.setAutoConnect($0) })) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("自动连接").font(.subheadline.weight(.medium))
                    Text("回到前台或耳机重新可用时自动重连")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            if controller.state == .connecting {
                Divider()
                Button("取消连接", role: .cancel) { controller.disconnect() }
                    .font(.subheadline)
            } else if controller.state.isConnected {
                Divider()
                HStack(spacing: 12) {
                    Button {
                        controller.refreshStatus()
                    } label: {
                        Label("刷新状态", systemImage: "arrow.clockwise")
                    }
                    Spacer()
                    Button(role: .destructive) {
                        controller.disconnect()
                    } label: {
                        Label("断开", systemImage: "xmark.circle")
                    }
                }
                .font(.subheadline)
                .buttonStyle(.plain)
            }
            Divider()
            NavigationLink {
                HeadphoneDiagnosticsView()
            } label: {
                HStack {
                    Label("诊断与连接说明", systemImage: "stethoscope")
                        .font(.subheadline)
                    Spacer()
                    Image(systemName: "chevron.right")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.tertiary)
                }
            }
            .buttonStyle(.plain)
        }
        .padding(16)
        .frostedCard(cornerRadius: 22)
    }
}

// MARK: - 降噪控制卡片（独立持有滑块状态，拖动时不影响页面其他部分）

private struct NoiseControlCard: View {
    @State private var controller = SonyHeadphoneController.shared
    @State private var ambientDraft: Double = 10
    @State private var ambientEditing = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("降噪与环境声").font(.headline)
                Spacer()
                if let noise = controller.noise {
                    Text(noise.mode.title).font(.caption).foregroundStyle(.secondary)
                }
            }
            if let noise = controller.noise {
                Picker("模式", selection: noiseModeBinding) {
                    ForEach(MDRNoiseMode.allCases) { mode in
                        Text(mode.title).tag(mode)
                    }
                }
                .pickerStyle(.segmented)
                if noise.mode == .ambient {
                    Divider()
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text("环境声等级").font(.subheadline)
                            Spacer()
                            Text("\(Int(ambientDraft)) / 20")
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                        Slider(value: $ambientDraft, in: 0...20, step: 1) { editing in
                            if editing {
                                ambientEditing = true
                            } else {
                                ambientEditing = false
                                controller.setAmbientLevel(Int(ambientDraft))
                            }
                        }
                    }
                    Divider()
                    Toggle("关注语音", isOn: Binding(
                        get: { noise.voiceFocus },
                        set: { controller.setVoiceFocus($0) }
                    ))
                    .font(.subheadline)
                }
            } else {
                HStack(spacing: 8) {
                    ProgressView()
                    Text("正在读取耳机状态…").font(.footnote).foregroundStyle(.secondary)
                }
            }
        }
        .padding(16)
        .frostedCard(cornerRadius: 22)
        .onAppear {
            if let noise = controller.noise, !ambientEditing {
                ambientDraft = Double(noise.ambientLevel)
            }
        }
        .onChange(of: controller.noise) { _, newValue in
            if let newValue, !ambientEditing {
                ambientDraft = Double(newValue.ambientLevel)
            }
        }
    }

    private var noiseModeBinding: Binding<MDRNoiseMode> {
        Binding(
            get: { controller.noise?.mode ?? .off },
            set: { controller.setNoiseMode($0) }
        )
    }
}

// MARK: - 均衡器卡片

private struct EqualizerCard: View {
    @State private var controller = SonyHeadphoneController.shared
    @State private var refreshID = 0
    @State private var waitedForResponse = false

    private var eq: HeadphoneEqualizer { controller.equalizer }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("均衡器").font(.headline)
                Spacer()
                if let current = eq.current {
                    Text(eq.name(for: current))
                        .font(.subheadline).foregroundStyle(.secondary)
                }
                Button {
                    waitedForResponse = false
                    refreshID += 1
                    controller.refreshEqualizer()
                } label: {
                    Image(systemName: "arrow.clockwise")
                        .frame(width: 36, height: 36)
                }
                .disabled(eq.pending != nil)
                .accessibilityLabel("刷新均衡器")
            }

            if !eq.presets.isEmpty {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 90), spacing: 8)], spacing: 8) {
                    ForEach(eq.presets) { preset in
                        presetButton(preset)
                    }
                }
                .disabled(eq.pending != nil || eq.available == false)
            }

            Group {
                if eq.available == false {
                    Text("耳机当前无法使用均衡器，请稍后刷新。")
                } else if let pending = eq.pending {
                    Text("正在切换至「\(eq.name(for: pending))」…")
                } else if eq.timedOut {
                    Text("耳机未确认切换，已保留上次读取的状态。请刷新或重试。")
                        .foregroundStyle(.orange)
                } else if eq.presets.isEmpty {
                    if eq.receivedCapability {
                        Text("耳机未提供可切换的预设。")
                    } else if waitedForResponse {
                        Text("未收到预设列表，请刷新重试。部分耳机不支持此功能。")
                    } else {
                        HStack {
                            ProgressView().controlSize(.small)
                            Text("正在读取预设…")
                        }
                    }
                }
            }
            .font(.footnote)
            .foregroundStyle(.secondary)
        }
        .padding(16)
        .frostedCard(cornerRadius: 22)
        .task(id: refreshID) {
            do { try await Task.sleep(for: .seconds(3)) } catch { return }
            waitedForResponse = true
        }
    }

    private func presetButton(_ preset: MDREqPreset) -> some View {
        let selected = eq.current == preset.id
        return Button {
            controller.setEqPreset(preset.id)
        } label: {
            HStack(spacing: 4) {
                if eq.pending == preset.id {
                    ProgressView().controlSize(.mini)
                } else if selected {
                    Image(systemName: "checkmark").font(.caption.bold())
                }
                Text(preset.displayName)
                    .font(.subheadline.weight(.medium))
                    .multilineTextAlignment(.center)
            }
            .frame(maxWidth: .infinity, minHeight: 44)
            .background(selected ? Color.accentColor.opacity(0.15) : Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 14))
            .foregroundStyle(selected ? Color.accentColor : Color.primary)
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

// MARK: - 电量卡片

private struct BatteryCard: View {
    @State private var controller = SonyHeadphoneController.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("电量").font(.headline)
            if let battery = controller.battery, hasAnyBattery(battery) {
                if battery.leftLevel != nil || battery.rightLevel != nil {
                    if let left = battery.leftLevel {
                        batteryRow(title: "左耳", level: left, charging: battery.leftCharging)
                    }
                    if let right = battery.rightLevel {
                        batteryRow(title: "右耳", level: right, charging: battery.rightCharging)
                    }
                    if let caseLevel = battery.caseLevel {
                        batteryRow(title: "充电盒", level: caseLevel, charging: .notCharging)
                    }
                } else {
                    if let single = battery.singleLevel {
                        batteryRow(title: "耳机", level: single, charging: battery.singleCharging)
                    }
                    if let caseLevel = battery.caseLevel {
                        batteryRow(title: "充电盒", level: caseLevel, charging: .notCharging)
                    }
                }
            } else {
                HStack(spacing: 8) {
                    ProgressView()
                    Text("正在读取电量…").font(.footnote).foregroundStyle(.secondary)
                }
            }
        }
        .padding(16)
        .frostedCard(cornerRadius: 22)
    }

    private func hasAnyBattery(_ battery: MDRBatteryState) -> Bool {
        battery.singleLevel != nil || battery.leftLevel != nil
            || battery.rightLevel != nil || battery.caseLevel != nil
    }

    private func batteryRow(title: String, level: Int, charging: MDRBatteryState.Charging) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 6) {
                Text(title).font(.subheadline)
                if charging == .charging || charging == .charged {
                    Image(systemName: charging.symbolName)
                        .font(.caption)
                        .foregroundStyle(.green)
                }
                Spacer()
                Text("\(level)%").font(.subheadline.weight(.semibold).monospacedDigit())
            }
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule().fill(Color.primary.opacity(0.08))
                    Capsule()
                        .fill(level <= 20 ? Color.red : Color.green)
                        .frame(width: max(4, geo.size.width * CGFloat(max(0, min(100, level))) / 100))
                }
            }
            .frame(height: 6)
        }
    }
}

// MARK: - 使用数据摘要卡片（后台汇总，避免首页卡顿）

private struct HomeUsageCard: View {
    let onOpenUsage: () -> Void

    @Query(sort: \ArchiveRecord.timestamp, order: .reverse) private var records: [ArchiveRecord]
    @Query(sort: \ArchiveDevice.name) private var devices: [ArchiveDevice]
    @State private var totals: UsageAnalytics.OverallTotals?

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("使用数据").font(.headline)
                Spacer()
                if let totals, totals.sessionCount > 0 {
                    Button {
                        onOpenUsage()
                    } label: {
                        Text("全部数据").font(.caption.weight(.medium))
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(.secondary)
                }
            }
            if let totals {
                if totals.sessionCount == 0 {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("尚未导入耳机使用数据").font(.subheadline.weight(.medium))
                        Text("导入 Sound Connect 数据包或同步云端备份后，这里会显示累计使用情况。")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                } else {
                    VStack(alignment: .leading, spacing: 3) {
                        Text("累计使用时长").font(.caption).foregroundStyle(.secondary)
                        Text(ArchiveFormat.minutes(totals.totalMinutes))
                            .font(.system(size: 32, weight: .semibold, design: .rounded))
                            .contentTransition(.numericText())
                            .lineLimit(1)
                            .minimumScaleFactor(0.6)
                    }
                    HStack(spacing: 0) {
                        usageStat("使用次数", value: "\(totals.sessionCount) 次")
                        Divider().frame(height: 26)
                        usageStat("使用天数", value: "\(totals.activeDays) 天")
                        if let last = totals.lastUsed {
                            Divider().frame(height: 26)
                            usageStat("最近使用", value: ArchiveFormat.relativeDay(last))
                        }
                    }
                }
            } else {
                HStack(spacing: 8) {
                    ProgressView()
                    Text("正在汇总使用数据…").font(.footnote).foregroundStyle(.secondary)
                }
            }
            Button {
                onOpenUsage()
            } label: {
                HStack {
                    Label("查看耳机使用数据", systemImage: "chart.bar.xaxis")
                    Spacer()
                    Image(systemName: "chevron.right")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.tertiary)
                }
                .font(.subheadline.weight(.medium))
                .foregroundStyle(.primary)
                .padding(.vertical, 11)
                .padding(.horizontal, 14)
                .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            }
            .buttonStyle(.plain)
        }
        .padding(16)
        .frostedCard(cornerRadius: 22)
        .task(id: records.count) {
            await loadTotals()
        }
    }

    private func usageStat(_ title: String, value: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(value)
                .font(.subheadline.weight(.semibold).monospacedDigit())
                .lineLimit(1)
                .minimumScaleFactor(0.7)
            Text(title).font(.caption2).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 4)
    }

    @MainActor
    private func loadTotals() async {
        let values = records
            .filter { $0.timestamp > .distantPast && ($0.metric == "duration" || $0.metric == "usage_day") }
            .map {
                UsageAnalytics.RecordValue(timestamp: $0.timestamp, deviceID: $0.deviceID,
                                           deviceName: $0.deviceName, category: $0.category,
                                           metric: $0.metric, value: $0.value)
            }
        let deviceValues = devices.map { UsageAnalytics.DeviceValue(id: $0.deviceID, name: $0.name) }
        let result = await Task.detached(priority: .userInitiated) {
            UsageAnalytics.buildOverallTotals(records: values, devices: deviceValues)
        }.value
        totals = result
    }
}
