import SwiftUI
import AVFAudio
import Combine
import UniformTypeIdentifiers

struct SpatialLabView: View {
    var initialAudio: URL? = nil
    @State private var openedDocument = false
    @Environment(\.scenePhase) private var phase
    @State private var lab = SpatialLab()
    @State private var picker = false
    @State private var confirmDownload = false
    @State private var showModel = false
    @State private var downloadSix = false
    @State private var discardLayers = false

    var body: some View {
        List {
            Section {
                Picker("渲染方式", selection: $lab.renderer) {
                    ForEach(SpatialLab.Renderer.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }
                .pickerStyle(.segmented)
                .disabled(lab.active || lab.loading)

                VStack(spacing: 13) {
                    HStack(spacing: 10) {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(lab.clip?.title ?? "准备试听").font(.headline).lineLimit(2)
                            if let clip = lab.clip {
                                Text(layout(clip) + " · " + lab.outputName)
                                    .font(.subheadline).foregroundStyle(.secondary).lineLimit(2)
                            }
                        }
                        Spacer(minLength: 0)
                        Button {
                            lab.stop(keepPosition: true)
                            picker = true
                        } label: {
                            Image(systemName: "folder").frame(width: 32, height: 32)
                        }
                        .accessibilityLabel("选择本地音频")
                        .buttonStyle(.bordered).buttonBorderShape(.circle)
                        .disabled(lab.loading || lab.probing)
                    }
                    if lab.renderer == .app {
                        SoundCompass(lab: lab)
                        Picker("对比试听", selection: $lab.bypass) {
                            Text("原音").tag(true)
                            Text("空间音频").tag(false)
                        }.pickerStyle(.segmented).disabled(lab.loading || lab.waiting)
                    }
                    SpatialTransport(lab: lab)
                }
                .padding(.vertical, 6)
                if !lab.message.isEmpty {
                    Text(lab.message).font(.footnote).foregroundStyle(.orange).textSelection(.enabled)
                }
                if lab.renderer == .app {
                    if lab.clip?.kind == .demo {
                        Toggle("雨声自动环绕 · 12 秒一圈", isOn: $lab.orbit)
                            .disabled(lab.bypass || lab.loading)
                    }
                    Picker("虚拟环境", selection: $lab.room) {
                        ForEach(ListeningRoom.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                    }
                    .pickerStyle(.segmented).disabled(lab.bypass || lab.loading)
                } else {
                    systemControls
                }
            }

            if lab.renderer == .app {
                Section { trackingControls } header: { Text("头部追踪") } footer: { Text(instruction) }
            } else {
                Section { Text(instruction).font(.footnote).foregroundStyle(.secondary) }
            }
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
                    Button("选择本地音频", systemImage: "folder") { lab.stop(keepPosition: true); picker = true }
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
                        if !clip.notice.isEmpty {
                            Text(clip.notice).font(.footnote).foregroundStyle(.orange).textSelection(.enabled)
                        }
                        if clip.split {
                            Button("移除分层", systemImage: "square.stack.3d.up.slash", role: .destructive) {
                                discardLayers = true
                            }
                            .confirmationDialog("移除本次分层？", isPresented: $discardLayers, titleVisibility: .visible) {
                                Button("移除分层", role: .destructive) { lab.restore() }
                            } message: {
                                Text("如只想对比原音，请在播放器中选择「原音」。移除后需要重新分析。")
                            }
                        }
                    }
                    if lab.modelReady || lab.sixReady {
                        Button("管理分离模型", systemImage: "internaldrive") { showModel = true }
                    }
                }
            } header: { Text("试听与分析") } footer: {
                Text("可从「文件」选择 FLAC 等无保护的本地音频。快速分层按频谱和声像估算，AI 四声部分离人声、贝斯、鼓和其他乐器，六声部另分出吉他与钢琴。音频只在本机处理。支持单、双声道，较长的 FLAC 仅载入前 10 分钟。高采样率或较长音频可能降采样，原文件不变。")
            }

