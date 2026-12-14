import SwiftUI
import UIKit

extension Color {
    init(hex: UInt32) {
        self.init(red: Double((hex >> 16) & 0xFF) / 255, green: Double((hex >> 8) & 0xFF) / 255, blue: Double(hex & 0xFF) / 255)
    }
}

/// Full-screen reader. Nothing sits over the page while reading; a tap in the middle brings up the controls.
struct ReaderScreen: View {
    let book: LocalBook
    @StateObject private var engine: ReaderEngine
    @State private var prefs = ReaderPrefs.saved
    @State private var chrome = true
    @State private var showSettings = false
    @State private var showTOC = false
    @State private var scrub: Double?
    @Environment(\.dismiss) private var dismiss

    init(book: LocalBook) {
        self.book = book
        _engine = StateObject(wrappedValue: ReaderEngine(book: book))
    }

    private var isText: Bool { book.format == "txt" }
    private var bg: Color { Color(hex: prefs.look.bg) }
    private var fg: Color { Color(hex: prefs.look.fg) }

    var body: some View {
        GeometryReader { geo in
            let cameraGuard = DuoLayout.guardWidth(size: geo.size)
            ZStack {
                bg.ignoresSafeArea()
                if isText {
                    TextReaderView(book: book, prefs: prefs, onTap: toggleChrome, progress: $engine.progress)
                        .ignoresSafeArea(edges: .bottom)
                } else if let f = engine.failure, !engine.ready {
                    failure(f)
                } else {
                    NavigatorHost(controller: engine.container)
                        .ignoresSafeArea()
                        .opacity(engine.ready ? 1 : 0)
                    if !engine.ready { ProgressView().tint(fg) }
                }
                footer
                if chrome { controls(cameraGuard: cameraGuard).transition(.opacity) }
            }
        }
        .statusBarHidden(!chrome)
        .preferredColorScheme(prefs.look.isDark ? .dark : .light)
        .animation(.easeInOut(duration: 0.22), value: chrome)
        .task {
            engine.onCenterTap = { toggleChrome() }
            Library.shared.update(book.id) { $0.lastOpened = Date() }
            if !isText { await engine.load(prefs: prefs) }
            try? await Task.sleep(nanoseconds: 1_300_000_000)
            if !showSettings && !showTOC { chrome = false }
        }
        .onChange(of: prefs) { _, p in
            ReaderPrefs.saved = p
            engine.apply(p)
        }
        .onDisappear { engine.close() }
        .sheet(isPresented: $showSettings) {
            ReaderSettingsSheet(prefs: $prefs, isPDF: engine.isPDF, isText: isText)
                .presentationDetents([.height(470), .large])
                .presentationDragIndicator(.visible)
                .presentationBackground(.regularMaterial)
        }
        .sheet(isPresented: $showTOC) {
            TOCSheet(entries: engine.toc, current: engine.chapter) { e in
                engine.go(to: e)
                showTOC = false
                chrome = false
            }
            .presentationDetents([.medium, .large])
            .presentationDragIndicator(.visible)
        }
    }

    private func toggleChrome() { chrome.toggle() }

    /// A quiet page indicator at the bottom while reading.
    private var footer: some View {
        VStack {
            Spacer()
            if !chrome && !engine.pageText.isEmpty && !isText {
                Text(engine.pageText)
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(fg.opacity(0.45))
                    .padding(.bottom, 10)
                    .allowsHitTesting(false)
            }
        }
    }

