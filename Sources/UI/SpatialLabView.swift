import SwiftUI
import AVFAudio
import Combine
import UniformTypeIdentifiers

struct SpatialLabView: View {
    @Environment(\.scenePhase) private var phase
    @State private var lab = SpatialLab()
    @State private var picker = false
    @State private var confirmDownload = false
    @State private var showModel = false
    @State private var downloadSix = false

    var body: some View {
        List {
            ExternalListening(lab: lab)
            Section {
                Picker("渲染方式", selection: $lab.renderer) {
                    ForEach(SpatialLab.Renderer.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }
                .pickerStyle(.segmented)
                .disabled(lab.active)
                .onChange(of: lab.renderer) { _, _ in lab.message = "" }

                if lab.renderer == .app {
                    SoundCompass(yaw: lab.direction.yaw, center: lab.center, fixed: lab.fixed,
                                 spread: (lab.clip?.channels.count ?? 0) > 1 ? lab.width : 0,
                                 layers: lab.clip?.split == true ? lab.mix : nil, six: lab.clip?.kind == .six)
                        .frame(maxWidth: .infinity).frame(height: 208)
                        .accessibilityHidden(true)
                    trackingControls
                } else {
                    systemControls
                }
                if let clip = lab.clip {
                    LabeledContent(clip.title, value: layout(clip)).font(.subheadline).lineLimit(2)
                }
                playback
                if !lab.message.isEmpty {
                    Text(lab.message).font(.footnote).foregroundStyle(.orange).textSelection(.enabled)
                    if lab.renderer == .app && lab.mode == .headphones && !lab.active && lab.message == LabError.noMotion.localizedDescription {
                        Button("改用静态声场试听", systemImage: "headphones") {
                            lab.mode = .still
                            lab.start()
                        }
                    }
                }
            } footer: { Text(instruction) }

            Section {
                if lab.loading {
                    VStack(alignment: .leading, spacing: 10) {
                        Text(lab.cancelling ? "正在取消…" : lab.progressName)
                        if lab.progress > 0 { ProgressView(value: lab.progress) }
                        else { ProgressView() }
                        if lab.clip != nil {
                            Button("取消", role: .cancel) { lab.cancelWork() }
                                .buttonStyle(.borderless).disabled(lab.cancelling)
                        }
                    }
                } else {
                    Button("选择本地音频", systemImage: "folder") { lab.stop(); picker = true }
                    Button("使用雨声试听", systemImage: "cloud.rain") { lab.load(nil) }
                    if let clip = lab.clip, clip.kind != .demo {
                        if clip.kind != .quick {
                            Button("快速分层", systemImage: "waveform") { lab.separate(model: false) }
                        }
                        if clip.kind != .six {
                            Button(lab.sixReady ? "AI 六声部分离" : "下载六声部模型 · 77 MB", systemImage: "music.note.list") {
                                if lab.sixReady { lab.separate(model: true, six: true) }
                                else { downloadSix = true; confirmDownload = true }
                            }
                        }
                        if clip.kind != .model {
                            Button(lab.modelReady ? "AI 四声部分离" : "下载四声部模型 · 105 MB", systemImage: "square.stack.3d.up") {
                                if lab.modelReady { lab.separate(model: true) } else { downloadSix = false; confirmDownload = true }
                            }
                        }
                        if clip.split { Button("切回原始音频") { lab.restore() } }
                    }
                    if lab.modelReady || lab.sixReady {
                        Button("管理分离模型", systemImage: "internaldrive") { showModel = true }
                    }
                }
            } header: { Text("试听与分析") } footer: {
                Text("选择无保护的本地音乐即可分层。快速分层按频谱和声像估算，AI 四声部分离人声、贝斯、鼓和其他乐器，六声部另分出吉他与钢琴。音频只在本机处理。最长 10 分钟且不超过 1,600 万帧。")
            }

            if let clip = lab.clip, clip.split && !lab.loading {
                StemMixer(lab: lab, model: clip.kind != .quick, six: clip.kind == .six)
            }
            if lab.renderer == .app { spaceControls }
        }
        .navigationTitle("空间音频实验室")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { lab.open() }
        .onDisappear { lab.close() }
        .onChange(of: phase) { _, next in
            if next == .background { lab.stop(); lab.cancelWork() }
            if next == .active { lab.routeChanged() }
        }
        .onReceive(NotificationCenter.default.publisher(for: AVAudioSession.routeChangeNotification)
            .receive(on: RunLoop.main)) { _ in lab.routeChanged() }
        .onReceive(NotificationCenter.default.publisher(for: AVAudioSession.spatialPlaybackCapabilitiesChangedNotification)
            .receive(on: RunLoop.main)) { _ in lab.refreshOutput() }
        .onReceive(NotificationCenter.default.publisher(for: AVAudioSession.interruptionNotification)
            .receive(on: RunLoop.main)) { _ in lab.stop() }
        .sheet(isPresented: $picker) {
            DocumentPicker(contentTypes: [.audio], onPick: { url in
                picker = false
                lab.load(url)
            }, onCancel: { picker = false })
        }
        .confirmationDialog(downloadSix ? "下载六声部模型（约 77 MB）？" : "下载四声部模型（约 105 MB）？", isPresented: $confirmDownload, titleVisibility: .visible) {
            Button("下载并分析") { lab.separate(model: true, download: true, six: downloadSix) }
            Button("取消", role: .cancel) {}
        } message: {
            Text("从 Hugging Face 下载 HTDemucs 权重并缓存在本机。不会上传音乐。Core ML 使用 CPU，可能耗时数分钟，请保持 App 在前台。")
        }
        .confirmationDialog("管理本机模型", isPresented: $showModel, titleVisibility: .visible) {
            if lab.sixReady { Button("删除六声部模型", role: .destructive) { lab.removeModel(six: true) } }
            if lab.modelReady { Button("删除四声部模型", role: .destructive) { lab.removeModel(six: false) } }
            Button("取消", role: .cancel) {}
        }
    }

    private func layout(_ clip: SpatialClip) -> String {
        if clip.split {
            if lab.renderer == .system { return "5.1 混音" }
            if clip.kind == .six { return "AI 六声部" }
            return clip.kind == .quick ? "快速分层" : "AI 四声部"
        }
        return clip.channels.count == 1 ? "单声道" : "立体声"
    }

    private var playback: some View {
        VStack(spacing: 14) {
            HStack {
                Button {
                    if lab.active { lab.stop() } else { lab.start() }
                } label: {
                    Label(lab.active ? "停止试听" : "开始试听",
                          systemImage: lab.active ? "stop.fill" : "play.fill")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent).disabled(lab.clip == nil || lab.loading || lab.probing || (!lab.active && SonyHeadphoneController.shared.gatt.busy))
                if lab.renderer == .app {
                    Button("正面校准") { lab.recenter() }
                        .buttonStyle(.bordered).disabled(!lab.tracking && lab.mode != .manual)
                }
            }
            HStack {
                Image(systemName: "speaker.fill")
                Slider(value: $lab.volume, in: 0...1).accessibilityLabel("试听音量")
                Image(systemName: "speaker.wave.3.fill")
            }.foregroundStyle(.secondary)
        }.padding(.vertical, 4)
    }

    @ViewBuilder private var trackingControls: some View {
        HStack {
            Label(status, systemImage: lab.tracking ? "scope" : "headphones")
                .foregroundStyle(lab.tracking ? Color.green : Color.primary)
            Spacer()
            Text("\(Int(lab.direction.yaw.rounded()))°")
                .monospacedDigit().foregroundStyle(.secondary)
                .accessibilityLabel("水平转角 \(Int(lab.direction.yaw)) 度")
        }
        if lab.tracking {
            HStack {
                Text("横滚 \(Int(lab.direction.roll.rounded()))°")
                Spacer()
                Text("俯仰 \(Int(lab.direction.pitch.rounded()))°")
                Spacer()
                if let cm = lab.depthCM { Text("\(cm) 厘米"); Spacer() }
                Text("\(lab.frequency) Hz")
            }.monospacedDigit().font(.footnote).foregroundStyle(.secondary)
        }
        Picker("追踪方式", selection: $lab.mode) {
            ForEach(SpatialLab.Mode.allCases, id: \.self) { mode in
                Text(mode == .camera && lab.trueDepth ? "前置原深感" : mode.rawValue).tag(mode)
            }
        }
        .disabled(lab.active)
        .onChange(of: lab.mode) { _, _ in lab.message = ""; lab.recenter() }
        if lab.mode == .manual {
            Slider(value: $lab.manual, in: -120...120, step: 1) { Text("模拟头部转角") }
        }
        if lab.active { LabeledContent("音频输出", value: lab.outputName).font(.footnote) }
    }

    @ViewBuilder private var systemControls: some View {
        LabeledContent("音频输出", value: lab.outputName)
        LabeledContent("系统空间音频", value: lab.spatialEnabled ? "已启用" : "当前输出未启用")
        if lab.active {
            Label(lab.waiting ? "正在准备播放…" : "由 iPhone 播放", systemImage: "waveform")
                .foregroundStyle(.secondary)
        }
    }

    private var spaceControls: some View {
        Section {
            Picker("虚拟环境", selection: $lab.room) {
                ForEach(ListeningRoom.allCases, id: \.self) { Text($0.rawValue).tag($0) }
            }
            if lab.mode == .headphones {
                Toggle("转头延迟补偿", isOn: $lab.prediction)
                LabeledContent("系统报告的输出延迟", value: "\(Int(lab.outputLatency * 1000)) ms")
            }
            Toggle("声场固定在前方", isOn: $lab.fixed)
            if lab.mode == .headphones || lab.mode == .camera { Toggle("反转左右追踪方向", isOn: $lab.reverse) }
            VStack {
                LabeledContent("声场方向", value: "\(Int(lab.center))°")
                Slider(value: $lab.center, in: -180...180, step: 5).accessibilityLabel("声场方向")
            }
            if (lab.clip?.channels.count ?? 0) > 1 {
                VStack {
                    LabeledContent("声场宽度", value: "\(Int(lab.width))°")
                    Slider(value: $lab.width, in: 0...200, step: 5).accessibilityLabel("声场宽度")
                }
            }
            VStack {
                LabeledContent("空间反射", value: "\(Int((lab.reflections * 100).rounded()))%")
                Slider(value: $lab.reflections, in: 0...1).accessibilityLabel("空间反射")
            }
            Button("恢复声场设置") {
                lab.room = .cinema
                lab.center = 0
                lab.width = lab.clip?.split == true ? 132 : 60
                lab.reflections = 0.45
                lab.reverse = false
                lab.fixed = true
                lab.volume = 0.45
                lab.mix = StageMix()
            }
        } header: { Text("声场") } footer: {
            Text("双耳响应来自 MIT Media Lab 的 Gardner 与 Martin（1994）。向右转头时，正前方的雨声应偏向左耳。建议关闭控制中心的立体声空间化，避免重复处理。")
        }
    }

    private var status: String {
        if lab.waiting { return "正在启动" }
        if lab.mode == .manual { return "手动模拟" }
        if lab.mode == .still { return "静态声场" }
        if !lab.running { return "尚未开始" }
        if !lab.tracking { return lab.source == .headphones ? "检测耳机姿态…" : "请正对摄像头" }
        if lab.source == .headphones { return lab.motionPath }
        return lab.depthCM == nil ? "前置面部追踪" : "原深感追踪"
    }

    private var instruction: String {
        if lab.renderer == .system {
            return "开始播放后，在控制中心长按音量条管理空间音频。可用选项由 iOS 与耳机决定。不支持时按普通音频播放。此模式不使用 App 的摄像头或双耳渲染。"
        }
        switch lab.mode {
        case .still: return "无需运动传感器，播放本机双耳音效，声场不随转头变化。"
        case .camera: return "正视屏幕校准，再缓慢转头。收到有效原深感帧时会显示距离。画面和面部数据不保存、不上传。"
        case .headphones: return "需要 iOS 提供连续耳机运动数据。收不到时可选择静态声场。不会自动打开摄像头。"
        case .manual: return "滑动模拟转头，不使用摄像头或运动传感器。"
        }
    }
}

private extension StagePart {
    var tint: Color { [.pink, .indigo, .orange, .teal, .green, .purple][rawValue] }
}

private struct StemMixer: View {
    @Bindable var lab: SpatialLab
    let model: Bool
    let six: Bool

