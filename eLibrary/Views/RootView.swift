import SwiftUI

enum AppTab: String, CaseIterable, Identifiable {
    case library = "Library", discover = "Discover", settings = "Settings"
    var id: String { rawValue }
    var icon: String {
        switch self {
        case .library: return "books.vertical.fill"
        case .discover: return "magnifyingglass"
        case .settings: return "slider.horizontal.3"
        }
    }
}

struct ReaderRequest: Identifiable { let book: LocalBook; var id: String { book.id } }

struct RootView: View {
    @EnvironmentObject var library: LibraryStore
    @EnvironmentObject var fonts: FontStore
    @State private var tab: AppTab = .library
    @State private var reader: ReaderRequest?
    @Namespace private var pill

    var body: some View {
        ZStack(alignment: .bottom) {
            Theme.bg.ignoresSafeArea()
            Group {
                switch tab {
                case .library: LibraryView(openBook: open, goDiscover: { withAnimation(.snappy) { tab = .discover } })
                case .discover: DiscoverView(openBook: open)
                case .settings: SettingsView()
                }
            }
            .transition(.opacity)
            tabBar
        }
        .fullScreenCover(item: $reader) { req in
            ReaderScreen(book: req.book, library: library, fonts: fonts) { reader = nil }
                .environmentObject(fonts)
        }
    }

    private func open(_ b: LocalBook) {
        guard b.readable else { return }
        library.markOpened(b.id)
        reader = ReaderRequest(book: b)
    }

    /// Floating Liquid Glass pill. Icons only until selected, so it stays small and out of the way.
    private var tabBar: some View {
        HStack(spacing: 4) {
            ForEach(AppTab.allCases) { t in
                Button { withAnimation(.snappy(duration: 0.3)) { tab = t } } label: {
                    HStack(spacing: 7) {
                        Image(systemName: t.icon).font(.system(size: 17, weight: .semibold))
                        if tab == t { Text(t.rawValue).font(.system(size: 15, weight: .semibold)).lineLimit(1) }
                    }
                    .foregroundStyle(tab == t ? Color.black : Color.white.opacity(0.85))
                    .padding(.horizontal, tab == t ? 18 : 16)
                    .frame(height: 46)
                    .background {
                        if tab == t { Capsule().fill(Theme.accent).matchedGeometryEffect(id: "sel", in: pill) }
                    }
                    .contentShape(Capsule())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(5)
        .glass(Capsule(), interactive: true)
        .padding(.bottom, 8)
    }
}