    private func controls(cameraGuard: CGFloat) -> some View {
        VStack(spacing: 0) {
            // Top: back and title on the left, clear of the Duo camera on the right.
            HStack(spacing: 10) {
                GlassIconButton("chevron.down") { dismiss() }
                VStack(alignment: .leading, spacing: 1) {
                    Text(book.title).font(.subheadline.weight(.semibold)).lineLimit(1)
                    if !engine.chapter.isEmpty {
                        Text(engine.chapter).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                    }
                }
                .padding(.horizontal, 16).frame(height: 44)
                .modifier(GlassCapsule())
                Spacer(minLength: 0)
            }
            .padding(.leading, 14)
            .padding(.trailing, 14 + cameraGuard)
            .padding(.top, 6)

            Spacer()

            // Bottom: progress scrubber and the reading tools.
            VStack(spacing: 14) {
                if !isText {
                    HStack(spacing: 12) {
                        Text(scrub.map { "\(Int($0 * 100))%" } ?? engine.pageText)
                            .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                            .frame(minWidth: 70, alignment: .leading)
                        Slider(value: Binding(get: { scrub ?? engine.progress }, set: { scrub = $0 }), in: 0...1, onEditingChanged: { editing in
                            if !editing, let s = scrub { engine.go(toProgress: s); scrub = nil }
                        })
                        .tint(Theme.accent)
                    }
                }
                HStack(spacing: 0) {
                    tool("list.bullet", "Contents", enabled: !engine.toc.isEmpty) { showTOC = true }
                    tool("textformat.size", "Display") { showSettings = true }
                    tool(prefs.look.isDark ? "sun.max" : "moon", prefs.look.isDark ? "Light" : "Dark") {
                        prefs.look = prefs.look.isDark ? .paper : .black
                    }
                    if !isText {
                        tool("chevron.left", "Back") { engine.turn(forward: false) }
                        tool("chevron.right", "Next") { engine.turn(forward: true) }
                    }
                }
            }
            .padding(.horizontal, 18).padding(.vertical, 14)
            .modifier(GlassRect(radius: 30))
            .padding(.horizontal, 12)
            .padding(.bottom, 8)
        }
        .foregroundStyle(prefs.look.isDark ? Color.white : Color.black)
    }

    private func tool(_ icon: String, _ label: String, enabled: Bool = true, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 4) {
                Image(systemName: icon).font(.system(size: 19, weight: .medium))
                Text(label).font(.system(size: 10, weight: .medium))
            }
            .frame(maxWidth: .infinity, minHeight: 46)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
        .opacity(enabled ? 1 : 0.35)
    }

    private func failure(_ text: String) -> some View {
        VStack(spacing: 16) {
            Image(systemName: "book.closed").font(.system(size: 44)).foregroundStyle(Theme.accent)
            Text(text).multilineTextAlignment(.center).foregroundStyle(fg)
            Button("Open in another app") { Share.file(book.fileURL) }.buttonStyle(PrimaryButtonStyle()).frame(maxWidth: 280)
            Button("Close") { dismiss() }.foregroundStyle(fg.opacity(0.7))
        }
        .padding(32)
    }
}

/// Puts the Readium navigator's view controller into SwiftUI.
struct NavigatorHost: UIViewControllerRepresentable {
    let controller: UIViewController
    func makeUIViewController(context: Context) -> UIViewController { controller }
    func updateUIViewController(_ vc: UIViewController, context: Context) {}
}

// MARK: - Display settings

