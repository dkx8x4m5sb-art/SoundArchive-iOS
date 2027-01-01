import SwiftUI
import SwiftData

@main
struct SoundArchiveApp: App {
    var body: some Scene {
        WindowGroup {
            RootView()
                .modifier(SceneAppearance())
                .environment(\.locale, Locale(identifier: "zh_CN"))
        }
        .modelContainer(for: [ArchiveRecord.self, ArchiveDevice.self, ImportSession.self, SongPlay.self])
    }
}
