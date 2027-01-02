import SwiftUI

struct HeadphoneValidation: View {
    let lab: SpatialLab

    var body: some View {
        if !lab.active {
            TrackerOptions(lab: lab)
            if lab.clip?.kind == .demo {
                Button("定点验证左右转头", systemImage: "scope") { lab.testHeadTurn() }
                    .disabled(lab.loading || lab.probing || SonyHeadphoneController.shared.gatt.busy)
                Text("将关闭自动绕行，循环播放正前方的雨声。先正视前方，收到姿态后缓慢向两侧各转约 20°，每侧停半秒。")
                    .font(.footnote).foregroundStyle(.secondary)
            }
        }
        if lab.running && !lab.paused && lab.source == .headphones {
            let results = lab.evidence
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    check("左转", passed: results.left && !results.lost)
                    Spacer()
                    Text("\(results.frames) 帧").monospacedDigit().foregroundStyle(.secondary)
                    Spacer()
                    check("右转", passed: results.right && !results.lost)
                }.font(.subheadline)
                Text(results.guidance).font(.callout.weight(.medium))
                if lab.bypass || lab.orbiting || !lab.fixed {
                    Text("仅检测耳机动作。试听定位时请选择空间音频、固定声场并关闭自动绕行。")
                        .font(.footnote).foregroundStyle(.secondary)
                }
            }.accessibilityElement(children: .combine)
        }
        if !lab.playbackDiagnostic.isEmpty {
            DisclosureGroup("上次播放的追踪报告") {
                Text(lab.playbackDiagnostic)
                    .font(.footnote).foregroundStyle(.secondary).textSelection(.enabled)
                ShareLink("分享脱敏报告", item: lab.playbackDiagnostic)
            }
        }
    }

    private func check(_ label: String, passed: Bool) -> some View {
        Label(label, systemImage: passed ? "checkmark.circle.fill" : "circle")
            .foregroundStyle(passed ? Color.green : .secondary)
            .accessibilityValue(passed ? "已验证" : "待验证")
    }
}
