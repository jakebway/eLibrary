import SwiftUI

struct DiscoverView: View {
    var open: (LocalBook) -> Void
    @EnvironmentObject var app: AppState
    @State private var query = ""
    @State private var results: [ZBook] = []
    @State private var page = 1
    @State private var hasMore = false
    @State private var searching = false
    @State private var searchedFor: String?
    @State private var error: String?
    @State private var popular: [ZBook] = []
    @State private var recommended: [ZBook] = []
    @State private var loadingShelves = false
    @State private var showFilters = false
    @State private var selected: ZBook?
    @FocusState private var focused: Bool

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 20) {
                ScreenHeader(title: "Discover", subtitle: app.signedIn ? "Z-Library · \(app.serverHost)" : nil) {
                    GlassIconButton(filtersActive ? "line.3.horizontal.decrease.circle.fill" : "line.3.horizontal.decrease") { showFilters = true }
                }
                searchBar
                if !app.signedIn {
                    signInCard
                } else if let searchedFor {
                    resultsSection(searchedFor)
                } else {
                    home
                }
            }
            .padding(.bottom, 40)
        }
        .scrollIndicators(.hidden)
        .scrollDismissesKeyboard(.immediately)
        .background(Theme.bg)
        .sheet(isPresented: $showFilters) {
            FiltersSheet().presentationDetents([.medium, .large]).presentationDragIndicator(.visible)
        }
        .sheet(item: $selected) { b in
            BookDetailView(book: b, open: open).presentationDragIndicator(.visible)
        }
        .task(id: app.signedIn) { await loadShelves() }
        .onChange(of: app.filters) { _, _ in
            if let q = searchedFor { run(q) }
            Task { await loadShelves(force: true) }
        }
    }

    private var filtersActive: Bool { app.filters != SearchFilters() }

    // MARK: Search

    private var searchBar: some View {
        HStack(spacing: 10) {
            Image(systemName: "magnifyingglass").foregroundStyle(Theme.text2)
            TextField("Title, author, ISBN…", text: $query)
                .focused($focused)
                .submitLabel(.search)
                .autocorrectionDisabled()
                .onSubmit { run(query) }
            if !query.isEmpty || searchedFor != nil {
                Button {
                    query = ""; searchedFor = nil; results = []; error = nil
                } label: { Image(systemName: "xmark.circle.fill").foregroundStyle(Theme.text3) }
            }
        }
        .padding(.horizontal, 18)
        .frame(height: 52)
        .modifier(GlassCapsule())
        .padding(.horizontal, 20)
    }

    private func run(_ q: String) {
        let t = q.trimmingCharacters(in: .whitespaces)
        guard !t.isEmpty, app.signedIn else { return }
        focused = false
        query = t
        app.remember(search: t)
        searchedFor = t
        results = []; page = 1; hasMore = false; error = nil
        Task { await loadPage() }
    }

    private func loadPage() async {
        guard let q = searchedFor, !searching else { return }
        searching = true
        defer { searching = false }
        do {
            let p = try await ZLibClient.shared.search(q, filters: app.filters, page: page)
            guard q == searchedFor else { return }
            let known = Set(results.map(\.id))
            results += p.items.filter { !known.contains($0.id) }
            hasMore = p.hasMore && !p.items.isEmpty
            page += 1
        } catch {
            self.error = error.localizedDescription
        }
        app.refreshServer()
    }

    @ViewBuilder
    private func resultsSection(_ q: String) -> some View {
        if results.isEmpty && searching {
            ForEach(0..<6, id: \.self) { _ in SkeletonRow() }
        } else if results.isEmpty, let error {
            ErrorCard(text: error) { run(q) }
        } else if results.isEmpty {
            VStack(spacing: 8) {
                Image(systemName: "text.magnifyingglass").font(.largeTitle).foregroundStyle(Theme.text3)
                Text("No books found for \u{201C}\(q)\u{201D}").font(.headline)
                if filtersActive {
                    Button("Clear filters") { app.filters = SearchFilters(languages: [], formats: [], order: "bestmatch") }
                        .foregroundStyle(Theme.accent)
                }
            }
            .frame(maxWidth: .infinity).padding(.top, 50)
        } else {
            ForEach(results) { b in
                Button { selected = b } label: { ResultRow(book: b, open: open) }
                    .buttonStyle(.plain)
                    .onAppear { if b.id == results.last?.id, hasMore { Task { await loadPage() } } }
            }
            if searching { ProgressView().frame(maxWidth: .infinity).padding() }
        }
    }

    // MARK: Home

    private var home: some View {
        VStack(alignment: .leading, spacing: 26) {
            if !app.recentSearches.isEmpty {
                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        SectionTitle("Recent")
                        Spacer()
                        Button("Clear") { withAnimation { app.recentSearches = [] } }
                            .font(.subheadline).foregroundStyle(Theme.text2).padding(.trailing, 20)
                    }
                    ScrollView(.horizontal) {
                        HStack(spacing: 8) {
                            ForEach(app.recentSearches, id: \.self) { s in
                                Button { run(s) } label: { Chip(text: s, on: false) }.buttonStyle(.plain)
                            }
                        }.padding(.horizontal, 20)
                    }.scrollIndicators(.hidden)
                }
            }
            if !recommended.isEmpty { ShelfRow(title: "Picked for you", books: recommended) { selected = $0 } }
            if !popular.isEmpty { ShelfRow(title: "Popular right now", books: popular) { selected = $0 } }
            if loadingShelves && popular.isEmpty {
                ProgressView().frame(maxWidth: .infinity).padding(.top, 40)
            } else if popular.isEmpty, let error {
                ErrorCard(text: error) { Task { await loadShelves(force: true) } }
            }
        }
    }

    private func loadShelves(force: Bool = false) async {
        guard app.signedIn, force || popular.isEmpty, !loadingShelves else { return }
        loadingShelves = true
        defer { loadingShelves = false }
        async let pop = ZLibClient.shared.popular(filters: app.filters)
        async let rec = ZLibClient.shared.recommended()
        do { popular = try await pop; error = nil } catch { self.error = error.localizedDescription }
        recommended = (try? await rec) ?? []
        app.refreshServer()
    }

    private var signInCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            Image(systemName: "person.badge.key.fill").font(.title).foregroundStyle(Theme.accent)
            Text("Connect your Z-Library account").font(.title3.weight(.semibold))
            Text("Sign in once to search millions of books, see what's popular and download straight into your library.")
                .font(.subheadline).foregroundStyle(Theme.text2)
            Button { app.tab = .account } label: { Text("Sign in") }
                .buttonStyle(PrimaryButtonStyle()).padding(.top, 6)
        }
        .padding(22)
        .background(Theme.card, in: RoundedRectangle(cornerRadius: 26, style: .continuous))
        .padding(.horizontal, 20)
    }
}

