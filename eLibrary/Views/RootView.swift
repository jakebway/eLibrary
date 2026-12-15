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

    /// A plain bar: three icons with labels, amber for the one you're on.
    private var tabBar: some View {
        HStack(spacing: 0) {
            ForEach(AppTab.allCases) { t in
                Button { tab = t } label: {
                    VStack(spacing: 4) {
                        Image(systemName: t.icon).font(.system(size: 20, weight: .semibold))
                        Text(t.rawValue).font(.system(size: 11, weight: .semibold))
                    }
                    .foregroundStyle(tab == t ? Theme.accent : Theme.text3)
                    .frame(maxWidth: .infinity, minHeight: 50)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.top, 6)
        .background(Theme.bg.opacity(0.96).ignoresSafeArea(edges: .bottom))
        .overlay(alignment: .top) { Divider().overlay(Theme.line) }
    }
}
