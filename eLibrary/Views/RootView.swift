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
    @StateObject private var chrome = ChromeState()
    @State private var instance = String(UUID().uuidString.prefix(4))   // UI test readout: changes if this view's state is rebuilt
    @State private var taps = 0
    @State private var probe = "none"
    @State private var topSeen: CGFloat = 0      // the status bar's height while it shows; the pages then add it back by hand
    @State private var duoStrip: CGFloat = 0     // remembered while folded, so hiding the status bar can't flip the layout to a bottom bar

    var body: some View {
        // Everything here is laid out against the WHOLE screen (the root ignores every safe area) and the system insets
        // are added back by hand, read from the window. Hiding the status bar or the strip beside it therefore never
        // changes the layout width or height, so scrolling can't jump or loop while it comes and goes.
        GeometryReader { geo in
            let win = Self.windowInsets()
            let screenW = geo.size.width
            // Folded, the iPhone Duo keeps a strip on the trailing edge for the status widget and camera. Pages draw under
            // it (no black bar); the pill sits in it, centred under the widget.
            let folded = screenW <= 500
            let seenStrip = win.right
            let strip = seenStrip > 30 ? seenStrip : (folded ? duoStrip : 0)     // remembered while the status bar is away
            let cover = folded && strip > 30
            // Both unfolded Duo screens (portrait and landscape) have no strip but are nearly square, unlike any other
            // iPhone, so they get the same floating side pill, 12 pt in from the edge.
            let ratio = screenW / max(geo.size.height, 1)
            let inner = !cover && UIDevice.current.userInterfaceIdiom == .phone && ratio > 0.6 && ratio < 1.6
            let side = cover || inner
            let wide = !cover && screenW > 500
            ZStack(alignment: .bottomTrailing) {
                Theme.bg
                Group {
                    switch tab {
                    case .library: LibraryView(openBook: open, goDiscover: { tab = .discover })
                    case .discover: DiscoverView(openBook: open)
                    case .settings: SettingsView()
                    }
                }
                .id(tab)                  // a fresh page per tab, swapped at once
                .environment(\.stripInset, cover ? strip : 0)
                .safeAreaInset(edge: .bottom, spacing: 0) {
                    if !side && !chrome.menuHidden { bottomBar.padding(.bottom, win.bottom).transition(.move(edge: .bottom)) }
                }
                // The status bar's height, added by hand while it shows. On the unfolded screen only the top-right corner
                // holds the status widget, so pages start at the very top there.
                .padding(.top, wide || chrome.hidden ? 0 : topSeen)
                .padding(.leading, cover || wide ? 0 : win.left)
                .frame(width: screenW, height: geo.size.height, alignment: .topLeading)

                if side {
                    VStack(spacing: 12) {
                        if tab == .settings { statCircles.transition(.opacity) }
                        sideBar
                    }
                    .padding(.trailing, Self.off("left") ? 140 : (cover ? max(8, (strip - 60) / 2) : 12))   // folded: centred in the strip
                    .padding(.bottom, 12 + win.bottom)
                    .modifier(PillHide(hidden: chrome.menuHidden, enabled: !Self.off("hidemods")))
                    .animation(.snappy, value: tab)
                }
            }
            .overlay {
                if Self.off("probe") {
                    // UI test: a see-through layer over everything that records where touches land.
                    Color.white.opacity(0.001)
                        .onTapGesture(coordinateSpace: .global) { p in probe = "\(Int(p.x)),\(Int(p.y))" }
                }
            }
            .overlay(alignment: .topLeading) {
                if Self.uiTest {
                    Text("probe=\(probe) tab=\(tab.rawValue) taps=\(taps) id=\(instance) hidden=\(chrome.hidden) kb=\(chrome.keyboard) \(Self.windowStack())")
                        .font(.system(size: 8)).foregroundStyle(.white.opacity(0.5))
                        .accessibilityIdentifier("debug.root")
                        .allowsHitTesting(false)
                }
            }
            .frame(width: screenW, height: geo.size.height)
            .onChange(of: tab) { _, _ in withAnimation(ChromeState.animation) { chrome.hidden = false } }
            // Folding, unfolding or rotating changes the screen's width: start again with the menu and status bar showing.
            .onChange(of: Int(screenW)) { _, _ in
                chrome.keyboard = false; chrome.hidden = false
                let w = Self.windowInsets()
                if w.right > 30 { duoStrip = w.right }
                if !chrome.hidden { topSeen = w.top }
            }
            .onChange(of: chrome.hidden) { _, hidden in if !hidden { topSeen = Self.windowInsets().top } }
            .onAppear {
                let w = Self.windowInsets()
                if w.right > 30 { duoStrip = w.right }
                topSeen = w.top
            }
        }
        .modifier(IgnoreAll(enabled: !Self.off("safe")))
        .background(Theme.bg.ignoresSafeArea())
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

    /// The window's own safe-area insets (status bar, home indicator, the Duo's strip). Unlike the view's, they are
    /// there even though the root draws under all of them.
    private static let uiTest = ProcessInfo.processInfo.arguments.contains("-uitestDebug")
    /// UI test experiments: each turns one suspect off, to find what swallows taps on the pill.
    private static func off(_ name: String) -> Bool { ProcessInfo.processInfo.arguments.contains("-v_" + name) }

    /// What UIKit has stacked in the key window (UI test readout).
    private static func windowStack() -> String {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let wins: [UIWindow] = scenes.flatMap { $0.windows }
        return wins.map { w in
            "W(\(Int(w.windowLevel.rawValue)) key=\(w.isKeyWindow) hidden=\(w.isHidden) \(Int(w.bounds.width))x\(Int(w.bounds.height)) subs=" +
            w.subviews.map { v in "\(type(of: v))[\(Int(v.frame.minX)),\(Int(v.frame.minY)) \(Int(v.frame.width))x\(Int(v.frame.height)) a=\(v.alpha) h=\(v.isHidden) ui=\(v.isUserInteractionEnabled)]" }.joined(separator: ",") + ")"
        }.joined(separator: " ")
    }

    private static func windowInsets() -> UIEdgeInsets {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let windows: [UIWindow] = scenes.flatMap { $0.windows }
        return (windows.first(where: { $0.isKeyWindow }) ?? windows.first)?.safeAreaInsets ?? .zero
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
                Button { taps += 1; tab = t } label: {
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
        .modifier(PillGlass(enabled: !Self.off("glass")))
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
                Button { taps += 1; tab = t } label: {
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

private struct PillHide: ViewModifier {
    let hidden: Bool
    let enabled: Bool
    func body(content: Content) -> some View {
        if enabled {
            content
                .opacity(hidden ? 0 : 1)
                .offset(y: hidden ? 160 : 0)
                .allowsHitTesting(!hidden)
                .animation(ChromeState.animation, value: hidden)   // only the pill animates, never the page
        } else {
            content
        }
    }
}

private struct PillGlass: ViewModifier {
    let enabled: Bool
    func body(content: Content) -> some View {
        if enabled { content.glass(Capsule()) } else { content }
    }
}

private struct IgnoreAll: ViewModifier {
    let enabled: Bool
    func body(content: Content) -> some View {
        if enabled { content.ignoresSafeArea(.all, edges: .all) } else { content }
    }
}
