import SwiftUI
import SwiftData

/// App 入口：主界面是耳机控制首页，使用数据作为二级页面，从首页耳机下方进入。
struct RootView: View {
    enum Route: Hashable {
        case usage
    }

    @Environment(\.modelContext) private var context
    @State private var path: [Route] = []
    @State private var usageSection = 0
    @State private var alertMessage: String?

    var body: some View {
        NavigationStack(path: $path) {
            HeadphoneHomeView {
                usageSection = 0
                path = [.usage]
            }
            .navigationDestination(for: Route.self) { route in
                switch route {
                case .usage:
                    UsageDataView(selectedSection: $usageSection)
                }
            }
        }
        .tint(.primary)
        .task { await runAutomationIfNeeded() }
        .alert("Sound Archive", isPresented: Binding(get: { alertMessage != nil }, set: { if !$0 { alertMessage = nil } })) {
            Button("确定", role: .cancel) { alertMessage = nil }
        } message: { Text(alertMessage ?? "") }
    }

    /// 仅在设置了自动化环境变量时执行：可选自动导入，再依次切换首页与使用数据分区供录屏使用。
    @MainActor
    private func runAutomationIfNeeded() async {
        if let message = await AutomationHooks.autoImport(into: context), !AutomationHooks.tourEnabled {
            alertMessage = message
        }
        if let tab = AutomationHooks.initialTab {
            applyAutomationTab(tab)
            return
        }
        guard AutomationHooks.tourEnabled else { return }
        for tab in 0...5 {
            try? await Task.sleep(nanoseconds: 4_000_000_000)
            applyAutomationTab(tab)
        }
    }

    @MainActor
    private func applyAutomationTab(_ tab: Int) {
        if tab <= 0 {
            path = []
        } else {
            usageSection = min(max(tab - 1, 0), 4)
            path = [.usage]
        }
    }
}
