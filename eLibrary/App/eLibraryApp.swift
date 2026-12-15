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
                    if phase == .active {
                        Task { await library.rescan() }
                        Task { await account.keepFastest(maxAge: 600) }
                    }
                }
                .task {
                    MLPanelDetector.warmUp()
                    BrowserModel.shared.attach(library)
                    // The server test starts at once, alongside the library scan, so Discover isn't stuck on a dead server.
                    Task { await account.autoPickServer(); await account.refreshQuota() }
                    await library.rescan()
                }
                .task {
                    // While the app is open, re-check every 15 minutes.
                    while !Task.isCancelled {
                        try? await Task.sleep(nanoseconds: 15 * 60 * 1_000_000_000)
                        await account.keepFastest(maxAge: 14 * 60)
                    }
                }
        }
    }
}
