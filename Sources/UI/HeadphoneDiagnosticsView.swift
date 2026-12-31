import SwiftUI

/// 诊断与连接说明：列出配件协议、连接说明与最近的控制会话日志。
struct HeadphoneDiagnosticsView: View {
    @State private var controller = SonyHeadphoneController.shared

    var body: some View {
        List {
            Section("连接说明") {
                Text("iOS 不允许第三方 App 直接使用蓝牙串口，这里与 Sound Connect 一样走 Sony 的 iAP2 协议（\(SonyHeadphoneController.protocolV2)）。同一时间只能有一个 App 占用控制会话，使用前请退出 Sony Sound Connect；耳机需先在系统「设置 → 蓝牙」中连接。")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }

            Section("已连接配件") {
                if controller.accessories.isEmpty {
                    Text("当前没有已连接的配件").font(.footnote).foregroundStyle(.secondary)
                } else {
                    ForEach(controller.accessories) { info in
                        VStack(alignment: .leading, spacing: 3) {
                            Text("\(info.name) · \(info.modelNumber.isEmpty ? "未知型号" : info.modelNumber)")
                                .font(.subheadline.weight(.medium))
                            Text(info.protocols.joined(separator: "、"))
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                        .padding(.vertical, 2)
                    }
                }
            }

            Section {
                if controller.log.isEmpty {
                    Text("暂无日志").font(.footnote).foregroundStyle(.secondary)
                } else {
                    ForEach(Array(controller.log.suffix(60).enumerated()), id: \.offset) { _, line in
                        Text(line)
                            .font(.caption.monospaced())
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
            } header: {
                Text("诊断日志")
            } footer: {
                if !controller.log.isEmpty {
                    Button("清空日志") { controller.clearLog() }
                        .font(.caption)
                }
            }
        }
        .navigationTitle("诊断与连接说明")
        .navigationBarTitleDisplayMode(.inline)
    }
}
