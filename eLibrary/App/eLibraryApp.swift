import SwiftUI

@main
struct eLibraryApp: App {
    @StateObject private var account = Account()
    @StateObject private var library = LibraryStore()
    @StateObject private var downloads = Downloads()

    var body: some Scene {
        WindowGroup {
            RootView()
                .environmentObject(account)
                .environmentObject(library)
                .environmentObject(downloads)
                .preferredColorScheme(.dark)
                .tint(Theme.accent)
                .onOpenURL { url in Task { await library.importFiles([url]) } }
                .task { await account.refreshQuota() }
        }
    }
}
