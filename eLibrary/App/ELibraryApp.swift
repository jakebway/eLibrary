import SwiftUI

@main
struct ELibraryApp: App {
    init() {
        // Generous image cache so covers scroll smoothly and work offline once seen.
        URLCache.shared = URLCache(memoryCapacity: 64 << 20, diskCapacity: 512 << 20)
    }

    var body: some Scene {
        WindowGroup {
            RootView()
                .environmentObject(AppState.shared)
                .environmentObject(Library.shared)
                .environmentObject(DownloadCenter.shared)
                .preferredColorScheme(.dark)
                .tint(Theme.accent)
        }
    }
}

/// Book currently open in the reader (full screen).
struct OpenBook: Identifiable, Equatable {
    var id: String { book.id }
    var book: LocalBook
}

struct RootView: View {
    @EnvironmentObject var app: AppState
    @EnvironmentObject var library: Library
    @EnvironmentObject var downloads: DownloadCenter
    @Environment(\.scenePhase) private var phase
    @State private var reading: OpenBook?
    @State private var toast: (icon: String, text: String)?

    var body: some View {
        GeometryReader { geo in
            TabView(selection: $app.tab) {
                LibraryView(open: open)
                    .tabItem { Label("Library", systemImage: "books.vertical.fill") }
                    .tag(AppState.Tab.library)
                DiscoverView(open: open)
                    .tabItem { Label("Discover", systemImage: "sparkle.magnifyingglass") }
                    .tag(AppState.Tab.discover)
                AccountView()
                    .tabItem { Label("Account", systemImage: "person.crop.circle") }
                    .tag(AppState.Tab.account)
            }
            .environment(\.cameraGuard, DuoLayout.guardWidth(size: geo.size))
        }
        .background(Theme.bg.ignoresSafeArea())
        .overlay(alignment: .bottom) {
            if let toast {
                Toast(icon: toast.icon, text: toast.text)
                    .padding(.horizontal, 24).padding(.bottom, 96)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
                    .onTapGesture { withAnimation { self.toast = nil } }
            }
        }
        .fullScreenCover(item: $reading) { ob in
            ReaderScreen(book: ob.book)
        }
        .task { await app.ensureServer(); await app.loadProfile() }
        .onChange(of: phase) { _, p in if p == .active { library.rescan() } }
        .onChange(of: downloads.justFinished) { _, b in
            guard let b else { return }
            show("checkmark.circle.fill", "\(b.title) is in your library")
            downloads.justFinished = nil
        }
        .onChange(of: downloads.lastError) { _, e in
            guard let e else { return }
            show("exclamationmark.triangle.fill", e)
            downloads.lastError = nil
        }
        .onOpenURL { url in
            let n = library.importFiles([url])
            if n > 0 { show("plus.circle.fill", "Added to your library") }
        }
    }

    private func open(_ b: LocalBook) {
        if b.isReadable { reading = OpenBook(book: b) } else { Share.file(b.fileURL) }
    }

    private func show(_ icon: String, _ text: String) {
        withAnimation(.spring(duration: 0.4)) { toast = (icon, text) }
        let t = text
        DispatchQueue.main.asyncAfter(deadline: .now() + 3.2) {
            if toast?.text == t { withAnimation(.easeOut) { toast = nil } }
        }
    }
}