struct SectionTitle: View {
    var text: String
    init(_ t: String) { text = t }
    var body: some View {
        Text(text).font(.system(.title3, design: .serif).weight(.semibold)).foregroundStyle(.white).padding(.horizontal, 20)
    }
}

/// A horizontal row of covers.
struct ShelfRow: View {
    var title: String
    var books: [ZBook]
    var onTap: (ZBook) -> Void
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            SectionTitle(title)
            ScrollView(.horizontal) {
                LazyHStack(alignment: .top, spacing: 14) {
                    ForEach(books) { b in
                        Button { onTap(b) } label: {
                            VStack(alignment: .leading, spacing: 6) {
                                CoverView(title: b.title, author: b.author, remote: b.cover).frame(width: 112)
                                Text(b.title).font(.caption.weight(.semibold)).foregroundStyle(.white).lineLimit(2)
                                Text(b.author).font(.caption2).foregroundStyle(Theme.text2).lineLimit(1)
                            }
                            .frame(width: 112, alignment: .leading)
                        }
                        .buttonStyle(PressScale())
                    }
                }
                .padding(.horizontal, 20)
                .padding(.vertical, 4)
            }
            .scrollIndicators(.hidden)
        }
    }
}

struct ResultRow: View {
    var book: ZBook
    var open: (LocalBook) -> Void
    var body: some View {
        HStack(alignment: .top, spacing: 14) {
            CoverView(title: book.title, author: book.author, remote: book.cover, radius: 7).frame(width: 64)
            VStack(alignment: .leading, spacing: 4) {
                Text(book.title).font(.system(.subheadline, design: .serif).weight(.semibold)).foregroundStyle(.white).lineLimit(2)
                Text(book.author).font(.caption).foregroundStyle(Theme.text2).lineLimit(1)
                Text(book.subtitleLine).font(.caption2).foregroundStyle(Theme.text3).lineLimit(1).padding(.top, 2)
            }
            Spacer(minLength: 4)
            DownloadButton(book: book, compact: true, open: open)
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 4)
        .contentShape(Rectangle())
    }
}

