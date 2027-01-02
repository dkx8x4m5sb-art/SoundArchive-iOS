import SwiftUI
import AVFAudio

struct EQAudition {
    static func choices(_ eq: HeadphoneEqualizer) -> [MDREqPreset] {
        guard let current = eq.current, eq.available != false,
              eq.presets.contains(where: { $0.id == current }) else { return [] }
        return eq.presets.filter { (0x10...0x17).contains($0.id) && $0.id != current }
    }
}

struct ExternalListening: View {
    let lab: SpatialLab
    @State private var controller = SonyHeadphoneController.shared
    @State private var selected: MDREqPreset?
    @State private var change: GATTChange?
    private struct GATTChange { let target: Bool; let route: String }
    @State private var restoring = false
    @AppStorage("SpatialLab.eqReturn.v1") private var saved = [String:Int]().encodedEQ
    private var eq: HeadphoneEqualizer { controller.equalizer }
    private var device: String? {
        guard controller.state.isConnected,
              let port = AVAudioSession.sharedInstance().currentRoute.outputs.first,
              [.bluetoothA2DP, .bluetoothLE].contains(port.portType),
              !port.uid.isEmpty, SonyModel.name(port.portName) == controller.displayName ||
                port.portName == controller.connectedName else { return nil }
        return port.uid
    }
    private var snapshots: [String:Int] {
        (try? JSONDecoder().decode([String:Int].self, from: saved)) ?? [:]
    }
    private var previous: UInt8? {
        guard let device, let value = snapshots[device] else { return nil }
        return UInt8(exactly: value)
    }
    private func mark(_ value: UInt8?) {
        guard let device else { return }
        var all = snapshots
        all[device] = value.map { Int($0) }
        saved = all.encodedEQ
    }
    private func confirmRestore() {
        if restoring, let previous, eq.pending == nil, eq.current == previous, !eq.timedOut {
            mark(nil)
            restoring = false
        }
    }

    @ViewBuilder private func gattControls(route: String) -> some View {
        let state = controller.gatt
        Button(state.reading ? "读取中…" : "读取 Sony GATT 状态", systemImage: "arrow.clockwise") {
            lab.clearDiagnostic()
            controller.readGATT(route: route)
        }
        .disabled(state.busy || lab.loading)
        if let enabled = state.enabled {
            Button {
                change = GATTChange(target: !enabled, route: route)
            } label: {
                LabeledContent("Sony GATT 连接", value: state.pending != nil ? "核对中…" : (enabled ? "已开启" : "已关闭"))
            }
            .disabled(!state.canChange || lab.loading)
            .confirmationDialog("更改耳机的 GATT 设置？", isPresented: Binding(
                get: { change != nil }, set: { if !$0 { change = nil } }), presenting: change) { choice in
                Button(choice.target ? "开启 Sony GATT" : "关闭 Sony GATT") {
                    guard device == choice.route, !lab.active, !lab.probing,
                          controller.gatt.enabled == !choice.target else { return }
                    lab.clearDiagnostic()
                    controller.changeGATT(to: choice.target, route: choice.route)
                }
                Button("取消", role: .cancel) {}
            } message: { _ in
                Text("此设置会保留在耳机中，可能断开连接或影响语音助手、触控和音质选项。开启不保证能获得头追。重新连接并检测后可在这里切回原设置。")
            }
        }
        if !state.replies.isEmpty {
            Text("设置后回读 · " + state.replies.map { $0 ? "开" : "关" }.joined(separator: " → "))
                .font(.footnote).foregroundStyle(.secondary)
        }
        if !state.message.isEmpty {
            Text(state.message).font(.footnote).foregroundStyle(state.needsHelp ? Color.orange : Color.secondary)
        }
        if state.needsHelp {
            Text("无需反复切换。退出本 App，在 Sony | Sound Connect 的「我的设备 → 设备设置 → 系统」检查「服务链接」，关闭后返回这里只读取状态。服务链接与此开关是否同步以回读为准。")
                .font(.footnote).foregroundStyle(.secondary)
            Link("Sony 服务链接说明", destination: URL(string: "https://www.sony.com/electronics/support/articles/00298369")!)
        }
    }

    @ViewBuilder private var gestureTest: some View {
        let test = controller.gestures
        if test.busy {
            Button("结束动作测试", systemImage: "stop.circle") { controller.stopGestures() }
                .disabled(test.phase == .stopping)
        } else if device != nil, controller.displayName == SonyModel.xm5,
                  controller.settings.functions.contains(0xff) {
            Button("点头与摇头测试", systemImage: "person.wave.2") { controller.startGestures() }
                .disabled(lab.probing || lab.loading || lab.active || controller.labBusy)
            Text("戴好双耳，正视前方，交替点头和摇头。无需来电，20 秒后自动请求结束。动作事件不提供连续转头角度。")
                .font(.footnote).foregroundStyle(.secondary)
            if !controller.gestureNotice.isEmpty {
                Text(controller.gestureNotice).font(.footnote).foregroundStyle(.secondary)
            }
        } else {
            Text("点头与摇头测试需要连接 WF-1000XM5 控制通道、选为音频输出，并由耳机报告动作训练能力。")
                .font(.footnote).foregroundStyle(.secondary)
        }
        if test.phase != .idle {
            VStack(alignment: .leading, spacing: 8) {
                Text(test.status).font(.subheadline)
                HStack {
                    Text("点头 \(test.nods) 次")
                    Spacer()
                    Text("摇头 \(test.shakes) 次")
                }.font(.headline).monospacedDigit()
                Text(test.lastAction.isEmpty ? "尚未收到动作事件" : "最近动作 · " + test.lastAction)
                    .font(.footnote).foregroundStyle(.secondary)
            }
            if !test.busy { ShareLink("分享动作测试结果", item: test.report) }
        }
    }

