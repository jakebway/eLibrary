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
    /// Tabs opened so far. Each stays alive after its first visit, so switching back is instant and nothing is lost.
    @State private var visited: Set<AppTab> = [.library]
    @State private var reselects: [AppTab: Int] = [:]
    @State private var reader: ReaderRequest?
    @StateObject private var chrome = ChromeState()
    @State private var topSeen: CGFloat = 0      // the status bar's height while it shows; the pages then add it back by hand
    @State private var duoStrip: CGFloat = 0     // remembered while folded, so hiding the status bar can't flip the layout to a bottom bar

    var body: some View {
        GeometryReader { geo in
            // On the folded iPhone Duo the system keeps a strip on the trailing edge for the status widget and camera.
            // The layout itself stays left of it (so taps behave like everywhere else); the pages are widened by the
            // strip so they draw under it (no black bar), and the pill is shifted into it, centred under the widget.
            // On every other screen shape it is a normal bottom bar.
            let seen = geo.safeAreaInsets.trailing
            // The inner (unfolded) screen is wider than 500 pt and has no strip, so never reuse the folded width there.
            let folded = geo.size.width + (seen > 30 ? seen : 0) <= 500
            let strip = seen > 30 ? seen : (folded ? duoStrip : 0)
            let cover = strip > 30                // folded: the pill lives in the system strip
            // Both unfolded Duo screens (portrait and landscape) have no strip but are nearly square, unlike any other
            // iPhone, so they get the same floating side pill, 12 pt in from the edge.
            let ratio = geo.size.width / max(geo.size.height, 1)
            let inner = !cover && UIDevice.current.userInterfaceIdiom == .phone && ratio > 0.6 && ratio < 1.6
            let side = cover || inner
            let wide = !cover && geo.size.width > 500
            ZStack(alignment: .bottomTrailing) {
                Theme.bg.ignoresSafeArea()
                ZStack {
                    ForEach(AppTab.allCases) { t in
                        if visited.contains(t) {
                            page(t)
                                .environment(\.tabActive, tab == t)
                                .environment(\.reselect, reselects[t] ?? 0)
                                .opacity(tab == t ? 1 : 0)
                                .allowsHitTesting(tab == t)
                                .accessibilityHidden(tab != t)
                        }
                    }
                }
                .environment(\.stripInset, cover ? strip : 0)
                .environment(\.sideInset, inner ? 84 : 0)          // 12 in from the edge + 60 wide + 12 of air
                .safeAreaInset(edge: .bottom, spacing: 0) { if !side && !chrome.menuHidden { bottomBar.transition(.move(edge: .bottom)) } }
                // The pages draw under every system area and add the status bar's height back themselves. Hiding the
                // status bar then changes nothing the scroll view can see, so it can't jump or loop (FlashDown does the same).
                // On the unfolded screen only the top-right corner holds the status widget, so pages start at the top.
                .padding(.top, wide ? 0 : topSeen)    // the status bar always shows, so the page always keeps clear of it
                .ignoresSafeArea(.container, edges: [.trailing, .top])
                .frame(width: geo.size.width + (cover && seen > 30 ? strip : 0), height: geo.size.height)
                .frame(width: geo.size.width, height: geo.size.height, alignment: .leading)

                if side {
                    VStack(spacing: 12) {
                        if tab == .settings { statCircles.transition(.opacity) }
                        sideBar
                    }
                    .offset(x: cover ? (strip + 60) / 2 : 0)   // folded: the 60 pt column moves from the content's edge to the strip's middle
                    .padding(.trailing, cover ? 0 : 12)
                    .padding(.bottom, 12)
                    .opacity(chrome.menuHidden ? 0 : 1)
                    .offset(y: chrome.menuHidden ? 160 : 0)
                    .allowsHitTesting(!chrome.menuHidden)
                    .animation(ChromeState.animation, value: chrome.menuHidden)   // only the pill animates, never the page
                    .animation(.snappy(duration: 0.2), value: tab)
                }
            }
            .onChange(of: tab) { _, _ in withAnimation(ChromeState.animation) { chrome.hidden = false } }
            // Folding, unfolding or rotating re-lays everything out: start again with the menu and status bar showing.
            .onChange(of: Int(geo.size.width + geo.safeAreaInsets.leading + geo.safeAreaInsets.trailing)) { _, _ in chrome.keyboard = false; chrome.hidden = false }   // the whole screen's width: unlike the layout width it doesn't move when the status bar hides
            .onChange(of: seen) { _, v in if v > 30 { duoStrip = v } }
            .onAppear { if seen > 30 { duoStrip = seen }; topSeen = geo.safeAreaInsets.top }
            .onChange(of: geo.safeAreaInsets.top) { _, v in topSeen = v }
        }
        .environmentObject(chrome)
        // Only a keyboard that is really on screen hides the menu (folding and unfolding can post stray notifications).
        .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillChangeFrameNotification)) { note in
            let end = (note.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? NSValue)?.cgRectValue ?? .zero
            let up = end.height > 120 && end.minY < UIScreen.main.bounds.height - 1
            withAnimation(ChromeState.animation) { chrome.keyboard = up }
        }
        .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillHideNotification)) { _ in
            withAnimation(ChromeState.animation) { chrome.keyboard = false }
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

    @ViewBuilder private func page(_ t: AppTab) -> some View {
        switch t {
        case .library: LibraryView(openBook: open, goDiscover: { select(.discover) })
        case .discover: DiscoverView(openBook: open)
        case .settings: SettingsView()
        }
    }

    /// Switching tabs is instant, like a system tab bar. Tapping the tab you're on takes its page back to the top.
    private func select(_ t: AppTab) {
        if t == tab { reselects[t, default: 0] += 1; return }
        visited.insert(t)
        tab = t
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
                Button { select(t) } label: {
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
                Button { select(t) } label: {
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
