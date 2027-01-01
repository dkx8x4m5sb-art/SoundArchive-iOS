import SwiftUI

/// 常用预设可在首页直接切换。自定义推杆在单独页面操作，避免和主页滚动手势冲突。
struct EqualizerCard: View {
    @State private var controller = SonyHeadphoneController.shared
    @State private var refreshID = 0
    @State private var waited = false
    private var eq: HeadphoneEqualizer { controller.equalizer }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Label("均衡器", systemImage: "slider.vertical.3").font(.headline)
                Spacer()
                if eq.pending != nil { ProgressView().controlSize(.small) }
                if !eq.presets.isEmpty {
                    Menu {
                        ForEach(eq.presets) { preset in
                            Button {
                                controller.setEqPreset(preset.id)
                            } label: {
                                if eq.current == preset.id {
                                    Label(preset.displayName, systemImage: "checkmark")
                                } else {
                                    Text(preset.displayName)
                                }
                            }
                        }
                    } label: {
                        HStack(spacing: 5) {
                            Text(eq.current.map { eq.name(for: $0) } ?? "选择预设")
                            Image(systemName: "chevron.up.chevron.down").font(.caption.bold())
                        }
                        .frame(minHeight: 44)
                    }
                    .disabled(eq.available == false || eq.pending != nil)
                    .accessibilityLabel("切换均衡器预设")
                    .accessibilityValue(eq.current.map { eq.name(for: $0) } ?? "未知")
                }
            }
            .frame(minHeight: 44)

            if eq.supportsCustom {
                Divider()
                NavigationLink {
                    EqualizerEditor()
                } label: {
                    HStack {
                        Text("自定义音效")
                        Spacer()
                        if let curve = eq.curve {
                            CurveThumbnail(curve: curve).frame(width: 68, height: 29)
                        }
                        Image(systemName: "chevron.right").font(.caption.bold()).foregroundStyle(.tertiary)
                    }
                    .frame(minHeight: 52)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(eq.available == false)
            }

            if eq.available == false || eq.timedOut || eq.presets.isEmpty {
                HStack(spacing: 8) {
                    if eq.available == false {
                        Text("耳机暂时停用了均衡器，请稍后刷新。")
                    } else if eq.timedOut {
                        Text("耳机未确认切换，请刷新后重试。")
                    } else if eq.receivedCapability || waited {
                        Text("没有读到可用预设，请刷新或重新连接。")
                    } else {
                        ProgressView().controlSize(.small)
                        Text("正在读取预设…")
                    }
                    Spacer()
                    Button("刷新") {
                        waited = false
                        refreshID += 1
                        controller.refreshEqualizer()
                    }.frame(minHeight: 44).disabled(eq.pending != nil)
                }
                .font(.subheadline)
                .foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 7).padding(.horizontal, 18)
        .frostedCard(cornerRadius: 22)
        .task(id: refreshID) {
            do { try await Task.sleep(for: .seconds(4)) } catch { return }
            waited = true
        }
    }
}

struct CurveThumbnail: View {
    let curve: EqualizerCurve

    var body: some View {
        Canvas { context, size in
            let middle = size.height * 0.5
            var line = Path()
            var dots = Path()
            for (i, gain) in curve.gains.enumerated() {
                let x = 3 + CGFloat(i) * (size.width - 6) / 5
                let y = middle - (middle - 3) * CGFloat(gain) / 10
                let point = CGPoint(x: x, y: y)
                if i == 0 { line.move(to: point) } else { line.addLine(to: point) }
                dots.addEllipse(in: CGRect(x: x - 2, y: y - 2, width: 4, height: 4))
            }
            context.stroke(line, with: .color(.accentColor.opacity(0.55)), lineWidth: 1.5)
            context.fill(dots, with: .color(.accentColor))
        }.accessibilityHidden(true)
    }
}

struct EqualizerEditor: View {
    @State private var controller = SonyHeadphoneController.shared
    @State private var fine = false
    @State private var draft = EqualizerCurve.flat
    @State private var editing = false
    @State private var attempted: EqualizerCurve?
    @State private var sessionID: UUID?
    private var eq: HeadphoneEqualizer { controller.equalizer }
    private var writable: Bool {
        controller.state.isConnected && sessionID == controller.sessionID &&
            eq.available != false && eq.supportsCustom && (eq.pending == nil || eq.pendingCurve != nil)
    }

