import SwiftUI
import SwiftData

struct HeadphoneHomeView: View {
    let onOpenUsage: () -> Void
    @State private var controller = SonyHeadphoneController.shared

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                DeviceHero(model: controller.displayName, state: controller.state, colorCode: controller.artworkColor,
                           battery: controller.battery, detail: statusDetail, showArtwork: controller.hasArtwork)
                if controller.state.isConnected {
                    NoiseControlCard()
                    EqualizerCard()
                    NavigationLink {
                        DeviceSettingsView()
                    } label: {
                        HStack {
                            Label("所有设备设置", systemImage: "slider.horizontal.3")
                            Spacer()
                            Image(systemName: "chevron.right").foregroundStyle(.secondary)
                        }.padding(18).frostedCard()
                    }.buttonStyle(.plain)
                } else {
                    accessoriesCard
                }
                NavigationLink {
                    SpatialLabView()
                } label: {
                    HStack(spacing: 12) {
                        Image(systemName: "waveform.circle.fill").font(.title).foregroundStyle(Color.accentColor)
                        VStack(alignment: .leading, spacing: 3) {
                            Text("空间音频实验室").font(.headline)
                            Text("头部追踪、声部分离与系统播放").font(.subheadline).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Image(systemName: "chevron.right").font(.caption.bold()).foregroundStyle(.tertiary)
                    }.padding(18).frostedCard(cornerRadius: 22)
                }.buttonStyle(.plain)
                HomeUsageCard(onOpenUsage: onOpenUsage)
                connectionCard
            }
            .padding(.horizontal, 18)
            .padding(.bottom, 24)
            .frame(maxWidth: 650)
            .frame(maxWidth: .infinity)
        }
        .background(Color(uiColor: .systemGroupedBackground))
        .navigationTitle(controller.displayName)
        .navigationBarTitleDisplayMode(.large)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    Button("刷新状态", systemImage: "arrow.clockwise") { controller.handleForeground() }
                    NavigationLink {
                        HeadphoneDiagnosticsView()
                    } label: {
                        Label("连接诊断", systemImage: "stethoscope")
                    }
                    if controller.state.isConnected {
                        Button("断开控制", systemImage: "xmark.circle", role: .destructive) { controller.disconnect() }
                    }
                } label: {
                    Image(systemName: "ellipsis")
                }.accessibilityLabel("设备操作")
            }
        }
        .refreshable { controller.handleForeground() }
        .onAppear { controller.handleForeground() }
    }

    private var statusDetail: String {
        switch controller.state {
        case .connected: return ""
        case .connecting:
            if controller.handshake.awaitingReply { return "正在等待耳机回应" }
            if controller.isAutoReconnecting {
                return "重连第 \(controller.reconnectAttempt) 次 · \(controller.lastDisconnectReason)"
            }
            return "正在打开控制通道"
        case .failed(let message): return message
        case .disconnected:
            if controller.manualDisconnect { return "已手动断开，请选择耳机重新连接。" }
            return controller.autoConnect ? "耳机可用时自动连接" : "请选择耳机连接"
        }
    }

    private var accessoriesCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Label("可用耳机", systemImage: "headphones").font(.headline)
                Spacer()
                if controller.state == .connecting {
                    Button("取消连接") { controller.disconnect() }
                } else {
                    Button("刷新") { controller.refreshAccessories() }
                }
            }
            .frame(minHeight: 36)
            if controller.accessories.isEmpty {
                Text("请先在「设置」的蓝牙页面连接耳机，再退出 Sony Sound Connect，返回这里刷新。")
                    .font(.subheadline).foregroundStyle(.secondary)
            } else {
                ForEach(controller.accessories) { info in
                    Divider()
                    HStack {
                        VStack(alignment: .leading) {
                            Text(SonyModel.name(info.modelNumber, info.name)).font(.body.weight(.medium))
                            if !info.supportsMDR {
                                Text("此配件不支持 Sony 控制协议").font(.caption).foregroundStyle(.secondary)
                            }
                        }
                        Spacer()
                        Button("连接") { controller.connect(info) }
                            .buttonStyle(.borderedProminent)
                            .disabled(!info.supportsMDR || controller.state == .connecting)
                    }
                }
            }
        }.padding(18).frostedCard(cornerRadius: 22)
    }

    private var connectionCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            Toggle("自动连接", isOn: Binding(get: { controller.autoConnect }, set: { value in controller.setAutoConnect(value) }))
            if controller.state.isConnected && !controller.firmwareVersion.isEmpty {
                Divider()
                LabeledContent("固件版本", value: controller.firmwareVersion)
            }
            Divider()
            NavigationLink {
                HeadphoneDiagnosticsView()
            } label: {
                HStack {
                    Text("诊断与连接说明")
                    Spacer()
                    Image(systemName: "chevron.right").font(.caption.bold()).foregroundStyle(.tertiary)
                }.contentShape(Rectangle()).frame(minHeight: 36)
            }.buttonStyle(.plain)
        }.padding(18).frostedCard(cornerRadius: 22)
    }
}

struct DeviceHero: View {
    let model: String
    let state: SonyHeadphoneController.ConnectionState
    let colorCode: UInt8?
    let battery: MDRBatteryState?
    let detail: String
    var showArtwork = true

