import SwiftUI
import AVKit
import Combine
import AVFAudio

struct DeviceSettingsView: View {
    @State private var device = SonyHeadphoneController.shared
    @State private var confirm = false
    @State private var target: UInt8 = 0
    @State private var sessionID: UUID?
    private var settings: DeviceSettings { device.settings }
    private var locked: Bool { settings.pending != nil }

    var body: some View {
        List {
            if !device.state.isConnected || (sessionID != nil && device.sessionID != sessionID) {
                ContentUnavailableView("连接已改变", systemImage: "headphones", description: Text("返回首页后重新打开设备设置。"))
            } else {
                if locked { ProgressView("等待耳机确认…") }
                if settings.failed {
                    Text("耳机未确认修改，已重新读取。请核对设置。").font(.footnote).foregroundStyle(.secondary)
                }
                Section("降噪与环境声") {
                    NoiseControlCard().listRowInsets(EdgeInsets())
                    switchRow("智能免摘", .chat)
                }
                Section("音质与音量") {
                    EqualizerCard().listRowInsets(EdgeInsets())
                    NavigationLink("找到你的均衡器") { SoundFinder() }
                        .disabled(!device.equalizer.supportsCustom || device.equalizer.available == false)
                    switchRow("DSEE Extreme 自动增强", .dsee)
                    guide("360 Reality Audio 设置", "请在 Sony | Sound Connect 的音质设置中选择 360 Reality Audio，按提示拍摄耳朵并优化兼容的音乐服务。优化结果由对应服务管理。")
                }
                Section("连接") {
                    switchRow("同时连接两台设备", .multipoint)
                    if let quality = settings.values[.quality] {
                        Picker("蓝牙连接质量", selection: Binding(get: { quality }, set: { value in
                            device.changeSetting(.quality, value: value)
                        })) {
                            Text("声音质量优先").tag(UInt8(0))
                            Text("稳定连接优先").tag(UInt8(1))
                        }.disabled(locked)
                    } else {
                        guide("蓝牙连接质量", "此连接未返回可独立调节的优先模式。请在 Sound Connect 的连接设置中选择声音质量优先或稳定连接优先。")
                    }
                    AudioOutputRow()
                    guide("耳机连接设置", "Classic Audio 和 LE Audio 取决于耳机、手机与固件。请在 Sound Connect 的耳机连接设置中查看支持的模式，切换后可能需要重新配对。")
                    guide("Auto Switch", "需要支持自动切换的 Sony 扬声器与耳机。在 Sound Connect 中添加两台设备，再进入 Auto Switch 进行关联。")
                }
                Section("控制") {
                    if settings.touch.count == 2, settings.choices.count == 2 {
                        touchRow(0)
                        touchRow(1)
                    } else { unavailable("触摸感应器功能") }
                    switchRow("头部动作", .gestures)
                    switchRow("摘下耳机时暂停", .pause)
                }
                Section {
                    Button("重新读取设备设置") { device.refreshSettings() }.disabled(locked)
                } footer: {
                    Text("只显示耳机已返回的状态。带有「设置指南」的项目需要使用 Sony | Sound Connect。")
                }
            }
        }
        .navigationTitle("所有设备设置")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            if sessionID == nil { sessionID = device.sessionID }
            if sessionID == device.sessionID { device.refreshSettings() }
        }
        .confirmationDialog("修改双设备连接？", isPresented: $confirm, titleVisibility: .visible) {
            Button("继续修改") {
                if sessionID == device.sessionID { device.changeSetting(.multipoint, value: target) }
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("蓝牙可能暂时断开并重新连接，LDAC 音质或稳定性可能受影响。")
        }
    }

    @ViewBuilder private func switchRow(_ title: String, _ key: DeviceSettings.Option) -> some View {
        if settings.values[key] != nil {
            Toggle(title, isOn: Binding(get: { settings.enabled(key) }, set: { on in
                let value: UInt8 = (key == .dsee ? on : !on) ? 1 : 0
                if key == .multipoint {
                    target = value
                    confirm = true
                } else { device.changeSetting(key, value: value) }
            }))
            .disabled(locked || (key == .dsee && settings.dseeAvailable == false)
                      || (key == .multipoint && !settings.functions.contains(0x90)))
        } else { unavailable(title) }
    }

    private func unavailable(_ title: String) -> some View {
        LabeledContent(title, value: "未读取").foregroundStyle(.secondary)
    }

    private func touchRow(_ index: Int) -> some View {
        let names: [UInt8: String] = [0:"环境声控制", 0x35:"环境声与快速访问", 0x10:"音量控制",
                                      0x20:"播放控制", 0x30:"语音助手", 0x36:"快速访问", 0xff:"未分配"]
        let current = settings.touch[index]
        return Picker(index == 0 ? "左耳触控" : "右耳触控", selection: Binding(get: { current }, set: { value in
            device.changeSetting(.touch, value: value, side: index)
        })) {
            ForEach(settings.choices[index], id: \.self) { code in
                Text(names[code] ?? "预设 \(code)").tag(code)
            }
        }.disabled(locked)
    }

    private static let guides = [
        "360 Reality Audio 设置": "https://www.sony.com/electronics/support/headphones-wired-headphones/articles/00233342",
        "蓝牙连接质量": "https://helpguide.sony.net/mdr/2963/v1/zh-cn/contents/TP1000781834.html",
        "耳机连接设置": "https://helpguide.sony.net/mdr/2963/v1/zh-cn/contents/TP1001273391.html",
        "Auto Switch": "https://helpguide.sony.net/mdr/2963/v1/zh-cn/contents/TP1001849496.html"
    ]

