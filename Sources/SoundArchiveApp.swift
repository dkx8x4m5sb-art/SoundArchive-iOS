import SwiftUI
import SwiftData

@main
struct SoundArchiveApp: App {
    var body: some Scene {
        WindowGroup {
            RootView()
        }
        .modelContainer(for: [ArchiveRecord.self, ArchiveDevice.self, ImportSession.self])
    }
}
