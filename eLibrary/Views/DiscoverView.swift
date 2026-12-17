import SwiftUI

struct DiscoverView: View {
    @EnvironmentObject var account: Account
    @EnvironmentObject var readest: Readest
    @EnvironmentObject var library: LibraryStore
    let openBook: (LocalBook) -> Void

    @ObservedObject private var store = DiscoverStore.shared
    @State private var loading = false
    @State private var error: String?
    @State private var softNote: String?
    @State private var detail: ZBook?
    @State private var showFilters = false
    @State private var showSignIn = false
    @State private var showReadest = false
    @State private var showBrowser = false
    @FocusState private var focused: Bool
    @State private var refilter: Task<Void, Never>?
    @State private var suggestions: [ZBook] = []
    @State private var suggestTask: Task<Void, Never>?
    /// Your last few searches, newest first (Apple Books, Kindle and the App Store all keep these).
    @AppStorage("recentSearches") private var recentRaw = ""
    private var recents: [String] { recentRaw.split(separator: "\n").map(String.init) }
    private func remember(_ q: String) {
        let list = [q] + recents.filter { $0.caseInsensitiveCompare(q) != .orderedSame }
        recentRaw = list.prefix(8).joined(separator: "\n")
    }
    @Environment(\.stripInset) private var strip