    var body: some View {
        Section {
            ForEach(StagePart.allCases.prefix(six ? 6 : 4), id: \.self) { part in
                let name = model ? part.name : part.layer
                let index = part.rawValue
                VStack(spacing: 8) {
                    HStack {
                        Label(name, systemImage: part.symbol).foregroundStyle(part.tint)
                        Spacer()
                        Button {
                            if lab.mix.muted.contains(part) { lab.mix.muted.remove(part) }
                            else { lab.mix.muted.insert(part) }
                        } label: {
                            Image(systemName: lab.mix.muted.contains(part) ? "speaker.slash.fill" : "speaker.wave.2.fill")
                        }.buttonStyle(.borderless).accessibilityLabel(lab.mix.muted.contains(part) ? "取消静音" : "静音")
                        Button(lab.mix.solo == part ? "取消独听" : "独听") {
                            lab.mix.solo = lab.mix.solo == part ? nil : part
                        }.buttonStyle(.bordered).controlSize(.small)
                    }
                    HStack {
                        Image(systemName: "speaker.wave.2")
                        Slider(value: $lab.mix.levels[index], in: 0...1.2).accessibilityLabel("\(name)音量")
                        Text("\(Int((lab.mix.levels[index] * 100).rounded()))%").frame(width: 46)
                    }
                    if lab.renderer == .app {
                        SpatialPlacement(lab: lab, part: part)
                        HStack {
                            Image(systemName: "location.north.line")
                            Slider(value: $lab.mix.angles[index], in: -180...180, step: 5).accessibilityLabel("\(name)方位")
                            Text("\(Int(lab.mix.angles[index]))°").frame(width: 46)
                        }
                    }
                }
                .font(.subheadline).monospacedDigit().tint(part.tint).padding(.vertical, 5)
                .disabled(lab.renderer == .system && lab.active)
            }
        } header: { Text(six ? "AI 六声部" : (model ? "AI 四声部" : "快速分层")) } footer: {
            Text(lab.renderer == .app ? "调节各层的音量与方向，独听可检查分离效果。" :
                    "系统模式采用固定 5.1 布局，停止播放后可更改混音。")
        }
    }
}

private struct SoundCompass: View {
    let yaw: Double
    let center: Double
    let fixed: Bool
    let spread: Double
    let layers: StageMix?
    let six: Bool

