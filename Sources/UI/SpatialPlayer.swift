import SwiftUI
import UIKit

struct SpatialTransport: View {
    @Bindable var lab: SpatialLab
    @State private var scrub: Double?
    @State private var dragging = false

    private var duration: Double { lab.clip?.duration ?? 0 }
    private var position: Double { min(duration, max(0, scrub ?? lab.elapsed)) }
    private var app: Bool { lab.renderer == .app }

    var body: some View {
        VStack(spacing: 12) {
            if duration > 0 {
                VStack(spacing: 0) {
                    if app {
                        Slider(value: Binding(get: { position }, set: { value in
                            if dragging { scrub = value } else { lab.seek(value) }
                        }), in: 0...duration, onEditingChanged: { editing in
                            dragging = editing
                            if !editing, let scrub {
                                lab.seek(scrub)
                                self.scrub = nil
                            }
                        })
                        .accessibilityLabel("播放进度")
                        .accessibilityValue(time(position) + "，共 " + time(duration))
                        .disabled(lab.loading || lab.waiting)
                    } else {
                        ProgressView(value: position, total: duration).padding(.vertical, 8)
                    }
                    HStack {
                        Text(time(position))
                        Spacer()
                        if !app { Label("循环播放", systemImage: "repeat") }
                        Text("−" + time(duration - position))
                    }
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                }
            }
            HStack(spacing: 12) {
                if app {
                    Button {
                        lab.looping.toggle()
                    } label: {
                        Image(systemName: "repeat").font(.title3.weight(.semibold))
                            .frame(width: 44, height: 44)
                            .background(Color.accentColor.opacity(lab.looping ? 0.13 : 0), in: Circle())
                    }
                    .buttonStyle(.borderless)
                    .foregroundStyle(lab.looping ? Color.accentColor : .secondary)
                    .accessibilityLabel("循环播放")
                    .accessibilityValue(lab.looping ? "开" : "关")
                    .disabled(lab.loading)
                }
                Button {
                    if lab.waiting { lab.stop() }
                    else if lab.running { lab.togglePause() }
                    else { lab.start() }
                } label: {
                    Label(playTitle, systemImage: playIcon)
                        .font(.headline)
                        .frame(maxWidth: .infinity, minHeight: 30)
                }
                .buttonStyle(.borderedProminent)
                .buttonBorderShape(.capsule)
                .disabled(lab.clip == nil || lab.loading || lab.probing ||
                          (!lab.active && SonyHeadphoneController.shared.gatt.busy))

                Button {
                    lab.stop()
                } label: {
                    Image(systemName: "stop.fill").font(.title3)
                        .frame(width: 44, height: 44)
                        .background(.quaternary, in: Circle())
                }
                .buttonStyle(.borderless)
                .accessibilityLabel("停止并回到开头")
                .disabled(!lab.running && position == 0)
            }
            HStack(spacing: 12) {
                Image(systemName: "speaker.fill")
                Slider(value: $lab.volume, in: 0...1).accessibilityLabel("试听音量")
                Image(systemName: "speaker.wave.3.fill")
            }.font(.subheadline).foregroundStyle(.secondary)
        }
        .onChange(of: lab.clip.map { ObjectIdentifier($0) }) { _, _ in scrub = nil; dragging = false }
    }

    private var playTitle: String {
        if lab.waiting { return "取消准备" }
        if lab.paused { return "继续播放" }
        return lab.running ? "暂停" : "开始试听"
    }

    private var playIcon: String {
        if lab.waiting { return "xmark" }
        return lab.running && !lab.paused ? "pause.fill" : "play.fill"
    }

    private func time(_ value: Double) -> String {
        let n = max(0, Int(value))
        return String(format: "%d:%02d", n / 60, n % 60)
    }
}

/// 位置与音频使用相同的坐标。手势只调整场景方位，不写入传感器状态。
struct SoundCompass: View {
    let lab: SpatialLab
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var scene: Double { lab.sceneCenter + (lab.fixed ? 0 : lab.direction.yaw) }
    private var dry: Bool { lab.bypass }
    private var demo: Bool { lab.clip?.kind == .demo }
    private var tint: Color { dry ? .secondary : .accentColor }
    private let diameter: CGFloat = 204

