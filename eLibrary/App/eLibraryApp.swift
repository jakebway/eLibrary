import SwiftUI

@main
struct eLibraryApp: App {
    @StateObject private var account = Account()
    @StateObject private var library = LibraryStore()
    @StateObject private var downloads = Downloads()
    @StateObject private var fonts = FontStore()
    @StateObject private var readest = Readest()
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            RootView()
                .environmentObject(account)
                .environmentObject(library)
                .environmentObject(downloads)
                .environmentObject(fonts)
                .environmentObject(readest)
                .preferredColorScheme(.dark)
                .tint(Theme.accent)
                .onOpenURL { url in Task { await library.importFiles([url]) } }
                .onChange(of: scenePhase) { _, phase in
                    if phase == .active { Task { await library.rescan() } }
                }
                .task {
                    MLPanelDetector.warmUp()
                    BrowserModel.shared.attach(library)
                    await library.rescan()
                    await account.autoPickServer()
                    await account.refreshQuota()
                }
        }
    }
}