    var body: some View {
        ScrollViewReader { proxy in
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 20) {
                PageHeader(title: "Discover") {
                    // Next to the title, never in the top-right corner (the Duo's camera).
                    GlassIconButton(icon: "safari") { showBrowser = true }
                        .accessibilityLabel("Browser")
                    if readest.signedIn { readestCard }
                }
                .id("top")
                // The top rows stay clear of the status widget; shelves and results below run the full width.
                Group {
                    searchBar
                    if !account.signedIn { signInCard }
                    if let error { errorBanner(error) }
                    if let softNote { Text(softNote).font(.footnote).foregroundStyle(Theme.text3) }
                }
                .padding(.trailing, strip)

                if showSuggestions {
                    suggestionList
                } else if showRecents {
                    recentList
                } else if store.searched {
                    resultsList
                } else {
                    shelves
                }
            }
            .padding(.horizontal, 20)
            .padding(.top, 8)
            .padding(.bottom, 30)
        }
        .scrollIndicators(.hidden)
        .hidesChromeOnScroll()
        .scrollDismissesKeyboard(.immediately)
        .onChange(of: store.query) { _, _ in updateSuggestions() }
        .onChange(of: focused) { _, on in if on { updateSuggestions() } }
        // Changing a filter while a search is showing runs it again, so the results reorder or narrow on the spot.
        .onChange(of: account.filters) { _, _ in
            guard store.searched, !store.query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
            refilter?.cancel()
            refilter = Task {
                try? await Task.sleep(nanoseconds: 450_000_000)       // let a few quick taps settle into one search
                while loading, !Task.isCancelled { try? await Task.sleep(nanoseconds: 200_000_000) }
                if !Task.isCancelled { await runSearch(reset: true) }
            }
        }
        .onChange(of: store.searched) { _, on in if on { withAnimation { proxy.scrollTo("top", anchor: .top) } } }
        .scrollsToTopOnReselect(proxy, id: "top")
        .task { await store.refresh(signedIn: account.signedIn, force: false) }
        .refreshable { await store.refresh(signedIn: account.signedIn, force: true) }
        .onChange(of: account.signedIn) { _, v in Task { await store.refresh(signedIn: v, force: true) } }
        .fullScreenCover(item: $detail) { b in
            BookDetailView(book: BookInfoCache.shared.best(b), openBook: openBook, onNeedSignIn: { detail = nil; showSignIn = true },
                           onAuthor: { name in
                               store.query = name
                               Task { try? await Task.sleep(nanoseconds: 350_000_000); await runSearch(reset: true) }
                           })
                .background(Theme.bg.ignoresSafeArea())
        }
        .fullScreenCover(isPresented: $showBrowser) {
            BrowserView { showBrowser = false }.environmentObject(library)
        }
        .fullScreenCover(isPresented: $showReadest) {
            ReadestView().background(Theme.bg.ignoresSafeArea())
        }
        .sheet(isPresented: $showFilters) {
            FiltersView().presentationDetents([.large]).presentationBackground(Theme.bg)
        }
        .sheet(isPresented: $showSignIn) {
            SignInView().presentationDetents([.medium, .large]).presentationBackground(Theme.bg)
        }
        }
    }

    // MARK: Suggestions

    private var trimmedQuery: String { store.query.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var showSuggestions: Bool { focused && trimmedQuery.count >= 2 && account.signedIn }
    private var showRecents: Bool { focused && trimmedQuery.isEmpty && !recents.isEmpty }

    private var recentList: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                SectionTitle(text: "Recent")
                Spacer()
                Button("Clear") { withAnimation(.snappy) { recentRaw = "" } }
                    .font(.subheadline.weight(.semibold)).foregroundStyle(Theme.accent)
            }
            ForEach(recents, id: \.self) { q in
                Button { store.query = q; Task { await runSearch(reset: true) } } label: {
                    HStack(spacing: 12) {
                        Image(systemName: "clock.arrow.circlepath").foregroundStyle(Theme.text3).frame(width: 40)
                        Text(q).font(.subheadline.weight(.semibold)).foregroundStyle(.white).lineLimit(1)
                        Spacer(minLength: 0)
                        Image(systemName: "arrow.up.left").font(.system(size: 12, weight: .bold)).foregroundStyle(Theme.text3)
                    }
                    .padding(.vertical, 8).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.trailing, strip)
    }

    /// While you type: look the text up (after a short pause) and keep the books whose title or author starts with it.
    private func updateSuggestions() {
        suggestTask?.cancel()
        let q = trimmedQuery
        guard focused, q.count >= 2, account.signedIn else { suggestions = []; return }
        suggestTask = Task {
            try? await Task.sleep(nanoseconds: 300_000_000)
            guard !Task.isCancelled else { return }
            guard let page = try? await ZAPI.shared.search(q, page: 1, filters: account.filters), !Task.isCancelled else { return }
            let low = q.lowercased()
            func starts(_ b: ZBook) -> Bool {
                b.title.lowercased().hasPrefix(low) || b.author.lowercased().hasPrefix(low)
                    || b.title.lowercased().split(separator: " ").contains { $0.hasPrefix(low) }
            }
            var seen = Set<String>()
            let unique = page.items.filter { seen.insert($0.title.lowercased() + $0.author.lowercased()).inserted }
            let best = unique.filter(starts) + unique.filter { !starts($0) }
            suggestions = Array(best.prefix(7))
        }
    }

    private var suggestionList: some View {
        VStack(alignment: .leading, spacing: 4) {
            Button { Task { await runSearch(reset: true) } } label: {
                HStack(spacing: 12) {
                    Image(systemName: "magnifyingglass").foregroundStyle(Theme.accent).frame(width: 40)
                    Text("Search for “\(trimmedQuery)”").font(.subheadline.weight(.semibold)).foregroundStyle(.white).lineLimit(1)
                    Spacer(minLength: 0)
                    Image(systemName: "arrow.up.left").font(.system(size: 12, weight: .bold)).foregroundStyle(Theme.text3)
                }
                .padding(.vertical, 8).contentShape(Rectangle())
            }.buttonStyle(.plain)
            ForEach(suggestions) { b in
                Button { focused = false; detail = b } label: {
                    HStack(spacing: 12) {
                        RemoteCover(book: b).frame(width: 40)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(b.title).font(.subheadline.weight(.semibold)).foregroundStyle(.white).lineLimit(2).multilineTextAlignment(.leading)
                            Text(b.author).font(.caption).foregroundStyle(Theme.text3).lineLimit(1)
                        }
                        Spacer(minLength: 0)
                    }
                    .padding(.vertical, 4).contentShape(Rectangle())
                }.buttonStyle(.plain)
            }
        }
        .padding(.trailing, strip)
    }

    // MARK: Search

    private var searchBar: some View {
        HStack(spacing: 10) {
            SearchField(prompt: "Title, author or ISBN", text: $store.query, focused: $focused,
                        onSubmit: { Task { await runSearch(reset: true) } },
                        onClear: { store.searched = false; store.results = []; error = nil; softNote = nil })
            Button { showFilters = true } label: {
                FieldIconButton(active: account.filters != SearchFilters()) { Image(systemName: "line.3.horizontal.decrease") }
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Search filters")
        }
    }

    /// An optional extra, so it is a small quiet row rather than a card.
    private var readestCard: some View {
        Button { showReadest = true } label: {
            HStack(spacing: 6) {
                Image(systemName: "arrow.down").font(.system(size: 12, weight: .bold)).foregroundStyle(Theme.accent)
                Text("Readest").font(.footnote.weight(.semibold)).foregroundStyle(.white)
            }
            .padding(.horizontal, 14).frame(height: Theme.controlHeight)
            .background(Theme.card, in: Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Download from Readest Library")
    }

    private var signInCard: some View {
        Button { showSignIn = true } label: {
            HStack(spacing: 14) {
                Image(systemName: "person.crop.circle.badge.checkmark").font(.system(size: 28)).foregroundStyle(Theme.accent)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Sign in to download").font(.headline).foregroundStyle(.white)
                    Text("Use your Z-Library account to search and get books.").font(.footnote).foregroundStyle(Theme.text2).multilineTextAlignment(.leading)
                }
                Spacer(minLength: 0)
                Image(systemName: "chevron.right").foregroundStyle(Theme.text3)
            }
            .padding(16)
            .background(Theme.card, in: RoundedRectangle(cornerRadius: Theme.cardRadius, style: .continuous))
        }.buttonStyle(.plain)
    }

    private func errorBanner(_ text: String) -> some View {
        Label(text, systemImage: "exclamationmark.triangle.fill")
            .font(.footnote).foregroundStyle(Theme.danger)
            .padding(14).frame(maxWidth: .infinity, alignment: .leading)
            .background(Theme.danger.opacity(0.12), in: RoundedRectangle(cornerRadius: Theme.tileRadius, style: .continuous))
    }

    // MARK: Shelves

    @ViewBuilder private var shelves: some View {
        if !store.forYou.isEmpty { shelf("For you", store.forYou) }
        if !store.popular.isEmpty { shelf("Popular right now", store.popular) }
        if store.popular.isEmpty && store.forYou.isEmpty && error == nil && store.refreshing {
            ProgressView().tint(Theme.accent).frame(maxWidth: .infinity).padding(.top, 60)
        }
        if !store.refreshing, let problem = store.problem {
            VStack(spacing: 10) {
                Text(store.popular.isEmpty && store.forYou.isEmpty ? problem : "Showing your saved shelves. " + problem)
                    .font(.footnote).foregroundStyle(Theme.text3).multilineTextAlignment(.center)
                Button("Try again") { Task { await store.refresh(signedIn: account.signedIn, force: true) } }
                    .font(.footnote.weight(.semibold)).foregroundStyle(Theme.accent)
            }
            .frame(maxWidth: .infinity).padding(.vertical, 24).padding(.horizontal, 20)
        }
    }

    private func shelf(_ title: String, _ books: [ZBook]) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            SectionTitle(text: title)
            ScrollView(.horizontal) {
                HStack(alignment: .top, spacing: 14) {
                    ForEach(books) { b in
                        Button { detail = b; Task { _ = await BookInfoCache.shared.details(for: b) } } label: {
                            VStack(alignment: .leading, spacing: 8) {
                                RemoteCover(book: b).frame(width: 118).onAppear { BookInfoCache.shared.prefetch([b]) }
                                Text(b.title).font(.footnote.weight(.semibold)).foregroundStyle(.white).lineLimit(2).multilineTextAlignment(.leading)
                                Text(b.author).font(.caption).foregroundStyle(Theme.text3).lineLimit(1)
                            }
                            .frame(width: 118, alignment: .leading)
                        }.buttonStyle(.plain)
                    }
                }
                .padding(.vertical, 6)
            }
            .scrollIndicators(.hidden)
            .scrollClipDisabled()
        }
        .task(id: books.map(\.id)) { await CoverCache.shared.preload(books.compactMap(\.cover)) }
    }

    // MARK: Results

    @ViewBuilder private var resultsList: some View {
        if store.results.isEmpty && !loading && error == nil {
            EmptyState(icon: "text.magnifyingglass", title: "No results", message: "Try fewer words, or loosen the format and language filters.")
                .frame(maxWidth: .infinity).padding(.top, 40)
        }
        ForEach(store.results) { b in
            HStack(alignment: .center, spacing: 14) {
                Button { detail = b } label: {
                    HStack(spacing: 14) {
                        RemoteCover(book: b).frame(width: 58).onAppear { BookInfoCache.shared.prefetch([b]) }
                        VStack(alignment: .leading, spacing: 3) {
                            Text(b.title).font(.subheadline.weight(.semibold)).foregroundStyle(.white).lineLimit(2).multilineTextAlignment(.leading)
                            Text(b.author).font(.footnote).foregroundStyle(Theme.text2).lineLimit(1)
                            Text(b.subtitleLine).font(.caption).foregroundStyle(Theme.text3).lineLimit(1)
                        }
                        Spacer(minLength: 0)
                    }
                    .contentShape(Rectangle())
                }.buttonStyle(.plain)
                GetButton(book: b, compact: true, onRead: openBook, onNeedSignIn: { showSignIn = true })
            }
            .onAppear { if b.id == store.results.last?.id { Task { await runSearch(reset: false) } } }
            Divider().overlay(Theme.line)
        }
        if loading { ProgressView().tint(Theme.accent).frame(maxWidth: .infinity).padding(.vertical, 20) }
    }

    // MARK: Loading

    private func handle(_ error: Error) {
        if let e = error as? APIError, case .auth = e, account.signedIn { account.sessionExpired(); showSignIn = true }
        if error is CancellationError { return }
        self.error = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
    }

    private func runSearch(reset: Bool) async {
        let q = store.query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty, !loading, reset || store.hasMore else { return }
        guard account.signedIn else { showSignIn = true; return }
        focused = false
        if reset { remember(q) }
        loading = true; error = nil; softNote = nil; defer { loading = false }
        if reset { store.page = 1; store.results = []; store.hasMore = false }
        store.searched = true
        do {
            let p = try await ZAPI.shared.search(q, page: store.page, filters: account.filters)
            let known = Set(store.results.map(\.id))
            store.results += p.items.filter { !known.contains($0.id) }
            store.hasMore = p.hasMore
            if store.page == 1 { store.cacheSearch(q, account.filters, p.items) }
            store.page += 1
        } catch {
            // Z-Library is limiting searches: not an error in the app. Show what was found last time for this search, if anything.
            if let e = error as? APIError, case .busy = e {
                if reset, let saved = store.cachedSearch(q, account.filters) {
                    store.results = saved; store.hasMore = false
                    softNote = "Z-Library is limiting searches right now, so this is what it found last time."
                } else {
                    softNote = "Z-Library is limiting searches right now. That's on their side. Try again in a few minutes."
                }
            } else { handle(error) }
        }
    }
}
