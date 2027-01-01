import SwiftUI
import AVFAudio
import Combine
import UniformTypeIdentifiers

struct SpatialLabView: View {
    @Environment(\.scenePhase) private var phase
    @State private var lab = SpatialLab()
    @State private var picker = false

    var body: some View {
        List {
            Section {
                SoundCompass(yaw: lab.direction.yaw, center: lab.center, fixed: lab.fixed,
                             spread: lab.clip?.channels.count == 2 ? lab.width : 0)
                    .frame(height: 212)
                    .accessibilityHidden(true)
                HStack {
                    Label(status, systemImage: lab.tracking ? "scope" : "headphones")
                        .foregroundStyle(lab.tracking ? Color.green : Color.primary)
                    Spacer()
                    Text("\(Int(lab.direction.yaw.rounded()))°")
                        .monospacedDigit().foregroundStyle(.secondary)
                        .accessibilityLabel("水平转角 \(Int(lab.direction.yaw)) 度")
                }
                Picker("追踪方式", selection: $lab.mode) {
                    ForEach(SpatialLab.Mode.allCases, id: \.self) { mode in
                        Text(mode.rawValue).tag(mode)
                    }
                }
                .disabled(lab.running || lab.waiting)
                .onChange(of: lab.mode) { _, _ in lab.message = ""; lab.recenter() }
                if lab.mode == .manual {
                    Slider(value: $lab.manual, in: -120...120, step: 1) { Text("模拟头部转角") }
                }
                HStack {
                    Button {
                        if lab.running || lab.waiting { lab.stop() } else { lab.start() }
                    } label: {
                        Label(lab.running || lab.waiting ? "停止试听" : "开始试听",
                              systemImage: lab.running || lab.waiting ? "stop.fill" : "play.fill")
                            .frame(maxWidth: .infinity)
                    }.buttonStyle(.borderedProminent).disabled(lab.clip == nil || lab.loading)
                    Button("正面校准") { lab.recenter() }
                        .buttonStyle(.bordered).disabled(!lab.tracking && lab.mode != .manual)
                }
                if !lab.message.isEmpty { Text(lab.message).font(.footnote).foregroundStyle(.orange) }
                if lab.running { LabeledContent("正在输出", value: lab.outputName).font(.footnote) }
            } header: { Text("动态头部追踪") } footer: { Text(instruction) }

            Section {
                Toggle("声场固定在前方", isOn: $lab.fixed)
                if lab.mode != .manual { Toggle("反转左右追踪方向", isOn: $lab.reverse) }
                VStack {
                    LabeledContent("声源方向", value: "\(Int(lab.center))°")
                    Slider(value: $lab.center, in: -180...180, step: 5).accessibilityLabel("声源方向")
                }
                if lab.clip?.channels.count == 2 {
                    VStack {
                        LabeledContent("左右声源间距", value: "\(Int(lab.width))°")
                        Slider(value: $lab.width, in: 0...120, step: 5).accessibilityLabel("左右声源间距")
                    }
                }
                HStack {
                    Image(systemName: "speaker.fill")
                    Slider(value: $lab.volume, in: 0...1).accessibilityLabel("试听音量")
                    Image(systemName: "speaker.wave.3.fill")
                }.foregroundStyle(.secondary)
                Button("恢复声场设置") {
                    lab.center = 0
                    lab.width = 60
                    lab.reverse = false
                    lab.fixed = true
                    lab.volume = 0.45
                }
            } header: { Text("声场") } footer: {
                Text("往右转头时，正前方的雨声应移到左耳。关闭固定后，声音会跟随头部。若方向相反，请打开反转。")
            }

            Section {
                if lab.loading { ProgressView("准备试听…") }
                else if let clip = lab.clip {
                    LabeledContent(clip.title, value: clip.channels.count == 2 ? "立体声" : "单声道")
                }
                Button("选择本地音频") { lab.stop(); picker = true }
                Button("使用雨声试听") { lab.load(nil) }
            } header: { Text("试听内容") } footer: {
                Text("仅处理本页播放的音频。支持未受保护的音频文件，最多 1,600 万帧，48 kHz 时约 5 分半。循环播放，离开页面或切到后台即停止。建议从低音量开始。")
            }
        }
        .navigationTitle("空间音频实验室")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { if lab.clip == nil { lab.load(nil) } }
        .onDisappear { lab.close() }
        .onChange(of: phase) { _, next in if next == .background { lab.stop() } }
        .onReceive(NotificationCenter.default.publisher(for: AVAudioSession.routeChangeNotification)
            .receive(on: RunLoop.main)) { _ in lab.routeChanged() }
        .onReceive(NotificationCenter.default.publisher(for: AVAudioSession.interruptionNotification)
            .receive(on: RunLoop.main)) { _ in lab.stop() }
        .sheet(isPresented: $picker) {
            DocumentPicker(contentTypes: [.audio], onPick: { url in
                picker = false
                lab.load(url)
            }, onCancel: { picker = false })
        }
    }

    private var status: String {
        if lab.waiting { return "正在启动" }
        if lab.mode == .manual { return "手动模拟" }
        if !lab.running { return "尚未开始" }
        return lab.tracking ? "正在追踪" : "等待头部姿态"
    }

    private var instruction: String {
        switch lab.mode {
        case .camera: return "推荐用于 WF-1000XM5。把 iPhone 竖直固定在面前，正视屏幕开始试听，再缓慢左右转头。仅在本机计算转角，不保存或上传画面与面部数据。"
        case .headphones: return "需要耳机向 iOS 提供连续运动数据。若没有姿态数据，请改用前置摄像头。"
        case .manual: return "滑动模拟转头，不使用摄像头或运动传感器。"
        }
    }
}

private struct SoundCompass: View {
    let yaw: Double
    let center: Double
    let fixed: Bool
    let spread: Double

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
            ForEach(0..<(spread > 0 ? 2 : 1), id: \.self) { i in
                let angle = center + (fixed ? 0 : yaw) + (i == 0 ? -spread : spread) / 2
                Image(systemName: "speaker.wave.2.fill").font(.caption.bold())
                    .foregroundStyle(.white).frame(width: 32, height: 32)
                    .background(Color.accentColor, in: Circle())
                    .offset(x: CGFloat(86 * sin(angle * .pi / 180)), y: CGFloat(-86 * cos(angle * .pi / 180)))
            }
        }
    }
}