            if let clip = lab.clip, clip.split && !lab.loading {
                StemMixer(lab: lab, model: clip.kind != .quick, six: clip.kind == .six)
            }
            if lab.renderer == .app {
                spaceControls.disabled(lab.bypass || lab.loading)
                if let clip = lab.clip, !lab.loading {
                    Section {
                        Button("导出双耳 WAV", systemImage: "square.and.arrow.up") { lab.exportMix() }
                            .disabled(lab.probing || lab.waiting || lab.bypass)
                    } footer: {
                        Text(exportDescription(clip))
                    }
                }
            }
            ExternalListening(lab: lab)
        }
        .navigationTitle("空间音频实验室")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            lab.open(initialAudio: openedDocument ? nil : initialAudio)
            openedDocument = true
        }
        .onDisappear { SonyHeadphoneController.shared.stopGestures(); lab.close() }
        .onChange(of: phase) { _, next in
            if next != .active { SonyHeadphoneController.shared.stopGestures() }
            if next == .background { lab.stop(); lab.cancelWork() }
            if next == .active { lab.routeChanged() }
        }
        .onReceive(NotificationCenter.default.publisher(for: AVAudioSession.routeChangeNotification)
            .receive(on: RunLoop.main)) { _ in lab.routeChanged() }
        .onReceive(NotificationCenter.default.publisher(for: AVAudioSession.spatialPlaybackCapabilitiesChangedNotification)
            .receive(on: RunLoop.main)) { _ in lab.refreshOutput() }
        .onReceive(NotificationCenter.default.publisher(for: AVAudioSession.interruptionNotification)
            .receive(on: RunLoop.main)) { _ in SonyHeadphoneController.shared.stopGestures(); lab.stop() }
        .sheet(isPresented: $picker) {
            DocumentPicker(contentTypes: [UTType.audio, UTType(filenameExtension: "flac")].compactMap { $0 }, onPick: { url in
                picker = false
                lab.load(url, pickerCopy: true)
            }, onCancel: { picker = false })
        }
        .sheet(item: $lab.exported) { result in
            SaveSpatialMix(result: result) { lab.exported = nil }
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

    private func exportDescription(_ clip: SpatialClip) -> String {
        let size = ByteCountFormatter.string(fromByteCount: Int64(clip.frames) * 6, countStyle: .file)
        let basis = lab.orbiting ? "保留雨声绕行。" : "以面向正前方的听感保存。"
        return "约 \(size) 的 24 位立体声 WAV。\(basis)导出完整混音与混响尾音，含独听和静音选择，不含试听音量、头部动作或杜比全景声元数据。"
    }

    @ViewBuilder private var trackingControls: some View {
        HStack {
            Label(status, systemImage: lab.tracking ? "scope" : "headphones")
                .foregroundStyle(lab.tracking ? Color.green : Color.primary)
            Spacer()
            if lab.tracking || lab.mode == .manual {
                Text("\(Int(lab.direction.yaw.rounded()))°").monospacedDigit().foregroundStyle(.secondary)
                Button("正面校准") { lab.recenter() }.buttonStyle(.bordered).controlSize(.small)
            } else if !lab.trackingNote.isEmpty && !lab.paused {
                Button("重试直连") { lab.retryMotion() }.buttonStyle(.bordered).controlSize(.small)
            }
        }
        if !lab.trackingNote.isEmpty {
            Text(lab.trackingNote).font(.footnote).foregroundStyle(.secondary)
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
        if lab.mode == .headphones {
            HeadphoneValidation(lab: lab)
        }
        if lab.mode == .manual {
            Slider(value: $lab.manual, in: -120...120, step: 1) { Text("模拟头部转角") }
        }
    }

    @ViewBuilder private var systemControls: some View {
        LabeledContent("系统空间音频", value: lab.spatialEnabled ? "已启用" : "当前输出未启用")
        if lab.active {
            Label(lab.waiting ? "正在准备播放…" : "由 iPhone 播放", systemImage: "waveform")
                .foregroundStyle(.secondary)
        }
    }

    private var spaceControls: some View {
        Section {
            if lab.clip?.channels.count == 2 {
                VStack(alignment: .leading, spacing: 8) {
                    LabeledContent("中置聚焦", value: "\(Int((lab.focus * 100).rounded()))%")
                    Slider(value: $lab.focus, in: 0...1).accessibilityLabel("中置聚焦")
                    Text("把左右相似的声音集中在声场中央。人声偏散时调高，想保留宽阔的立体声时调低。")
                        .font(.footnote).foregroundStyle(.secondary)
                }
            }
            VStack(alignment: .leading, spacing: 8) {
                LabeledContent("双耳时差", value: "\(Int((lab.timing * 100).rounded()))%")
                Slider(value: $lab.timing, in: 0.82...1.18, step: 0.01).accessibilityLabel("双耳时差")
                Text("让雨声经过两侧，调到定位最自然的位置。100% 使用参考人头的实测时差。")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            if lab.mode == .headphones {
                Toggle("转头延迟补偿", isOn: $lab.prediction)
                LabeledContent("系统报告的输出延迟", value: "\(Int(lab.outputLatency * 1000)) ms")
            }
            Toggle("转头时固定声场", isOn: $lab.fixed)
            if lab.mode == .headphones || lab.mode == .camera { Toggle("反转左右追踪方向", isOn: $lab.reverse) }
            VStack {
                LabeledContent("声场方向", value: "\(Int(lab.center))°")
                Slider(value: $lab.center, in: -180...180, step: 1).accessibilityLabel("声场方向")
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
                lab.width = lab.clip?.split == true ? 132 : lab.room.preset.width
                lab.timing = 1
                lab.focus = 0.70
                lab.prediction = true
                lab.orbit = true
                lab.reverse = false
                lab.fixed = true
                lab.volume = 0.45
                lab.mix = StageMix()
            }
        } header: { Text("声场微调") } footer: {
            Text("双耳响应来自 MIT Media Lab 的 Gardner 与 Martin（1994）。收到姿态并关闭雨声绕行后，向右转头时正前方的雨声应偏向左耳。建议关闭控制中心的立体声空间化，避免重复处理。")
        }
    }

    private var status: String {
        if lab.paused { return "已暂停" }
        if lab.waiting { return "正在启动" }
        if lab.source == .still { return "静态声场" }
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
        case .headphones: return "无姿态时保留静态声场，不会自动开启摄像头。单独检测和 Sony GATT 设置在下方「耳机直连与其他播放器」。"
        case .manual: return "滑动模拟转头，不使用摄像头或运动传感器。"
        }
    }
}

extension StagePart {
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
                .disabled(lab.renderer == .system ? lab.active : lab.bypass)
            }
        } header: { Text(six ? "AI 六声部" : (model ? "AI 四声部" : "快速分层")) } footer: {
            Text(lab.renderer == .app ? "调节各层的音量与方向，独听可检查分离效果。" :
                    "系统模式采用固定 5.1 布局，停止播放后可更改混音。")
        }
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