    var body: some View {
        ZStack {
            HStack {
                Text("左")
                Spacer()
                Text("右")
            }
            .font(.caption).foregroundStyle(.secondary).padding(.horizontal, 4)
            ZStack {
                Circle().fill(RadialGradient(colors: [tint.opacity(0.16), tint.opacity(0.035)],
                                             center: .center, startRadius: 10, endRadius: diameter / 2))
                Circle().stroke(tint.opacity(0.18), lineWidth: 1)
                Circle().stroke(tint.opacity(0.30), style: StrokeStyle(lineWidth: 1, dash: [2, 5]))
                    .padding(28)
                Circle().stroke(tint.opacity(0.18), lineWidth: 1).padding(58)
                if !dry {
                    Circle().trim(from: 0.68, to: 0.82)
                        .stroke(tint.gradient, style: StrokeStyle(lineWidth: 3, lineCap: .round))
                        .rotationEffect(.degrees(scene))
                }
                VStack(spacing: 4) {
                    Image(systemName: "arrowtriangle.up.fill").font(.caption2)
                    Image(systemName: "headphones").font(.system(size: 30, weight: .semibold))
                }
                .offset(y: -7)
                .rotationEffect(.degrees(dry ? 0 : lab.direction.yaw))
                if dry {
                    marker("speaker.wave.2.fill", .secondary, -90, 75)
                    marker("speaker.wave.2.fill", .secondary, 90, 75)
                } else if let clip = lab.clip, clip.split {
                    ForEach(StagePart.allCases.prefix(clip.kind == .six ? 6 : 4), id: \.self) { part in
                        instrument(part)
                    }
                } else if lab.clip?.channels.count == 2 {
                    marker("speaker.wave.2.fill", tint, scene - lab.width / 2, 78)
                    marker("speaker.wave.2.fill", tint, scene + lab.width / 2, 78)
                } else {
                    marker(demo ? "cloud.rain.fill" : "speaker.wave.2.fill", tint, scene, 78)
                }
            }
            .frame(width: diameter, height: diameter)
            .contentShape(Circle())
            .onTapGesture { location in
                let x = Double(location.x - diameter / 2)
                let y = Double(diameter / 2 - location.y)
                guard !dry && !lab.loading, hypot(x, y) > 24 else { return }
                if demo { lab.orbit = false }
                lab.center = HeadPose.wrap(atan2(x, y) * 180 / .pi - (lab.fixed ? 0 : lab.direction.yaw))
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 3)
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.2), value: dry)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(dry ? "原音" : "声场方向")
        .accessibilityValue(dry ? "已旁通空间效果" : "\(Int(lab.sceneCenter.rounded())) 度")
        .accessibilityHint("点击圆周或在声场微调中调整方向")
    }

    @ViewBuilder private func instrument(_ part: StagePart) -> some View {
        let i = part.rawValue
        let a = scene + lab.mix.angles[i]
        let base = part == .voice ? 51.0 : 74.0
        let r = min(88, base + Double(lab.mix.distances[i] - 1) * 9)
        let level = lab.mix.gain(part) > 0 ? 1.0 : 0.24
        if part == .band && lab.width > 20 {
            marker(part.symbol, part.tint, a - lab.width / 2, r).opacity(level)
            marker(part.symbol, part.tint, a + lab.width / 2, r).opacity(level)
        } else {
            marker(part.symbol, part.tint, a, r).opacity(level)
        }
    }

    private func marker(_ symbol: String, _ color: Color, _ angle: Double, _ radius: Double) -> some View {
        let radians = angle * .pi / 180
        return Image(systemName: symbol)
            .font(.system(size: 14, weight: .medium))
            .foregroundStyle(.white)
            .frame(width: 31, height: 31)
            .background(color.gradient, in: Circle())
            .offset(x: CGFloat(radius * sin(radians)), y: CGFloat(-radius * cos(radians)))
    }
}

struct SaveSpatialMix: UIViewControllerRepresentable {
    let result: SpatialExport
    let finished: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator(finished) }

    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        let picker = UIDocumentPickerViewController(forExporting: [result.url], asCopy: true)
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ uiViewController: UIDocumentPickerViewController, context: Context) {}

    @MainActor final class Coordinator: NSObject, UIDocumentPickerDelegate {
        private let finished: () -> Void
        init(_ finished: @escaping () -> Void) { self.finished = finished }
        func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) { finished() }
        func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) { finished() }
    }
}