    var body: some View {
        VStack(spacing: 14) {
            if showArtwork {
                HeadphoneArtwork(model: model, colorCode: colorCode, battery: battery)
                .frame(height: model == SonyModel.xm5 ? 143 : 112)
                .opacity(state.isConnected ? 1 : 0.65)
                .frame(maxWidth: .infinity)
            }
            VStack(spacing: 5) {
                HStack(spacing: 6) {
                    if state == .connecting { ProgressView().controlSize(.small) }
                    else { Circle().fill(state.isConnected ? Color.green : .secondary).frame(width: 8, height: 8) }
                    Text(status).font(.subheadline.weight(.medium))
                }
                if !detail.isEmpty {
                    Text(detail).multilineTextAlignment(.center).font(.footnote).foregroundStyle(.secondary)
                }
            }
            if state.isConnected {
                if let battery {
                    HStack(alignment: .top, spacing: 10) {
                        if battery.hasEarbudReport {
                            power("左耳", battery.connectedLeft, battery.leftCharging, online: battery.leftOnline)
                            power("右耳", battery.connectedRight, battery.rightCharging, online: battery.rightOnline)
                        } else if let level = battery.singleLevel {
                            power("耳机", level, battery.singleCharging)
                        }
                        if let level = battery.caseLevel { power("充电盒", level, battery.caseCharging) }
                    }
                } else {
                    Text("等待读取电量").font(.footnote).foregroundStyle(.secondary)
                }
            }
        }.padding(.bottom, 4)
    }

    private var status: String {
        if case .failed = state { return "连接失败" }
        return state.title
    }

    private func power(_ title: String, _ level: Int?, _ charging: MDRBatteryState.Charging, online: Bool? = nil) -> some View {
        VStack(spacing: 4) {
            Text(title).font(.caption).foregroundStyle(.secondary)
            if let level {
                HStack(spacing: 5) {
                    Image(systemName: charging == .charging ? "battery.100.bolt" : "battery.\(batteryIcon(level))")
                        .foregroundStyle(level <= 20 && charging != .charging ? Color.red : Color.green)
                        .accessibilityHidden(true)
                    Text("\(level)%").font(.body.weight(.semibold).monospacedDigit())
                }
                .lineLimit(1).minimumScaleFactor(0.75)
                .accessibilityLabel("\(level)%\(charging == .charging ? "，充电中" : "")")
            } else {
                Text(online == true ? "读取中" : "未连接").font(.subheadline).foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity)
        .accessibilityElement(children: .combine)
    }

    private func batteryIcon(_ level: Int) -> Int {
        switch level {
        case 0: return 0
        case 1...25: return 25
        case 26...50: return 50
        case 51...75: return 75
        default: return 100
        }
    }
}
// MARK: - 降噪控制卡片（独立持有滑块状态，拖动时不影响页面其他部分）

struct NoiseControlCard: View {
    @State private var controller = SonyHeadphoneController.shared
    @State private var ambientDraft: Double = 10
    @State private var ambientEditing = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Label("噪声控制", systemImage: "waveform").font(.headline)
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

private struct HomeUsageCard: View {
    let onOpenUsage: () -> Void
    @Environment(\.modelContext) private var context
    @Query private var imports: [ImportSession]
    @State private var totals: UsageAnalytics.OverallTotals?
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        Button(action: onOpenUsage) {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Label("使用报告", systemImage: "chart.bar.fill").font(.headline)
                    Spacer()
                    Image(systemName: "chevron.right").font(.caption.bold()).foregroundStyle(.tertiary)
                }
                if let totals, totals.sessionCount > 0 {
                    let layout = typeSize.isAccessibilitySize
                        ? AnyLayout(VStackLayout(alignment: .leading, spacing: 10))
                        : AnyLayout(HStackLayout(alignment: .center, spacing: 12))
                    layout {
                        VStack(alignment: .leading, spacing: 5) {
                            Text(ArchiveFormat.minutes(totals.totalMinutes))
                                .font(.title.bold().monospacedDigit()).fontDesign(.rounded)
                                .lineLimit(1).minimumScaleFactor(0.65)
                            Text("累计 \(totals.activeDays) 天 · \(totals.sessionCount) 次")
                                .font(.subheadline).foregroundStyle(.secondary)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        if let last = totals.lastWeek.last {
                            VStack(alignment: .trailing, spacing: 6) {
                                WeekBars(points: totals.lastWeek)
                                    .frame(width: 88, height: 34)
                                Text("截至 \(ArchiveFormat.shortDay(last.id)) 的 7 天")
                                    .font(.caption2).foregroundStyle(.secondary)
                            }
                        }
                    }
                } else if totals != nil {
                    Text("导入使用记录或从云端恢复，查看使用趋势。")
                        .font(.subheadline).foregroundStyle(.secondary)
                } else { ProgressView().controlSize(.small) }
            }
            .padding(18)
            .frostedCard(cornerRadius: 22)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .task(id: imports.count) {
            let result = try? await ArchiveDataWorker.shared.totals(context.container)
            if !Task.isCancelled { totals = result }
        }
    }
}

private struct WeekBars: View {
    let points: [UsageAnalytics.DailyPoint]

    var body: some View {
        let peak = max(points.map(\.minutes).max() ?? 0, 1)
        GeometryReader { geo in
            HStack(alignment: .bottom, spacing: 4) {
                ForEach(points) { item in
                    RoundedRectangle(cornerRadius: 3, style: .continuous)
                        .fill((item.minutes == 0 ? Color.secondary.opacity(0.22) : Color.accentColor).gradient)
                        .frame(height: max(3, geo.size.height * (item.minutes / peak)))
                }
            }
            .frame(maxHeight: .infinity, alignment: .bottom)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("七天合计")
        .accessibilityValue(ArchiveFormat.minutes(points.reduce(0) { $0 + $1.minutes }))
    }
}
