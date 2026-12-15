import SwiftUI

struct NavigatorHost: UIViewControllerRepresentable {
    let vc: UIViewController
    func makeUIViewController(context: Context) -> UIViewController { vc }
    func updateUIViewController(_ vc: UIViewController, context: Context) {}
}

/// Full-screen reading with auto-hiding Liquid Glass controls. The page fills the whole screen; controls sit on the
/// leading side and bottom so nothing tappable lands under the iPhone Duo's top-right camera.
struct ReaderScreen: View {
    @StateObject private var model: ReaderModel
    @EnvironmentObject var fonts: FontStore
    let close: () -> Void
    @State private var showTOC = false
    @State private var showFormat = false

    init(book: LocalBook, library: LibraryStore, fonts: FontStore, close: @escaping () -> Void) {
        self.close = close
        _model = StateObject(wrappedValue: ReaderModel(book: book, library: library, fonts: fonts))
    }

    var body: some View {
        ZStack {
            Color(model.prefs.look.bg).ignoresSafeArea()
            if let vc = model.navigatorVC {
                NavigatorHost(vc: vc).id(ObjectIdentifier(vc)).ignoresSafeArea()
            } else if let err = model.error {
                VStack(spacing: 14) {
                    EmptyState(icon: "exclamationmark.triangle", title: "Can't open book", message: err)
                    Button("Close", action: close).buttonStyle(SecondaryButtonStyle()).frame(maxWidth: 220)
                }
            } else {
                ProgressView().tint(Theme.accent).scaleEffect(1.3)
            }

            if !model.chrome, !model.scrubbing, model.navigatorVC != nil { footer }
            if let level = model.brightnessHUD { brightnessBar(level) }
            if let size = model.sizeHUD { sizePill(size) }

            if (model.chrome || model.scrubbing), model.navigatorVC != nil {
                // The Duo's side bar shrinks the safe area, but the page already runs edge to edge, so the controls do too.
                chrome.ignoresSafeArea(.container, edges: .horizontal).transition(.opacity)
            }
        }
        .statusBarHidden(!model.chrome)
        .persistentSystemOverlays(model.chrome ? .automatic : .hidden)
        .preferredColorScheme(model.prefs.look.isDark ? .dark : .light)
        .task { await model.load() }
        .sheet(isPresented: $showTOC) {
            TOCSheet(model: model) { showTOC = false }
                .presentationDetents([.medium, .large]).presentationBackground(Theme.bg)
        }
        .sheet(isPresented: $showFormat, onDismiss: { Task { await model.reloadIfFontsChanged() } }) {
            FormatSheet(model: model)
                .environmentObject(fonts)
                .presentationDetents([.fraction(0.6), .large])
                .presentationBackgroundInteraction(.enabled(upThrough: .fraction(0.6)))
                .presentationBackground(Theme.bg)
        }
    }

    /// Quiet page indicator while the menus are hidden, like Kindle and Kobo.
    private var footer: some View {
        VStack {
            Text(model.totalPages > 0 ? "\(model.chapter.isEmpty ? "" : model.chapter + "  ·  ")Page \(max(model.currentPage, 1)) of \(model.totalPages)" : "")
                .font(.caption2.weight(.medium)).lineLimit(1)
                .foregroundStyle(Color(model.prefs.look.fg).opacity(0.45))
                .padding(.horizontal, 60).padding(.top, 30)   // top centre: clear of the Duo's camera in the corner
            Spacer()
        }
        .ignoresSafeArea()
        .allowsHitTesting(false)
    }

    /// Shown while pinching, so you can see the size you'd land on before letting go.
    private func sizePill(_ size: Double) -> some View {
        VStack {
            Label("Text size \(Int((size * 100).rounded()))%", systemImage: "textformat.size")
                .font(.system(size: 17, weight: .bold, design: .rounded)).foregroundStyle(.white)
                .padding(.horizontal, 18).frame(height: 44)
                .glass(Capsule())
                .padding(.top, 70)
            Spacer()
        }
        .allowsHitTesting(false)
        .transition(.opacity)
    }

    /// Shown while swiping along the left edge.
    private func brightnessBar(_ level: CGFloat) -> some View {
        HStack {
            VStack(spacing: 8) {
                Image(systemName: "sun.max.fill").font(.caption).foregroundStyle(.white)
                ZStack(alignment: .bottom) {
                    Capsule().fill(Color.white.opacity(0.2))
                    Capsule().fill(Theme.accent).frame(height: 140 * level)
                }
                .frame(width: 6, height: 140)
            }
            .padding(.vertical, 14).padding(.horizontal, 12)
            .glass(Capsule())
            .padding(.leading, 14)
            Spacer()
        }
        .allowsHitTesting(false)
        .transition(.opacity)
    }

    private var chrome: some View {
        ZStack {
            // top-left: close + chapter
            VStack {
                HStack(spacing: 10) {
                    GlassIconButton(icon: "xmark") { close() }
                    Text(model.chapter.isEmpty ? model.book.title : model.chapter)
                        .font(.footnote.weight(.semibold)).foregroundStyle(.white).lineLimit(1)
                        .padding(.horizontal, 14).frame(height: 36).glass(Capsule())
                        .frame(maxWidth: 260, alignment: .leading)
                    Spacer(minLength: 0)
                }
                .padding(.leading, 16).padding(.trailing, 70)
                Spacer()
            }
            .padding(.top, 8)

            VStack(spacing: 10) {
                Spacer()
                if let r = model.returnPage, !model.scrubbing {
                    Button { model.goBack() } label: {
                        Label("Back to page \(r)", systemImage: "arrow.uturn.backward")
                            .font(.footnote.weight(.bold)).foregroundStyle(.white)
                            .padding(.horizontal, 16).frame(height: 38).glass(Capsule(), tint: Theme.accent.opacity(0.35), interactive: true)
                    }.buttonStyle(.plain).transition(.scale.combined(with: .opacity))
                }
                bottomPanel
            }
            .padding(.horizontal, 14).padding(.bottom, 10)
            .frame(maxWidth: .infinity)
            .animation(.snappy, value: model.returnPage)
        }
    }

