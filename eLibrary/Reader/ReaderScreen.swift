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
    @Environment(\.scenePhase) private var scenePhase
    let close: () -> Void
    @State private var showTOC = false
    @State private var indexTab: ReaderIndexSheet.Tab = .contents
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
        .onDisappear { model.pause() }
        .onChange(of: scenePhase) { _, p in if p != .active { model.pause() } }
        .sheet(isPresented: $showTOC) {
            ReaderIndexSheet(model: model, tab: indexTab) { showTOC = false }
                .presentationDetents([.medium, .large]).presentationBackground(Theme.bg)
        }
        .sheet(item: $model.editingHighlight) { h in
            HighlightEditor(model: model, highlight: h)
                .presentationDetents([.medium, .large]).presentationBackground(Theme.bg)
        }
        .sheet(item: $model.lookup) { w in
            DictionaryView(term: w.text).ignoresSafeArea().presentationDetents([.medium, .large])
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
        ZStack(alignment: .topLeading) {
            VStack {
                Text(footerText)
                    .font(.caption2.weight(.medium)).lineLimit(1)
                    .foregroundStyle(Color(model.prefs.look.fg).opacity(0.45))
                    .padding(.horizontal, 60).padding(.top, 30)   // top centre: clear of the Duo's camera in the corner
                Spacer()
                if !model.pageDebug.isEmpty {
                    Text(model.pageDebug).font(.system(size: 4)).opacity(0.02).accessibilityIdentifier("pageDebug")
                }
            }
            .frame(maxWidth: .infinity)
            // A small ribbon on bookmarked pages, top left (the top right is the Duo's camera).
            if model.isBookmarked {
                Image(systemName: "bookmark.fill").font(.system(size: 18)).foregroundStyle(Theme.accent)
                    .padding(.leading, 22).padding(.top, 26)
            }
        }
        .ignoresSafeArea()
        .allowsHitTesting(false)
    }

    /// The quiet line at the top: page numbers, or time left, whichever you picked by tapping the readout in the menu.
    private var footerText: String {
        guard model.totalPages > 0 else { return "" }
        let chapter = model.chapter.isEmpty ? "" : model.chapter + "  ·  "
        switch model.progressMode {
        case 1: return chapter + model.timeLeftInChapter
        case 2: return model.timeLeftInBook
        default: return chapter + pageText
        }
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
                .padding(.leading, 26).padding(.trailing, 70)
                Spacer()
            }
            .padding(.top, 20)

            VStack(spacing: 10) {
                Spacer()
                if let r = model.returnPage, !model.scrubbing {
                    Button { model.goBack() } label: {
                        Label("Back to page \(r)", systemImage: "arrow.uturn.backward")
                            .font(.footnote.weight(.bold)).foregroundStyle(.white)
                            .padding(.horizontal, 16).frame(height: Theme.controlHeight).glass(Capsule(), tint: Theme.accent.opacity(0.35), interactive: true)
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
                barButton("list.bullet", "Contents and bookmarks") { indexTab = model.toc.isEmpty ? .bookmarks : .contents; showTOC = true }
                if model.canSearch { barButton("magnifyingglass", "Search in book") { indexTab = .search; showTOC = true } }
                barButton(model.isBookmarked ? "bookmark.fill" : "bookmark", model.isBookmarked ? "Remove bookmark" : "Bookmark this page",
                          tint: model.isBookmarked ? Theme.accent : .white) { model.toggleBookmark() }
                if model.isEPUB { barButton("textformat.size", "Appearance") { showFormat = true } }
                Spacer(minLength: 0)
                // Tap to switch between percent, time left in the chapter and time left in the book (Kindle-style).
                Button { model.cycleProgressMode() } label: {
                    Text(progressReadout).font(.footnote.monospacedDigit().weight(.semibold)).foregroundStyle(Theme.text2)
                        .lineLimit(1).minimumScaleFactor(0.8)
                        .frame(minHeight: 40).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Progress: \(progressReadout). Tap to change.")
            }
        }
        .padding(.horizontal, 18).padding(.vertical, 14)
        .frame(maxWidth: .infinity)
        .glass(RoundedRectangle(cornerRadius: Theme.panelRadius, style: .continuous))
    }

    private var progressReadout: String {
        if model.scrubbing || model.totalPages == 0 || model.progressMode == 0 {
            let p = (model.scrubbing && model.totalPages > 0) ? Double(model.scrubPage) / Double(model.totalPages) : model.progress
            return "\(Int(p * 100))%"
        }
        return model.progressMode == 1 ? model.timeLeftInChapter : model.timeLeftInBook
    }

    /// "Page N of M" once every chapter is measured; until then the page within the chapter, which is always exact.
    private var pageText: String {
        if !model.pagesExact, model.chapterPages > 0 { return "\(model.chapterPage) of \(model.chapterPages) in chapter" }
        return "Page \(max(model.currentPage, 1)) of \(model.totalPages)"
    }

    private var pageLabel: String {
        if model.totalPages > 0 {
            if model.scrubbing { return "Page \(model.scrubPage) of \(model.totalPages)" }
            return pageText
        }
        return "\(Int(model.progress * 100))%"
    }

    private func barButton(_ icon: String, _ label: String, tint: Color = .white, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon).font(.system(size: 17, weight: .semibold)).foregroundStyle(tint)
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

/// Contents, bookmarks and search in one sheet, like Kobo's and Kindle's notebook.
struct ReaderIndexSheet: View {
    enum Tab: String, CaseIterable { case contents = "Contents", bookmarks = "Bookmarks", notes = "Notes", search = "Search" }
    @ObservedObject var model: ReaderModel
    @State var tab: Tab
    let done: () -> Void
    @State private var query = ""
    @State private var hits: [SearchHit] = []
    @State private var searching = false
    @State private var searched = false
    @State private var job: Task<Void, Never>?
    @FocusState private var focused: Bool

    private var tabs: [Tab] { Tab.allCases.filter { ($0 != .search || model.canSearch) && ($0 != .notes || model.isEPUB) } }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Picker("Show", selection: $tab) { ForEach(tabs, id: \.self) { Text($0.rawValue).tag($0) } }
                .pickerStyle(.segmented)
                .padding(.horizontal, 20).padding(.top, 20)
            switch tab {
            case .contents: contents
            case .bookmarks: bookmarkList
            case .notes: notesList
            case .search: search
            }
        }
        .onAppear { if tab == .search { focused = true } }
        .onDisappear { job?.cancel() }
    }

    @ViewBuilder private var contents: some View {
        if model.toc.isEmpty {
            empty("list.bullet", "No contents", "This book doesn't list its chapters.")
        } else {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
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
                .padding(.horizontal, 20).padding(.bottom, 24)
            }
        }
    }

    @ViewBuilder private var bookmarkList: some View {
        if model.bookmarks.isEmpty {
            empty("bookmark", "No bookmarks yet", "Tap the bookmark button in the reading menu to mark the page you're on.")
        } else {
            List {
                ForEach(model.bookmarks) { b in
                    Button { done(); model.go(to: b) } label: {
                        HStack(spacing: 12) {
                            Image(systemName: "bookmark.fill").foregroundStyle(Theme.accent)
                            VStack(alignment: .leading, spacing: 2) {
                                Text("Page \(model.page(of: b))").font(.body.weight(.semibold)).foregroundStyle(.white)
                                if !b.chapter.isEmpty { Text(b.chapter).font(.footnote).foregroundStyle(Theme.text2).lineLimit(1) }
                            }
                            Spacer(minLength: 0)
                            Text(b.date, format: .dateTime.day().month()).font(.caption).foregroundStyle(Theme.text3)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .listRowBackground(Theme.bg)
                    .swipeActions { Button("Delete", role: .destructive) { model.removeBookmark(b) } }
                }
            }
            .listStyle(.plain)
            .scrollContentBackground(.hidden)
        }
    }

    /// Every highlight and note in the book, in reading order (Kindle's notebook, Apple Books' Highlights).
    @ViewBuilder private var notesList: some View {
        if model.highlights.isEmpty {
            empty("highlighter", "No highlights yet", "Press and hold a word on the page, drag to pick more, then choose Highlight or Note.")
        } else {
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text("\(model.highlights.count) highlight\(model.highlights.count == 1 ? "" : "s")")
                        .font(.footnote.weight(.semibold)).foregroundStyle(Theme.text3)
                    Spacer()
                    ShareLink(item: model.notesExport) {
                        Label("Share all", systemImage: "square.and.arrow.up").font(.footnote.weight(.semibold)).foregroundStyle(Theme.accent)
                    }
                }
                .padding(.horizontal, 20)
                List {
                    ForEach(model.highlights) { h in
                        let place = model.place(of: h)
                        Button { done(); model.go(to: h) } label: {
                            HStack(alignment: .top, spacing: 12) {
                                RoundedRectangle(cornerRadius: 2).fill(HighlightEditor.swatch(h.color)).frame(width: 4)
                                VStack(alignment: .leading, spacing: 5) {
                                    Text(h.text).font(.subheadline).foregroundStyle(Color(white: 0.9)).lineLimit(4)
                                    if let n = h.note, !n.isEmpty {
                                        Label(n, systemImage: "square.and.pencil").font(.footnote).foregroundStyle(Theme.accent).lineLimit(3)
                                    }
                                    Text([place.chapter, place.page > 0 ? "Page \(place.page)" : ""].filter { !$0.isEmpty }.joined(separator: " \u{00B7} "))
                                        .font(.caption).foregroundStyle(Theme.text3).lineLimit(1)
                                }
                                Spacer(minLength: 0)
                            }
                            .padding(.vertical, 4).contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .listRowBackground(Theme.bg)
                        .swipeActions {
                            Button("Delete", role: .destructive) { model.deleteHighlight(h.id) }
                        }
                    }
                }
                .listStyle(.plain)
                .scrollContentBackground(.hidden)
            }
        }
    }

    private var search: some View {
        VStack(alignment: .leading, spacing: 10) {
            SearchField(prompt: "Search this book", text: $query, focused: $focused) { run() }
                .padding(.horizontal, 20)
            if searching {
                ProgressView().tint(Theme.accent).frame(maxWidth: .infinity).padding(.top, 30)
            } else if searched && hits.isEmpty {
                empty("text.magnifyingglass", "No matches", "Check the spelling, or try a shorter word.")
            } else {
                if searched {
                    Text(hits.count >= 300 ? "First 300 matches" : "\(hits.count) match\(hits.count == 1 ? "" : "es")")
                        .font(.footnote.weight(.semibold)).foregroundStyle(Theme.text3).padding(.horizontal, 20)
                }
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(hits) { h in
                            Button { done(); model.jump(to: h) } label: {
                                VStack(alignment: .leading, spacing: 4) {
                                    HStack {
                                        Text(h.chapter.isEmpty ? "Page \(h.page)" : h.chapter).font(.caption.weight(.semibold)).foregroundStyle(Theme.text3).lineLimit(1)
                                        Spacer()
                                        if !h.chapter.isEmpty { Text("Page \(h.page)").font(.caption.monospacedDigit()).foregroundStyle(Theme.text3) }
                                    }
                                    Text(h.snippet).font(.subheadline).foregroundStyle(Color(white: 0.85)).lineLimit(3)
                                }
                                .padding(.vertical, 10).frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
                            }.buttonStyle(.plain)
                            Divider().overlay(Theme.line)
                        }
                    }
                    .padding(.horizontal, 20).padding(.bottom, 24)
                }
                .scrollDismissesKeyboard(.immediately)
            }
            Spacer(minLength: 0)
        }
    }

    private func run() {
        job?.cancel()
        let q = query
        searching = true
        job = Task {
            let found = await model.search(q)
            guard !Task.isCancelled else { return }
            hits = found; searching = false; searched = true
        }
    }

    private func empty(_ icon: String, _ title: String, _ message: String) -> some View {
        VStack { EmptyState(icon: icon, title: title, message: message).padding(.top, 30); Spacer() }.frame(maxWidth: .infinity)
    }
}