struct ReaderSettingsSheet: View {
    @Binding var prefs: ReaderPrefs
    var isPDF: Bool
    var isText: Bool

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                HStack(spacing: 12) {
                    ForEach(ReaderPrefs.Look.allCases, id: \.self) { look in
                        Button { prefs.look = look } label: {
                            VStack(spacing: 6) {
                                Text("Aa").font(.system(size: 20, weight: .semibold, design: .serif))
                                    .foregroundStyle(Color(hex: look.fg))
                                    .frame(maxWidth: .infinity, minHeight: 56)
                                    .background(Color(hex: look.bg), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                                    .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous)
                                        .stroke(prefs.look == look ? Theme.accent : Color.gray.opacity(0.3), lineWidth: prefs.look == look ? 2.5 : 1))
                                Text(look.name).font(.caption).foregroundStyle(.secondary)
                            }
                        }
                        .buttonStyle(.plain)
                    }
                }

                if !isPDF {
                    HStack(spacing: 0) {
                        stepButton("textformat.size.smaller") { prefs.fontSize = max(0.6, (prefs.fontSize - 0.1).rounded(to: 0.1)) }
                        Text("\(Int((prefs.fontSize * 100).rounded()))%").font(.headline.monospacedDigit()).frame(maxWidth: .infinity)
                        stepButton("textformat.size.larger") { prefs.fontSize = min(2.6, (prefs.fontSize + 0.1).rounded(to: 0.1)) }
                    }
                    .background(Color.gray.opacity(0.15), in: Capsule())

                    if !isText {
                        VStack(alignment: .leading, spacing: 10) {
                            Text("Font").font(.subheadline.weight(.semibold))
                            ScrollView(.horizontal) {
                                HStack(spacing: 8) {
                                    ForEach(ReaderPrefs.fonts, id: \.1) { f in
                                        let on = (prefs.publisherStyles ? nil : prefs.font) == f.0
                                        Button {
                                            prefs.font = f.0
                                            if f.0 != nil { prefs.publisherStyles = false }
                                        } label: {
                                            Text(f.1)
                                                .font(f.0.map { Font.custom($0, size: 15) } ?? Font.system(size: 15, weight: .medium))
                                                .foregroundStyle(on ? Color.black : Color.primary)
                                                .padding(.horizontal, 14).padding(.vertical, 9)
                                                .background(on ? Theme.accent : Color.gray.opacity(0.18), in: Capsule())
                                        }
                                        .buttonStyle(.plain)
                                    }
                                }
                            }
                            .scrollIndicators(.hidden)
                        }
                        slider("Line spacing", value: $prefs.lineHeight, range: 1.0...2.2) { prefs.publisherStyles = false }
                        slider("Margins", value: $prefs.margins, range: 0.3...2.5) {}
                        Toggle("Justify text", isOn: Binding(get: { prefs.justify }, set: { prefs.justify = $0; prefs.publisherStyles = false }))
                        Toggle("Use the book's own layout", isOn: $prefs.publisherStyles)
                    }
                }
                if !isText {
                    Toggle(isPDF ? "Scroll pages continuously" : "Scroll instead of turning pages", isOn: $prefs.scroll)
                }
            }
            .tint(Theme.accent)
            .padding(.horizontal, 22)
            .padding(.top, 26)
            .padding(.bottom, 30)
        }
    }

    private func stepButton(_ icon: String, action: @escaping () -> Void) -> some View {
        Button(action: action) { Image(systemName: icon).font(.system(size: 18, weight: .semibold)).frame(width: 64, height: 48) }
            .buttonStyle(.plain)
    }

    private func slider(_ title: String, value: Binding<Double>, range: ClosedRange<Double>, onChange: @escaping () -> Void) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title).font(.subheadline.weight(.semibold))
            Slider(value: Binding(get: { value.wrappedValue }, set: { value.wrappedValue = $0; onChange() }), in: range)
        }
    }
}

private extension Double {
    func rounded(to step: Double) -> Double { (self / step).rounded() * step }
}

// MARK: - Contents

struct TOCSheet: View {
    var entries: [TOCEntry]
    var current: String
    var go: (TOCEntry) -> Void

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    Text("Contents").font(.system(.title2, design: .serif).bold()).padding(.horizontal, 22).padding(.vertical, 20)
                    ForEach(entries) { e in
                        let here = e.title == current
                        Button { go(e) } label: {
                            HStack {
                                Text(e.title)
                                    .font(e.level == 0 ? .body.weight(.medium) : .subheadline)
                                    .foregroundStyle(here ? Theme.accent : (e.level == 0 ? Color.primary : Color.secondary))
                                    .lineLimit(2)
                                Spacer()
                                if here { Image(systemName: "bookmark.fill").font(.caption).foregroundStyle(Theme.accent) }
                            }
                            .padding(.leading, 22 + CGFloat(e.level) * 16).padding(.trailing, 22)
                            .frame(minHeight: 48)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .id(e.id)
                    }
                }
                .padding(.bottom, 30)
            }
            .onAppear {
                if let hit = entries.first(where: { $0.title == current }) { proxy.scrollTo(hit.id, anchor: .center) }
            }
        }
    }
}