    var body: some View {
        Section {
            LabeledContent("音频输出", value: lab.outputName)
            DisclosureGroup("Apple Music 杜比全景声") {
                Text("在 iPhone「设置 → App → 音乐 → 杜比全景声」选择「始终打开」。播放支持的歌曲，在播放页核对 Dolby Atmos 标志。已下载的立体声版本可能需要重新下载。")
                Link("Apple 官方说明", destination: URL(string: "https://support.apple.com/zh-cn/109354")!)
            }
            if let device, !lab.probing, !lab.active, controller.displayName == SonyModel.xm5,
               controller.settings.functions.contains(0xB2) {
                gattControls(route: device).disabled(controller.gestures.busy)
            }
            if lab.renderer == .system || lab.mode != .headphones {
                TrackerOptions(lab: lab)
            }
            Button(lab.probing ? "检测中，请左右转头…" : "检测耳机传感器直连", systemImage: "gyroscope") {
                lab.probe()
            }.disabled(lab.probing || lab.active || lab.loading || controller.labBusy)
            Text("检测时会通过已连接的 WF-1000XM5 控制通道读取蓝牙连接和传感器优化状态，不更改这两项设置。")
                .font(.footnote).foregroundStyle(.secondary)
            if !lab.diagnostic.isEmpty && !lab.active {
                Text("上次检测\n" + lab.diagnostic).font(.footnote).textSelection(.enabled)
                if !lab.probing { ShareLink("分享脱敏检测结果", item: lab.diagnostic) }
            }
            gestureTest
            DisclosureGroup("耳机硬件 EQ 试听") {
                if device != nil, let current = eq.current {
                    LabeledContent("耳机当前预设", value: eq.name(for: current))
                    ForEach(EQAudition.choices(eq)) { option in
                        Button(option.displayName) { selected = option }
                            .disabled(eq.pending != nil || eq.timedOut)
                    }
                    if let previous {
                        Button("恢复「\(eq.name(for: previous))」") {
                            restoring = true
                            if eq.current == previous { confirmRestore() }
                            else { controller.setEqPreset(previous) }
                        }.disabled(eq.pending != nil || eq.timedOut || eq.available == false ||
                                   !eq.presets.contains(where: { $0.id == previous }))
                    }
                    if eq.pending != nil { Text("等待耳机确认…") }
                    if eq.timedOut { Button("未确认，重新读取") { controller.refreshEqualizer() } }
                } else {
                    Text("请将已连接控制通道的 Sony 耳机选为蓝牙输出，等待读取均衡器。")
                    Button("刷新均衡器") { controller.refreshEqualizer() }.disabled(!controller.state.isConnected)
                }
                Text("仅切换耳机内置预设，影响所有播放应用。试听后请点恢复。EQ 改变音色，不能开启动态头部追踪。")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            .onChange(of: eq.pending) { _, _ in confirmRestore() }
            .onChange(of: lab.outputName) { _, _ in selected = nil; restoring = false }
            .confirmationDialog("切换耳机预设？", isPresented: Binding(get: { selected != nil }, set: { if !$0 { selected = nil } }), presenting: selected) { option in
                Button("试听「\(option.displayName)」") {
                    guard device != nil, let current = eq.current, eq.pending == nil, !eq.timedOut,
                          EQAudition.choices(eq).contains(option) else { return }
                    restoring = false
                    if previous == nil { mark(current) }
                    controller.setEqPreset(option.id)
                }
                Button("取消", role: .cancel) {}
            } message: { _ in Text("首次试听会记住当前预设，离开页面后耳机仍会保留试听效果。") }
        } header: { Text("耳机直连与其他播放器") } footer: {
            Text("硬件 EQ 可用于外部播放器。App 内分层与双耳渲染仅用于本地文件和试听声。")
        }
    }
}

private extension Dictionary where Key == String, Value == Int {
    var encodedEQ: Data { (try? JSONEncoder().encode(self)) ?? Data() }
}


struct TrackerOptions: View {
    let lab: SpatialLab

    var body: some View {
        Toggle("同时尝试蓝牙 HID 直连", isOn: Binding(get: { lab.bluetoothMotion }, set: { lab.bluetoothMotion = $0 }))
            .disabled(lab.active || lab.probing)
        if lab.bluetoothMotion {
            Toggle("主动请求陀螺仪上报", isOn: Binding(get: { lab.activateTracker }, set: { lab.activateTracker = $0 }))
                .disabled(lab.active || lab.probing)
            Text("开启后，仅对已验证并处于关闭状态的标准头追接口请求供电并按耳机支持的最短间隔上报。结束时尝试恢复，若意外断开请重新连接耳机。")
                .font(.footnote).foregroundStyle(.secondary)
            Toggle("未找到时搜索 WF-1000XM5 广播", isOn: Binding(get: { lab.searchTracker }, set: { lab.searchTracker = $0 }))
                .disabled(lab.active || lab.probing)
            Text("开启后，本次运行会记住同一音频输出上读到的配件。系统未列出耳机时，先只读重连，失败再搜索 6 秒。请确保附近只有这一副同型号耳机。历史重连和广播连接均不发送启动命令。")
                .font(.footnote).foregroundStyle(.secondary)
        }
    }
}