    var body: some View {
        ZStack {
            Circle().fill(Color.accentColor.opacity(0.055))
            ForEach([100, 172], id: \.self) { size in
                Circle().stroke(Color.secondary.opacity(0.26), style: StrokeStyle(lineWidth: 1, dash: [3, 4]))
                    .frame(width: CGFloat(size), height: CGFloat(size))
            }
            VStack(spacing: 4) {
                Image(systemName: "arrowtriangle.up.fill").font(.caption2)
                Image(systemName: "headphones").font(.system(size: 34, weight: .medium))
            }.offset(y: -7).rotationEffect(.degrees(yaw))
            if let layers {
                ForEach(StagePart.allCases.prefix(six ? 6 : 4), id: \.self) { part in
                    let angle = layers.angles[part.rawValue]
                    if part == .band && spread > 20 {
                        marker(part.symbol, part.tint, angle - spread / 2, 86).opacity(layers.gain(part) > 0 ? 1 : 0.25)
                        marker(part.symbol, part.tint, angle + spread / 2, 86).opacity(layers.gain(part) > 0 ? 1 : 0.25)
                    } else {
                        marker(part.symbol, part.tint, angle, part == .voice ? 57 : 86)
                            .opacity(layers.gain(part) > 0 ? 1 : 0.25)
                    }
                }
            } else {
                marker("speaker.wave.2.fill", .accentColor, -spread / 2, 86)
                if spread > 0 { marker("speaker.wave.2.fill", .accentColor, spread / 2, 86) }
            }
        }
    }