    private func guide(_ title: String, _ detail: String) -> some View {
        NavigationLink {
            List {
                Section("在 Sony | Sound Connect 中完成") {
                    Text(detail)
                    if let link = Self.guides[title], let url = URL(string: link) {
                        Link("查看 Sony 官方说明", destination: url)
                    }
                    if title == "Auto Switch" || title == "耳机连接设置" {
                        AudioOutputRow()
                    }
                    Text("如果官方 App 无法连接，请先返回本应用首页，在右上角菜单中断开控制。")
                        .font(.footnote).foregroundStyle(.secondary)
                }
            }.navigationTitle(title).navigationBarTitleDisplayMode(.inline)
        } label: {
            LabeledContent(title, value: "设置指南")
        }
    }
}

private struct SoundFinder: View {
    @State private var device = SonyHeadphoneController.shared
    @State private var original: EqualizerCurve?
    @State private var originalPreset: UInt8?
    @State private var sessionID: UUID?
    @State private var stage = 0
    @State private var base = EqualizerCurve.flat
    @State private var trial: Int?
    private var eq: HeadphoneEqualizer { device.equalizer }
    private var ready: Bool { device.state.isConnected && sessionID == device.sessionID && eq.pending == nil && eq.available != false }
    private let captions = ["低音的力度", "人声的清晰度", "高音的明亮度"]

    var body: some View {
        List {
            if sessionID != nil && (!device.state.isConnected || sessionID != device.sessionID) {
                Text("连接已改变，请返回后重新进入。")
            } else if let original {
                Section {
                    CurveThumbnail(curve: eq.displayedCurve ?? original).frame(height: 90)
                    if eq.pending != nil { ProgressView("等待耳机确认…") }
                    if eq.timedOut { Text("耳机未确认，请重新试听。").foregroundStyle(.orange) }
                } header: { Text(stage == 3 ? "个性化音效" : "第 \(stage + 1) 步，共 3 步") }
                if stage < 3 {
                    Section {
                        ForEach([-3,0,3], id: \.self) { offset in
                            Button {
                                trial = offset
                                device.setEqCurve(candidate(offset))
                            } label: {
                                HStack {
                                    Text(offset < 0 ? "减弱" : offset == 0 ? "保持" : "增强")
                                    Spacer()
                                    if trial == offset && eq.curve == candidate(offset) { Image(systemName: "checkmark") }
                                }
                            }.disabled(!ready)
                        }
                        Button(stage == 2 ? "保留这组音效" : "选择并继续") {
                            if let trial { base = candidate(trial) }
                            trial = nil
                            stage += 1
                        }.disabled(!ready || trial == nil || eq.current != 0xa0 || eq.curve != candidate(trial ?? 0))
                    } header: { Text(captions[min(stage, 2)]) } footer: {
                        Text("请播放一首熟悉的歌，切换选项试听。试听会直接改写耳机的手动预设，离开后保留最后一次设置。")
                    }
                } else {
                    NavigationLink("继续精调") { EqualizerEditor() }
                }
                Button("恢复开始时的音效") {
                    if let id = originalPreset, id != 0xa0 { device.setEqPreset(id) }
                    else { device.setEqCurve(original) }
                    base = original
                    stage = 0
                    trial = nil
                }.disabled(!ready)
            } else { Text("请先在均衡器中选择有完整曲线的预设。") }
        }
        .navigationTitle("找到你的均衡器")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            guard sessionID == nil else { return }
            sessionID = device.sessionID
            originalPreset = eq.current
            original = eq.curve
            base = original ?? .flat
        }
    }

    private func candidate(_ delta: Int) -> EqualizerCurve {
        var result = base
        for i in (min(stage,2)*2)...(min(stage,2)*2+1) { result.setBand(i, to: base.gains[i] + delta) }
        return result
    }
}

private struct AudioOutputRow: View {
    @State private var output = ""

    var body: some View {
        HStack {
            VStack(alignment: .leading, spacing: 4) {
                Text("当前音频输出")
                Text(output).font(.footnote).foregroundStyle(.secondary)
            }
            Spacer()
            RoutePicker().frame(width: 44, height: 44).accessibilityLabel("切换音频输出")
        }
        .onAppear { updateRoute() }
        .onReceive(NotificationCenter.default.publisher(for: AVAudioSession.routeChangeNotification)
            .receive(on: RunLoop.main)) { _ in updateRoute() }
    }

    private func updateRoute() {
        let outputs = AVAudioSession.sharedInstance().currentRoute.outputs
        output = outputs.map { port in
            switch port.portType {
            case .bluetoothA2DP: return SonyModel.name(port.portName) + " · Classic Audio"
            case .bluetoothLE: return SonyModel.name(port.portName) + " · Bluetooth LE"
            case .bluetoothHFP: return SonyModel.name(port.portName) + " · 通话音频"
            default: return port.portName
            }
        }.joined(separator: "、")
        if output.isEmpty { output = "暂无音频输出" }
    }
}

private struct RoutePicker: UIViewRepresentable {
    func makeUIView(context: Context) -> AVRoutePickerView { AVRoutePickerView(frame: .zero) }
    func updateUIView(_ uiView: AVRoutePickerView, context: Context) {}
}