/// Download / progress / read, depending on where the book is.
struct DownloadButton: View {
    var book: ZBook
    var compact: Bool
    var open: (LocalBook) -> Void
    @EnvironmentObject var library: Library
    @EnvironmentObject var downloads: DownloadCenter

    var body: some View {
        if let local = library.book(zlibId: book.id) {
            Button { open(local) } label: {
                if compact {
                    Text(local.isReadable ? "Read" : "Open").font(.subheadline.weight(.bold)).foregroundStyle(.black)
                        .padding(.horizontal, 16).frame(height: 34).background(Theme.accent, in: Capsule())
                } else {
                    Label(local.isReadable ? "Read now" : "Open in…", systemImage: local.isReadable ? "book.fill" : "square.and.arrow.up")
                }
            }
            .buttonStyle(compactStyle(primary: true))
        } else if let p = downloads.progress[book.id] {
            if compact {
                ZStack {
                    Circle().stroke(Color.white.opacity(0.15), lineWidth: 3)
                    Circle().trim(from: 0, to: max(0.03, p)).stroke(Theme.accent, style: StrokeStyle(lineWidth: 3, lineCap: .round))
                        .rotationEffect(.degrees(-90)).animation(.linear, value: p)
                }
                .frame(width: 30, height: 30).padding(.horizontal, 6).padding(.top, 2)
            } else {
                HStack(spacing: 10) {
                    ProgressView(value: p).tint(.black)
                    Text("\(Int(p * 100))%").font(.subheadline.monospacedDigit().weight(.bold))
                }
                .foregroundStyle(.black).padding(.horizontal, 20)
                .frame(maxWidth: .infinity, minHeight: 52)
                .background(Theme.accent.opacity(0.85), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
            }
        } else {
            Button { downloads.download(book) } label: {
                if compact {
                    Image(systemName: "arrow.down").font(.system(size: 15, weight: .bold)).foregroundStyle(Theme.accent)
                        .frame(width: 38, height: 38).background(Theme.cardHi, in: Circle())
                } else {
                    Label("Download \(book.formatLabel)\(book.sizeText.map { " · \($0)" } ?? "")", systemImage: "arrow.down.circle.fill")
                }
            }
            .buttonStyle(compactStyle(primary: true))
        }
    }

    private func compactStyle(primary: Bool) -> AnyButtonStyleBox { AnyButtonStyleBox(compact: compact) }
}

/// Plain for the small row buttons, the big yellow style on the detail page.
struct AnyButtonStyleBox: ButtonStyle {
    var compact: Bool
    func makeBody(configuration: Configuration) -> some View {
        if compact {
            configuration.label.opacity(configuration.isPressed ? 0.6 : 1)
        } else {
            PrimaryButtonStyle().makeBody(configuration: configuration)
        }
    }
}

struct SkeletonRow: View {
    @State private var on = false
    var body: some View {
        HStack(spacing: 14) {
            RoundedRectangle(cornerRadius: 7).fill(Theme.card).frame(width: 64, height: 96)
            VStack(alignment: .leading, spacing: 8) {
                Capsule().fill(Theme.card).frame(height: 12)
                Capsule().fill(Theme.card).frame(width: 140, height: 10)
                Capsule().fill(Theme.card).frame(width: 90, height: 8)
            }
        }
        .padding(.horizontal, 20)
        .opacity(on ? 0.5 : 1)
        .onAppear { withAnimation(.easeInOut(duration: 0.9).repeatForever()) { on = true } }
    }
}

struct ErrorCard: View {
    var text: String
    var retry: () -> Void
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label("Something went wrong", systemImage: "exclamationmark.triangle.fill").font(.headline).foregroundStyle(Theme.danger)
            Text(text).font(.subheadline).foregroundStyle(Theme.text2)
            Button("Try again", action: retry).buttonStyle(SecondaryButtonStyle())
        }
        .padding(20)
        .background(Theme.card, in: RoundedRectangle(cornerRadius: 22, style: .continuous))
        .padding(.horizontal, 20)
    }
}