    /// Chapter and page on top, a scrubber you can drag anywhere in the book, and the Contents / Aa buttons.
    private var bottomPanel: some View {
        VStack(spacing: 8) {
            HStack(alignment: .firstTextBaseline) {
                Text(model.scrubbing ? model.previewTitle : (model.chapter.isEmpty ? model.book.title : model.chapter))
                    .font(.footnote.weight(.semibold)).foregroundStyle(.white).lineLimit(1)
                Spacer(minLength: 12)
                Text(pageLabel).font(.footnote.monospacedDigit().weight(.semibold)).foregroundStyle(Theme.accent)
            }
            if model.totalPages > 1 { PageScrubber(model: model) }
            else { ProgressView(value: min(1, max(0, model.progress))).tint(Theme.accent) }
            HStack(spacing: 8) {
                if !model.toc.isEmpty { barButton("list.bullet", "Contents") { showTOC = true } }
                if model.isEPUB { barButton("textformat.size", "Appearance") { showFormat = true } }
                Spacer(minLength: 0)
                Text("\(Int(((model.scrubbing && model.totalPages > 0) ? Double(model.scrubPage) / Double(model.totalPages) : model.progress) * 100))%")
                    .font(.footnote.monospacedDigit().weight(.semibold)).foregroundStyle(Theme.text2)
            }
        }
        .padding(.horizontal, 18).padding(.vertical, 14)
        .frame(maxWidth: .infinity)
        .glass(RoundedRectangle(cornerRadius: 28, style: .continuous))
    }

    private var pageLabel: String {
        if model.totalPages > 0 {
            let p = model.scrubbing ? model.scrubPage : max(model.currentPage, 1)
            return "Page \(p) of \(model.totalPages)"
        }
        return "\(Int(model.progress * 100))%"
    }

    private func barButton(_ icon: String, _ label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon).font(.system(size: 17, weight: .semibold)).foregroundStyle(.white)
                .frame(width: 44, height: 40).background(Color.white.opacity(0.10), in: Capsule()).contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
    }
}

/// Drag to any page. A small card above your finger shows the page number and chapter (and the page itself for PDFs);
/// the book only jumps when you let go, and "Back to page N" appears so a long jump is never a one-way trip.
struct PageScrubber: View {
    @ObservedObject var model: ReaderModel
    @State private var value: Double = 1

    var body: some View {
        GeometryReader { g in
            ZStack(alignment: .topLeading) {
                Slider(value: $value, in: 1...Double(max(model.totalPages, 2)), step: 1) { editing in
                    if editing { model.beginScrub() } else { model.endScrub() }
                }
                .tint(Theme.accent)
                .onChange(of: value) { _, v in if model.scrubbing { model.scrub(to: Int(v)) } }
                .onChange(of: model.currentPage) { _, p in if !model.scrubbing, p > 0 { value = Double(p) } }
                .onAppear { value = Double(max(model.currentPage, 1)) }

                if model.scrubbing { preview(width: g.size.width) }
            }
        }
        .frame(height: 30)
    }

    private func preview(width: CGFloat) -> some View {
        let cardW: CGFloat = model.previewImage == nil ? 170 : 128
        let frac = model.totalPages > 1 ? (Double(model.scrubPage) - 1) / Double(model.totalPages - 1) : 0
        let x = min(max(14 + CGFloat(frac) * (width - 28) - cardW / 2, 0), max(0, width - cardW))
        return VStack(spacing: 6) {
            if let img = model.previewImage {
                Image(uiImage: img).resizable().scaledToFit().frame(maxHeight: 150)
                    .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
            }
            Text("Page \(model.scrubPage)").font(.subheadline.weight(.bold)).foregroundStyle(.white)
            if !model.previewTitle.isEmpty {
                Text(model.previewTitle).font(.caption).foregroundStyle(Theme.text2).lineLimit(2).multilineTextAlignment(.center)
            }
        }
        .padding(10)
        .frame(width: cardW)
        .glass(RoundedRectangle(cornerRadius: 18, style: .continuous))
        .offset(x: x, y: model.previewImage == nil ? -112 : -250)
        .allowsHitTesting(false)
    }
}

struct TOCSheet: View {
    @ObservedObject var model: ReaderModel
    let done: () -> Void
    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                Text("Contents").font(.title2.weight(.bold)).foregroundStyle(.white).padding(.bottom, 12)
                ForEach(model.toc) { e in
                    Button { done(); model.go(to: e) } label: {
                        Text(e.title).font(e.depth == 0 ? .body.weight(.semibold) : .subheadline)
                            .foregroundStyle(e.depth == 0 ? Color.white : Theme.text2)
                            .padding(.leading, CGFloat(e.depth) * 18)
                            .padding(.vertical, 11).frame(maxWidth: .infinity, alignment: .leading)
                            .contentShape(Rectangle())
                    }.buttonStyle(.plain)
                    Divider().overlay(Theme.line)
                }
            }
            .padding(24)
        }
    }
}
