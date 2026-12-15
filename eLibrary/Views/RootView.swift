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

    var body: some View {
        ZStack(alignment: .bottomTrailing) {
            Theme.bg.ignoresSafeArea()
            Group {
                switch tab {
                case .library: LibraryView(openBook: open, goDiscover: { withAnimation(.snappy) { tab = .discover } })
                case .discover: DiscoverView(openBook: open)
                case .settings: SettingsView()
                }
            }
            .padding(.trailing, 68)         // room for the side bar
            .transition(.opacity)
            tabBar
        }
        .fullScreenCover(item: $reader) { req in
            if req.book.isComic {
                ComicReaderScreen(book: req.book, library: library) { reader = nil }
            } else {
                ReaderScreen(book: req.book, library: library, fonts: fonts) { reader = nil }
                    .environmentObject(fonts)
            }
        }
    }

    private func open(_ b: LocalBook) {
        guard b.readable else { return }
        library.markOpened(b.id)
        reader = ReaderRequest(book: b)
    }

    /// A vertical Liquid Glass pill on the trailing edge, bottom-aligned, below the status bar and camera, which is where
    /// iPhone Duo puts tab bars (Apple's HIG: bars move to the side of the display, tab bars stay bottom aligned).
    private var tabBar: some View {
        VStack(spacing: 6) {
            ForEach(AppTab.allCases) { t in
                Button { withAnimation(.snappy) { tab = t } } label: {
                    Image(systemName: t.icon)
                        .font(.system(size: 20, weight: .semibold))
                        .foregroundStyle(tab == t ? Theme.accent : Color.white.opacity(0.6))
                        .frame(width: 48, height: 48)
                        .background(tab == t ? Color.white.opacity(0.14) : Color.clear, in: Circle())
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(t.rawValue)
                .accessibilityAddTraits(tab == t ? .isSelected : [])
            }
        }
        .padding(6)
        .glass(Capsule())
        .padding(.trailing, 8).padding(.bottom, 12)
    }
}