struct FiltersSheet: View {
    @EnvironmentObject var app: AppState
    @State private var draft = SearchFilters()

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                HStack {
                    Text("Filters").font(.title2.bold())
                    Spacer()
                    Button("Reset") { draft = SearchFilters() }.foregroundStyle(Theme.text2)
                }
                group("Format", note: "EPUB reads best. PDF and TXT also open in the reader.") {
                    FlowChips(items: SearchFilters.allFormats.map { ($0, $0) }, selected: Set(draft.formats)) { v in
                        if draft.formats.contains(v) { draft.formats.removeAll { $0 == v } } else { draft.formats.append(v) }
                    }
                }
                group("Sort by", note: nil) {
                    FlowChips(items: SearchFilters.orders, selected: [draft.order]) { draft.order = $0 }
                }
                group("Language", note: "None selected means any language.") {
                    FlowChips(items: SearchFilters.languages, selected: Set(draft.languages)) { v in
                        if draft.languages.contains(v) { draft.languages.removeAll { $0 == v } } else { draft.languages.append(v) }
                    }
                }
                Button("Apply") { app.filters = draft; dismiss() }.buttonStyle(PrimaryButtonStyle())
            }
            .padding(24)
        }
        .background(Theme.bg)
        .onAppear { draft = app.filters }
    }

    @Environment(\.dismiss) private var dismiss

    private func group<C: View>(_ title: String, note: String?, @ViewBuilder _ c: () -> C) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(title).font(.headline)
            c()
            if let note { Text(note).font(.caption).foregroundStyle(Theme.text3) }
        }
    }
}

/// Wrapping row of selectable chips.
struct FlowChips: View {
    var items: [(String, String)]
    var selected: Set<String>
    var toggle: (String) -> Void
    var body: some View {
        WrapLayout(spacing: 8) {
            ForEach(items, id: \.0) { item in
                Button { withAnimation(.snappy(duration: 0.2)) { toggle(item.0) } } label: { Chip(text: item.1, on: selected.contains(item.0)) }
                    .buttonStyle(.plain)
            }
        }
    }
}

struct WrapLayout: Layout {
    var spacing: CGFloat = 8
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let w = proposal.width ?? 360
        var x: CGFloat = 0, y: CGFloat = 0, row: CGFloat = 0
        for s in subviews {
            let sz = s.sizeThatFits(.unspecified)
            if x + sz.width > w, x > 0 { x = 0; y += row + spacing; row = 0 }
            x += sz.width + spacing; row = max(row, sz.height)
        }
        return CGSize(width: w, height: y + row)
    }
    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var x = bounds.minX, y = bounds.minY, row: CGFloat = 0
        for s in subviews {
            let sz = s.sizeThatFits(.unspecified)
            if x + sz.width > bounds.maxX, x > bounds.minX { x = bounds.minX; y += row + spacing; row = 0 }
            s.place(at: CGPoint(x: x, y: y), proposal: ProposedViewSize(sz))
            x += sz.width + spacing; row = max(row, sz.height)
        }
    }
}
