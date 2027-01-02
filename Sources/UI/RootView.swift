import SwiftUI
import SwiftData

struct RootView: View {
    @Environment(\.modelContext) private var context
    @State private var session = SonySessionStore.shared
    @Environment(\.scenePhase) private var phase
    @AppStorage(MusicMonitor.key) private var musicEnabled = false
    @State private var selectedTab = 0
    @State private var discoverSection = 0
    @State private var alertMessage: String?
    private struct AudioDocument: Identifiable {
        let id = UUID()
        let url: URL
    }
    @State private var document: AudioDocument?

    var body: some View {
        TabView(selection: $selectedTab) {
            NavigationStack {
                HeadphoneHomeView {
                    discoverSection = 0
                    selectedTab = 1
                }
            }
            .tabItem { Label("耳机", systemImage: "headphones") }
            .tag(0)

            NavigationStack {
                UsageDataView(selectedSection: $discoverSection)
            }
            .tabItem { Label("使用报告", systemImage: "chart.bar.fill") }
            .tag(1)

            NavigationStack {
                MenuView()
            }
            .tabItem { Label("设置", systemImage: "gearshape") }
            .tag(2)
        }
        .onOpenURL { url in
            guard url.isFileURL else { return }
            document = AudioDocument(url: url)
        }
        .sheet(item: $document) { audio in
            NavigationStack {
                SpatialLabView(initialAudio: audio.url)
                    .toolbar {
                        ToolbarItem(placement: .confirmationAction) {
                            Button("完成") { document = nil }
                        }
                    }
            }.id(audio.id)
        }
        .task { await runAutomationIfNeeded() }
        .task(id: phase == .active && musicEnabled) {
            if phase == .active && musicEnabled {
                await MusicMonitor.shared.observe(in: context.container)
            }
        }
        .onChange(of: session.currentAccount?.id, initial: true) { _, account in
            guard account != nil, AutomationHooks.zipPath == nil, AutomationHooks.initialTab == nil,
                  !AutomationHooks.tourEnabled else { return }
            Task { await ArchiveSyncCoordinator.shared.sync(in: context) }
        }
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

    /// 0 = 耳机；1–4 = 报告分区；5 = 设置。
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
