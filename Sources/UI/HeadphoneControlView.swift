import SwiftUI

/// Sony 耳机连接与控制：通过 External Accessory（iAP2）+ MDR v2 协议读取电量、降噪状态并切换模式。
struct HeadphoneControlView: View {
    @State private var controller = SonyHeadphoneController.shared
    @State private var ambientDraft: Double = 10
    @State private var ambientEditing = false

    var body: some View {
        List {
            Section {
                HStack(spacing: 12) {
                    Image(systemName: controller.state.isConnected ? "headphones.circle.fill" : "headphones.circle")
                        .font(.title2)
                        .foregroundStyle(controller.state.isConnected ? .green : .secondary)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(controller.state.isConnected ? controller.connectedName : controller.state.title)
                            .font(.headline)
                        if controller.state.isConnected {
                            Text(statusSubtitle)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            } header: {
                Text("连接状态")
            } footer: {
                Text("iOS 不允许第三方 App 直接使用蓝牙串口，这里与 Sound Connect 一样走 Sony 的 iAP2 协议（jp.co.sony.songpal.mdr.link2）。同一时间只能有一个 App 占用控制会话，使用前请先退出 Sony Sound Connect；耳机需先在系统「设置 → 蓝牙」中连接。")
            }

            Section("可用耳机") {
                if controller.accessories.isEmpty {
                    Text("没有发现已连接的 Sony 耳机。请先在系统蓝牙中连接耳机，再回到这里下拉刷新。")
                        .font(.footnote).foregroundStyle(.secondary)
                } else {
                    ForEach(controller.accessories) { info in
                        accessoryRow(info)
                    }
                }
                if controller.state.isConnected {
                    Button("断开控制会话", role: .destructive) {
                        controller.disconnect()
                    }
                }
            }

            if controller.state.isConnected {
                Section("降噪控制") {
                    if let noise = controller.noise {
                        Picker("模式", selection: noiseModeBinding) {
                            ForEach(MDRNoiseMode.allCases) { mode in
                                Text(mode.title).tag(mode)
                            }
                        }
                        .pickerStyle(.segmented)
                        if noise.mode == .ambient {
                            VStack(alignment: .leading, spacing: 6) {
                                HStack {
                                    Text("环境声等级")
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
                            Toggle("关注语音", isOn: Binding(
                                get: { noise.voiceFocus },
                                set: { controller.setVoiceFocus($0) }
                            ))
                        }
                    } else {
                        HStack(spacing: 8) {
                            ProgressView()
                            Text("正在读取耳机状态…").font(.footnote).foregroundStyle(.secondary)
                        }
                    }
                }

                Section("电量") {
                    batteryRows
                }
            }

            Section("诊断日志") {
                if controller.log.isEmpty {
                    Text("暂无日志").font(.footnote).foregroundStyle(.secondary)
                } else {
                    ForEach(Array(controller.log.suffix(30).enumerated()), id: \.offset) { _, line in
                        Text(line).font(.caption2.monospaced()).foregroundStyle(.secondary)
                    }
                }
                Button("清空日志") { controller.clearLog() }
                    .font(.footnote)
            }
        }
        .navigationTitle("耳机连接与控制")
        .navigationBarTitleDisplayMode(.inline)
        .refreshable { controller.refreshAccessories() }
        .onAppear {
            controller.refreshAccessories()
            if let noise = controller.noise { ambientDraft = Double(noise.ambientLevel) }
        }
        .onChange(of: controller.noise) { _, newValue in
            if let newValue, !ambientEditing { ambientDraft = Double(newValue.ambientLevel) }
        }
    }

    private var statusSubtitle: String {
        var parts: [String] = []
        if !controller.modelName.isEmpty { parts.append(controller.modelName) }
        if !controller.firmwareVersion.isEmpty { parts.append("固件 \(controller.firmwareVersion)") }
        if !controller.protocolVersion.isEmpty { parts.append("协议 \(controller.protocolVersion)") }
        return parts.isEmpty ? "控制会话已打开" : parts.joined(separator: " · ")
    }

    private var noiseModeBinding: Binding<MDRNoiseMode> {
        Binding(
            get: { controller.noise?.mode ?? .off },
            set: { controller.setNoiseMode($0) }
        )
    }

    @ViewBuilder
    private func accessoryRow(_ info: SonyHeadphoneController.AccessoryInfo) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                Text(info.name).font(.subheadline.weight(.semibold))
                Spacer(minLength: 8)
                if controller.state.isConnected && controller.connectedName == info.name {
                    Text("已连接").font(.caption).foregroundStyle(.green)
                } else {
                    Button("连接") {
                        controller.connect(info)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(!info.supportsMDR)
                }
            }
            Text(info.supportsMDR ? "支持 Sony 控制协议" : "未声明 Sony 控制协议，无法控制")
                .font(.caption)
                .foregroundStyle(info.supportsMDR ? Color.secondary : Color.orange)
            if !info.protocols.isEmpty {
                Text(info.protocols.joined(separator: "、"))
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                    .lineLimit(2)
            }
        }
        .padding(.vertical, 2)
    }

    @ViewBuilder
    private var batteryRows: some View {
        if let battery = controller.battery {
            if let single = battery.singleLevel {
                LabeledContent("电量", value: "\(single)%")
            }
            if let left = battery.leftLevel {
                LabeledContent("左耳", value: "\(left)%")
            }
            if let right = battery.rightLevel {
                LabeledContent("右耳", value: "\(right)%")
            }
            if let caseLevel = battery.caseLevel {
                LabeledContent("充电盒", value: "\(caseLevel)%")
            }
            if battery.singleLevel == nil && battery.leftLevel == nil && battery.rightLevel == nil && battery.caseLevel == nil {
                Text("耳机尚未返回电量数据").font(.footnote).foregroundStyle(.secondary)
            }
        } else {
            Text("正在读取电量…").font(.footnote).foregroundStyle(.secondary)
        }
    }
}