    var body: some View {
        ScrollView {
            VStack(spacing: 18) {
                if !controller.state.isConnected || (sessionID != nil && sessionID != controller.sessionID) {
                    ContentUnavailableView("连接已改变", systemImage: "headphones",
                                           description: Text("请返回设备页，重新打开均衡器。"))
                } else {
                    Picker("调节方式", selection: $fine) {
                        Text("三段调音").tag(false)
                        Text("六段精调").tag(true)
                    }.pickerStyle(.segmented)

                    VStack(spacing: 20) {
                        HStack {
                            Text(eq.current.map { eq.name(for: $0) } ?? "当前音效")
                                .font(.headline)
                            Spacer()
                            if eq.pending != nil {
                                ProgressView().controlSize(.small)
                                Text("同步中").foregroundStyle(.secondary).font(.subheadline)
                            } else {
                                Button("重置") {
                                    draft = .flat
                                    apply()
                                }.disabled(!writable || draft == .flat)
                            }
                        }
                        Group {
                            if fine {
                                fineControls
                            } else {
                                HStack(spacing: 14) {
                                    ForEach(0..<3, id: \.self) { index in
                                        ToneSlider(label: EqualizerCurve.groups[index],
                                                   value: binding(index, group: true),
                                                   onEditingChanged: { value in didEdit(value) })
                                    }
                                }
                                .padding(.horizontal, 6)
                            }
                        }
                        .disabled(!writable)
                    }
                    .padding(20)
                    .frostedCard(cornerRadius: 24)

                    VStack(alignment: .leading, spacing: 10) {
                        if eq.available == false || !eq.supportsCustom {
                            Text("均衡器暂不可用。").foregroundStyle(.secondary)
                            Button("重新读取") { controller.refreshEqualizer() }
                        } else if eq.timedOut, let attempted {
                            Text("耳机未确认更改，已显示上次读到的音效。")
                            Button("重试上次调节") { draft = attempted; apply() }
                        } else {
                            Text(fine ? "向右拖动增强该频段。重低音对应 Clear Bass。"
                                      : "向上拖动增强，向下拖动减弱。每个滑杆同时调节相邻的两个频段。")
                            Text("松手后写入耳机的自定义预设。连续调节时会保留最后一次设置。重置会将全部频段调至 0。")
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 8)
                }
            }
            .padding(18)
            .frame(maxWidth: 580)
            .frame(maxWidth: .infinity)
        }
        .background(Color(uiColor: .systemGroupedBackground))
        .navigationTitle("自定义音效")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            if sessionID == nil { sessionID = controller.sessionID }
            restore()
        }
        .onChange(of: eq.displayedCurve) { _, _ in restore() }
        .onChange(of: eq.pending) { _, _ in restore() }
    }

    private var fineControls: some View {
        VStack(spacing: 12) {
            ForEach(0..<6, id: \.self) { index in
                let name = EqualizerCurve.labels[index]
                VStack(spacing: 2) {
                    HStack {
                        Text(name)
                        Spacer()
                        Text(signedGain(draft.gains[index]))
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                    }
                    .font(.subheadline.weight(.medium))
                    Slider(value: binding(index, group: false), in: -10...10, step: 1, onEditingChanged: { value in didEdit(value) })
                        .accessibilityLabel(name)
                        .accessibilityValue(signedGain(draft.gains[index]))
                        .accessibilityAdjustableAction { direction in
                            guard writable else { return }
                            if direction == .increment { draft.setBand(index, to: draft.gains[index] + 1) }
                            else if direction == .decrement { draft.setBand(index, to: draft.gains[index] - 1) }
                            else { return }
                            apply()
                        }
                }
            }
        }
    }

    private func binding(_ index: Int, group: Bool) -> Binding<Double> {
        Binding(get: { Double(group ? draft.group(index) : draft.gains[index]) },
                set: { value in
                    if group { draft.setGroup(index, to: Int(value.rounded())) }
                    else { draft.setBand(index, to: Int(value.rounded())) }
                })
    }

    private func didEdit(_ active: Bool) {
        editing = active
        if !active { apply() }
    }

    private func apply() {
        guard writable else { restore(); return }
        attempted = draft
        controller.setEqCurve(draft)
    }

    private func restore() {
        guard !editing else { return }
        draft = eq.displayedCurve ?? .flat
    }
}

private func signedGain(_ value: Int) -> String { value > 0 ? "+\(value)" : "\(value)" }

/// 原生 Slider 保留系统滑块的手势、辅助功能和步进反馈。
struct ToneSlider: View {
    let label: String
    @Binding var value: Double
    var onEditingChanged: (Bool) -> Void

    var body: some View {
        VStack(spacing: 14) {
            Text(signedGain(Int(value)))
                .font(.title2.weight(.semibold).monospacedDigit())
                .contentTransition(.numericText())
            ZStack {
                Capsule().fill(Color(uiColor: .tertiarySystemFill))
                    .frame(width: 62, height: 236)
                HStack {
                    Capsule().frame(width: 6, height: 2)
                    Spacer()
                    Capsule().frame(width: 6, height: 2)
                }
                .foregroundStyle(.tertiary)
                .frame(width: 52)
                Slider(value: $value, in: -10...10, step: 1, onEditingChanged: onEditingChanged)
                    .frame(width: 214, height: 48)
                    .rotationEffect(.degrees(-90))
                    .frame(width: 48, height: 214)
                    .accessibilityLabel(label)
                    .accessibilityValue(signedGain(Int(value)))
                    .accessibilityAdjustableAction { direction in
                        if direction == .increment { value = min(10, value + 1) }
                        else if direction == .decrement { value = max(-10, value - 1) }
                        else { return }
                        onEditingChanged(false)
                    }
            }
            Text(label).font(.subheadline.weight(.medium))
        }.frame(maxWidth: .infinity)
    }
}