    private func marker(_ symbol: String, _ tint: Color, _ offset: Double, _ radius: Double) -> some View {
        let angle = (center + (fixed ? 0 : yaw) + offset) * .pi / 180
        return Image(systemName: symbol).font(.caption.bold())
            .foregroundStyle(.white).frame(width: 30, height: 30)
            .background(tint, in: Circle())
            .offset(x: CGFloat(radius * sin(angle)), y: CGFloat(-radius * cos(angle)))
    }
}

private struct SpatialPlacement: View {
    @Bindable var lab: SpatialLab
    let part: StagePart
    private var i: Int { part.rawValue }

    var body: some View {
        DisclosureGroup("三维位置与反射") {
            ZStack {
                Circle().fill(part.tint.opacity(0.07))
                Circle().stroke(part.tint.opacity(0.2))
                Image(systemName: "headphones")
                Text("前").font(.caption2).offset(y: -84)
                let a = lab.mix.angles[i] * .pi / 180
                let r = Double(lab.mix.distances[i]) * 22
                Image(systemName: part.symbol)
                    .foregroundStyle(.white).frame(width: 30, height: 30)
                    .background(part.tint, in: Circle())
                    .offset(x: CGFloat(r*sin(a)), y: CGFloat(-r*cos(a)))
            }
            .frame(width: 176, height: 176)
            .contentShape(Circle())
            .gesture(DragGesture(minimumDistance: 0).onChanged { value in
                let x = Double(value.location.x - 88)
                let y = Double(88 - value.location.y)
                lab.mix.distances[i] = Float(min(3.5, max(0.7, hypot(x,y) / 22)))
                if hypot(x,y) > 3 { lab.mix.angles[i] = atan2(x,y) * 180 / .pi }
            }).padding(.vertical, 10)
            LabeledContent("距离", value: String(format: "%.1f 米", lab.mix.distances[i]))
            Slider(value: $lab.mix.distances[i], in: 0.7...3.5).accessibilityLabel("距离")
            LabeledContent("仰角", value: "\(Int(lab.mix.heights[i]))°")
            Slider(value: $lab.mix.heights[i], in: -40...90, step: 5).accessibilityLabel("仰角")
            LabeledContent("反射量", value: "\(Int(lab.mix.sends[i]*100))%")
            Slider(value: $lab.mix.sends[i], in: 0...1.5).accessibilityLabel("反射量")
        }
    }
}
