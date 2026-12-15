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
    @State private var duoStrip: CGFloat = 0     // remembered, so hiding the status bar can't flip the layout back to a bottom bar

    var body: some View {
        GeometryReader { geo in
            // On the folded iPhone Duo the system keeps a strip on the trailing edge for the status widget and camera.
            // The layout itself stays left of it (so taps behave like everywhere else); the pages are widened by the
            // strip so they draw under it (no black bar), and the pill is shifted into it, centred under the widget.
            // On every other screen shape it is a normal bottom bar.
            let seen = geo.safeAreaInsets.trailing
            let strip = seen > 30 ? seen : duoStrip
            let side = strip > 30
            ZStack(alignment: .bottomTrailing) {
                Theme.bg.ignoresSafeArea()
                Group {
                    switch tab {
                    case .library: LibraryView(openBook: open, goDiscover: { withAnimation(.snappy) { tab = .discover } })
                    case .discover: DiscoverView(openBook: open)
                    case .settings: SettingsView()
                    }
                }
                .environment(\.stripInset, side ? strip : 0)
                .safeAreaInset(edge: .bottom, spacing: 0) { if !side { bottomBar } }
                .ignoresSafeArea(.container, edges: .trailing)
                .frame(width: geo.size.width + (side ? strip : 0), height: geo.size.height)
                .frame(width: geo.size.width, height: geo.size.height, alignment: .leading)
                .transition(.opacity)

                if side {
                    VStack(spacing: 12) {
                        if tab == .settings { statCircles.transition(.opacity) }
                        sideBar
                    }
                    .offset(x: (strip + 60) / 2)        // the 60 pt column moves from the content's edge to the strip's middle
                    .padding(.bottom, 12)
                    .animation(.snappy, value: tab)
                }
            }
            .onChange(of: seen) { _, v in if v > 30 { duoStrip = v } }
            .onAppear { if seen > 30 { duoStrip = seen } }
        }
        .fullScreenCover(item: $reader) { req in
            if req.book.isComic {
                ComicReaderScreen(book: req.book, library: library) { reader = nil }
                    .statusBarHidden(true)
            } else {
                ReaderScreen(book: req.book, library: library, fonts: fonts) { reader = nil }
                    .environmentObject(fonts)
                    .statusBarHidden(true)
            }
        }
    }

    /// The window's own trailing inset: the Duo's status strip. Unlike the view's, it stays put when pages draw under the strip.
    private static func windowTrailing() -> CGFloat {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let windows: [UIWindow] = scenes.flatMap { $0.windows }
        return windows.first(where: { $0.isKeyWindow })?.safeAreaInsets.right ?? 0
    }

    private func open(_ b: LocalBook) {
        guard b.readable else { return }
        library.markOpened(b.id)
        reader = ReaderRequest(book: b)
    }

    /// A vertical Liquid Glass pill in the trailing column, below the status bar and camera, bottom aligned
    /// (Apple's HIG for iPhone Duo: bars move to the side, tab bars stay bottom aligned).
    private var sideBar: some View {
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
        .background(Color(white: 0.1).opacity(0.9), in: Capsule())     // mostly opaque, so covers never show through
        .glass(Capsule())
    }

    /// Library numbers as little circles above the pill (Settings, folded Duo only), instead of rows in a card.
    private var statCircles: some View {
        let finished = library.books.filter(\.finished).count
        let seconds = library.books.compactMap(\.readSeconds).reduce(0, +)
        let time = seconds < 60 ? "0m" : seconds < 3600 ? "\(Int(seconds / 60))m" : String(format: "%.1fh", seconds / 3600)
        return VStack(spacing: 10) {
            circle("\(library.books.count)", "books")
            circle("\(finished)", "finished")
            circle(time, "reading")
        }
    }

    private func circle(_ value: String, _ label: String) -> some View {
        VStack(spacing: 0) {
            Text(value).font(.system(size: 20, weight: .bold, design: .rounded)).foregroundStyle(.white)
                .lineLimit(1).minimumScaleFactor(0.6)
            Text(label).font(.system(size: 9, weight: .semibold)).foregroundStyle(Theme.text2)
        }
        .frame(width: 60, height: 60)
        .background(Color(white: 0.1).opacity(0.9), in: Circle())
        .glass(Circle())
        .accessibilityElement(children: .combine)
    }

    /// Full-width Liquid Glass bar for every other screen shape.
    private var bottomBar: some View {
        HStack(spacing: 0) {
            ForEach(AppTab.allCases) { t in
                Button { withAnimation(.snappy) { tab = t } } label: {
                    VStack(spacing: 4) {
                        Image(systemName: t.icon).font(.system(size: 20, weight: .semibold))
                        Text(t.rawValue).font(.system(size: 11, weight: .semibold))
                    }
                    .foregroundStyle(tab == t ? Theme.accent : Color.white.opacity(0.6))
                    .frame(maxWidth: .infinity, minHeight: Theme.controlHeight)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.top, 6)
        .background { Color.clear.glass(Rectangle()).ignoresSafeArea() }
    }
}
