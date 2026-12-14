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
    let close: () -> Void
    @State private var showTOC = false
    @State private var showStyle = false

    init(book: LocalBook, library: LibraryStore, close: @escaping () -> Void) {
        self.close = close
        _model = StateObject(wrappedValue: ReaderModel(book: book, library: library))
    }

    var body: some View {
        ZStack {
            Color(model.prefs.look.bg).ignoresSafeArea()
            if let vc = model.navigatorVC {
                NavigatorHost(vc: vc).ignoresSafeArea()
            } else if let err = model.error {
                VStack(spacing: 14) {
                    EmptyState(icon: "exclamationmark.triangle", title: "Can't open book", message: err)
                    Button("Close", action: close).buttonStyle(SecondaryButtonStyle()).frame(maxWidth: 220)
                }
            } else {
                ProgressView().tint(Theme.accent).scaleEffect(1.3)
            }

            if model.chrome, model.navigatorVC != nil { chrome.transition(.opacity) }
        }
        .statusBarHidden(!model.chrome)
        .persistentSystemOverlays(model.chrome ? .automatic : .hidden)
        .preferredColorScheme(model.prefs.look.isDark ? .dark : .light)
        .task { await model.load() }
        .sheet(isPresented: $showTOC) {
            TOCSheet(model: model) { showTOC = false }
                .presentationDetents([.medium, .large]).presentationBackground(Theme.bg)
        }
        .sheet(isPresented: $showStyle) {
            StyleSheet(model: model)
                .presentationDetents([.height(470), .large]).presentationBackground(Theme.bg)
        }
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

            // bottom: contents, style, progress
            VStack {
                Spacer()
                HStack(spacing: 6) {
                    if !model.toc.isEmpty { barButton("list.bullet") { showTOC = true } }
                    if model.isEPUB { barButton("textformat.size") { showStyle = true } }
                    HStack(spacing: 8) {
                        ProgressView(value: min(1, max(0, model.progress))).tint(Theme.accent).frame(width: 90)
                        Text("\(Int(model.progress * 100))%").font(.footnote.monospacedDigit().weight(.semibold)).foregroundStyle(.white)
                    }
                    .padding(.horizontal, 14).frame(height: 44)
                }
                .padding(5)
                .glass(Capsule(), interactive: true)
                .padding(.bottom, 10)
            }
        }
    }

    private func barButton(_ icon: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon).font(.system(size: 17, weight: .semibold)).foregroundStyle(.white)
                .frame(width: 46, height: 44).contentShape(Rectangle())
        }.buttonStyle(.plain)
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

struct StyleSheet: View {
    @ObservedObject var model: ReaderModel

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                Text("Appearance").font(.title2.weight(.bold)).foregroundStyle(.white)

                HStack(spacing: 12) {
                    ForEach(ReaderPrefs.Look.allCases) { l in
                        Button { model.prefs.look = l; model.applyPrefs() } label: {
                            VStack(spacing: 6) {
                                Text("Aa").font(.system(size: 20, weight: .semibold, design: .serif)).foregroundStyle(Color(l.fg))
                                    .frame(maxWidth: .infinity, minHeight: 58)
                                    .background(Color(l.bg), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                                    .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).stroke(model.prefs.look == l ? Theme.accent : Theme.line, lineWidth: model.prefs.look == l ? 2.5 : 1))
                                Text(l.name).font(.caption).foregroundStyle(Theme.text2)
                            }
                        }.buttonStyle(.plain)
                    }
                }

                HStack(spacing: 12) {
                    Image(systemName: "textformat.size.smaller").foregroundStyle(Theme.text2)
                    Slider(value: Binding(get: { model.prefs.fontSize }, set: { model.prefs.fontSize = $0; model.applyPrefs() }), in: 0.7...2.2, step: 0.05)
                    Image(systemName: "textformat.size.larger").foregroundStyle(.white)
                }

                ScrollView(.horizontal) {
                    HStack(spacing: 8) {
                        ForEach(ReaderPrefs.fonts, id: \.self) { f in
                            Button { model.prefs.font = f; model.applyPrefs() } label: { Chip(text: f, selected: model.prefs.font == f) }.buttonStyle(.plain)
                        }
                    }
                }
                .scrollIndicators(.hidden)

                Picker("Layout", selection: Binding(get: { model.prefs.scroll }, set: { model.prefs.scroll = $0; model.applyPrefs() })) {
                    Text("Pages").tag(false)
                    Text("Scroll").tag(true)
                }
                .pickerStyle(.segmented)

                if model.prefs.font != "Original" {
                    labeled("Line spacing") { Slider(value: Binding(get: { model.prefs.lineHeight }, set: { model.prefs.lineHeight = $0; model.applyPrefs() }), in: 1.1...2.2, step: 0.05) }
                }
                labeled("Margins") { Slider(value: Binding(get: { model.prefs.margins }, set: { model.prefs.margins = $0; model.applyPrefs() }), in: 0.5...2.5, step: 0.1) }
            }
            .padding(24)
        }
        .tint(Theme.accent)
    }

    private func labeled<C: View>(_ title: String, @ViewBuilder _ c: () -> C) -> some View {
        VStack(alignment: .leading, spacing: 6) { Text(title).font(.footnote.weight(.semibold)).foregroundStyle(Theme.text2); c() }
    }
}
