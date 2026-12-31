import SwiftUI
import SwiftData

/// App 入口（参考 Sound Connect 原版的三标签结构）：
/// 「我的设备」为耳机控制主界面，「探索」为使用数据统计（不含新闻），「菜单」为账号、云端与数据管理。
struct RootView: View {
    @Environment(\.modelContext) private var context
    @State private var selectedTab = 0
    @State private var discoverSection = 0
    @State private var alertMessage: String?

    var body: some View {
        TabView(selection: $selectedTab) {
            NavigationStack {
                HeadphoneHomeView {
                    discoverSection = 0
                    selectedTab = 1
                }
            }
            .tabItem { Label("我的设备", systemImage: "headphones") }
            .tag(0)

            NavigationStack {
                UsageDataView(selectedSection: $discoverSection)
            }
            .tabItem { Label("探索", systemImage: "sparkles") }
            .tag(1)

            NavigationStack {
                MenuView()
            }
            .tabItem { Label("菜单", systemImage: "line.3.horizontal") }
            .tag(2)
        }
        .task { await runAutomationIfNeeded() }
        .alert("Sound Archive", isPresented: Binding(get: { alertMessage != nil }, set: { if !$0 { alertMessage = nil } })) {
            Button("确定", role: .cancel) { alertMessage = nil }
        } message: { Text(alertMessage ?? "") }
    }

    /// 仅在设置了自动化环境变量时执行：可选自动导入，再依次切换页面供录屏使用。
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

    /// 0 = 我的设备；1–4 = 探索的总览/指标/统计/设备；5 = 菜单。
    @MainActor
    private func applyAutomationTab(_ tab: Int) {
        switch tab {
        case 0:
            selectedTab = 0
        case 1...4:
            discoverSection = tab - 1
            selectedTab = 1
        default:
            selectedTab = 2
        }
    }
}
