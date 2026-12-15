import SwiftUI

@main
struct eLibraryApp: App {
    @StateObject private var account = Account()
    @StateObject private var library = LibraryStore()
    @StateObject private var downloads = Downloads()
    @StateObject private var fonts = FontStore()

    var body: some Scene {
        WindowGroup {
            RootView()
                .environmentObject(account)
                .environmentObject(library)
                .environmentObject(downloads)
                .environmentObject(fonts)
                .preferredColorScheme(.dark)
                .tint(Theme.accent)
                .onOpenURL { url in Task { await library.importFiles([url]) } }
                .task {
                    await account.autoPickServer()
                    await account.refreshQuota()
                }
        }
    }
}