/// iOS's own dictionary (and any you've added in Settings), the same one Apple Books uses.
struct DictionaryView: UIViewControllerRepresentable {
    let term: String
    func makeUIViewController(context: Context) -> UIReferenceLibraryViewController { UIReferenceLibraryViewController(term: term) }
    func updateUIViewController(_ vc: UIReferenceLibraryViewController, context: Context) {}
}


/// Edit one highlight: its colour and note, or delete it.
struct HighlightEditor: View {
    @ObservedObject var model: ReaderModel
    @State var highlight: BookHighlight
    @State private var note = ""
    @FocusState private var noteFocused: Bool
    @Environment(\.dismiss) private var dismiss

    static func swatch(_ name: String) -> Color {
        switch name {
        case "green": return Color(red: 0.2, green: 0.78, blue: 0.35)
        case "blue": return Color(red: 0.04, green: 0.52, blue: 1)
        case "pink": return Color(red: 1, green: 0.22, blue: 0.37)
        default: return Color(red: 1, green: 0.8, blue: 0)
        }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                HStack {
                    Text("Highlight").font(.title3.weight(.bold)).foregroundStyle(.white)
                    Spacer()
                    Button("Done") { save(); dismiss() }.font(.headline).foregroundStyle(Theme.accent)
                }
                Text("\u{201C}\(highlight.text)\u{201D}")
                    .font(.system(.body, design: .serif)).foregroundStyle(Color(white: 0.88))
                    .padding(14).frame(maxWidth: .infinity, alignment: .leading)
                    .background(Self.swatch(highlight.color).opacity(0.18), in: RoundedRectangle(cornerRadius: Theme.tileRadius, style: .continuous))
                HStack(spacing: 14) {
                    ForEach(BookHighlight.colors, id: \.self) { c in
                        Button { withAnimation(.snappy) { highlight.color = c } } label: {
                            Circle().fill(Self.swatch(c)).frame(width: 34, height: 34)
                                .overlay(Circle().stroke(Color.white, lineWidth: highlight.color == c ? 3 : 0))
                                .frame(width: 44, height: 44).contentShape(Circle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(c.capitalized)
                        .accessibilityAddTraits(highlight.color == c ? .isSelected : [])
                    }
                    Spacer()
                    ShareLink(item: "\u{201C}\(highlight.text)\u{201D}\n\u{2014} \(model.book.title)") {
                        Image(systemName: "square.and.arrow.up").font(.system(size: 17, weight: .semibold)).foregroundStyle(.white)
                            .frame(width: 44, height: 44).background(Theme.cardHi, in: Circle())
                    }
                    .accessibilityLabel("Share")
                }
                VStack(alignment: .leading, spacing: 8) {
                    Text("Note").font(.footnote.weight(.semibold)).foregroundStyle(Theme.text3)
                    TextField("Add a note", text: $note, axis: .vertical)
                        .lineLimit(3...10).focused($noteFocused)
                        .fieldStyle()
                }
                Button(role: .destructive) { model.deleteHighlight(highlight.id); dismiss() } label: {
                    Label("Delete highlight", systemImage: "trash").font(.headline).foregroundStyle(Theme.danger)
                        .frame(maxWidth: .infinity, minHeight: Theme.controlHeight)
                }
                .buttonStyle(.plain)
            }
            .padding(20)
        }
        .onAppear {
            note = highlight.note ?? ""
            if highlight.note == nil, model.editingHighlightWantsNote { noteFocused = true }
        }
        .onDisappear { save() }
    }

    private func save() {
        var h = highlight
        let n = note.trimmingCharacters(in: .whitespacesAndNewlines)
        h.note = n.isEmpty ? nil : n
        guard model.highlights.contains(where: { $0.id == h.id }) else { return }     // deleted
        model.update(h)
    }
}
