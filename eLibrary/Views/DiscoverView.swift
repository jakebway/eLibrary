import SwiftUI

struct DiscoverView: View {
    @EnvironmentObject var account: Account
    @EnvironmentObject var readest: Readest
    @EnvironmentObject var library: LibraryStore
    let openBook: (LocalBook) -> Void

    @ObservedObject private var store = DiscoverStore.shared
    @State private var loading = false
    @State private var error: String?
    @State private var detail: ZBook?
    @State private var showFilters = false
    @State private var showSignIn = false
    @State private var showReadest = false
    @State private var showBrowser = false
    @FocusState private var focused: Bool

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 20) {
                PageHeader(title: "Discover") {
                    // Next to the title, never in the top-right corner (the Duo's camera).
                    Button { showBrowser = true } label: {
                        Image(systemName: "safari").font(.system(size: 18, weight: .semibold)).foregroundStyle(.white)
                            .frame(width: 38, height: 38).glass(Circle(), interactive: true)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Browser")
                }
                if readest.signedIn { readestCard }
                searchBar
                if !account.signedIn { signInCard }
                if let error { errorBanner(error) }

                if store.searched {
                    resultsList
                } else {
                    shelves
                }
            }
            .padding(.horizontal, 20)
            .padding(.top, 8)
            .padding(.bottom, 90)
        }
        .scrollIndicators(.hidden)
        .scrollDismissesKeyboard(.immediately)
        .task { await store.refresh(signedIn: account.signedIn, force: false) }
        .refreshable { await store.refresh(signedIn: account.signedIn, force: true) }
        .onChange(of: account.signedIn) { _, v in Task { await store.refresh(signedIn: v, force: true) } }
        .sheet(item: $detail) { b in
            BookDetailView(book: BookInfoCache.shared.best(b), openBook: openBook, onNeedSignIn: { detail = nil; showSignIn = true })
                .presentationDetents([.large])
                .presentationDragIndicator(.visible)
                .presentationBackground(Theme.bg)
        }
        .fullScreenCover(isPresented: $showBrowser) {
            BrowserView { showBrowser = false }.environmentObject(library)
        }
        .sheet(isPresented: $showReadest) {
            ReadestView().presentationDetents([.large]).presentationBackground(Theme.bg)
        }
        .sheet(isPresented: $showFilters) {
            FiltersView().presentationDetents([.large]).presentationBackground(Theme.bg)
        }
        .sheet(isPresented: $showSignIn) {
            SignInView().presentationDetents([.medium, .large]).presentationBackground(Theme.bg)
        }
    }

    // MARK: Search

    private var searchBar: some View {
        HStack(spacing: 10) {
            HStack(spacing: 10) {
                Image(systemName: "magnifyingglass").foregroundStyle(Theme.text2)
                TextField("Title, author or ISBN", text: $store.query)
                    .focused($focused)
                    .submitLabel(.search)
                    .autocorrectionDisabled()
                    .textInputAutocapitalization(.never)
                    .onSubmit { Task { await runSearch(reset: true) } }
                if !store.query.isEmpty {
                    Button { store.query = ""; store.searched = false; store.results = []; error = nil } label: {
                        Image(systemName: "xmark.circle.fill").foregroundStyle(Theme.text3)
                    }.buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 16).frame(height: 48)
            .background(Theme.card, in: Capsule())

            Button { showFilters = true } label: {
                Image(systemName: "line.3.horizontal.decrease")
                    .font(.system(size: 17, weight: .semibold)).foregroundStyle(.white)
                    .frame(width: 48, height: 48)
                    .overlay(alignment: .topTrailing) {
                        if account.filters != SearchFilters() { Circle().fill(Theme.accent).frame(width: 9, height: 9).offset(x: -8, y: 8) }
                    }
            }
            .buttonStyle(.plain)
            .background(Theme.card, in: Circle())
        }
    }

    /// An optional extra, so it is a small quiet row rather than a card.
    private var readestCard: some View {
        Button { showReadest = true } label: {
            HStack(spacing: 8) {
                Image(systemName: "arrow.down").font(.system(size: 12, weight: .bold)).foregroundStyle(Theme.accent)
                Text("Download from Readest Library").font(.footnote.weight(.semibold)).foregroundStyle(.white)
                Spacer(minLength: 0)
                Image(systemName: "chevron.right").font(.system(size: 11, weight: .bold)).foregroundStyle(Theme.text3)
            }
            .padding(.horizontal, 14).frame(height: 36)
            .background(Theme.card, in: Capsule())
        }.buttonStyle(.plain)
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
            .background(Theme.card, in: RoundedRectangle(cornerRadius: 22, style: .continuous))
        }.buttonStyle(.plain)
    }

    private func errorBanner(_ text: String) -> some View {
        Label(text, systemImage: "exclamationmark.triangle.fill")
            .font(.footnote).foregroundStyle(Theme.danger)
            .padding(14).frame(maxWidth: .infinity, alignment: .leading)
            .background(Theme.danger.opacity(0.12), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
    }

    // MARK: Shelves

    @ViewBuilder private var shelves: some View {
        if !store.forYou.isEmpty { shelf("For you", store.forYou) }
        if !store.popular.isEmpty { shelf("Popular right now", store.popular) }
        if store.popular.isEmpty && store.forYou.isEmpty && error == nil && store.refreshing {
            ProgressView().tint(Theme.accent).frame(maxWidth: .infinity).padding(.top, 60)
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
        loading = true; error = nil; defer { loading = false }
        if reset { store.page = 1; store.results = []; store.hasMore = false }
        store.searched = true
        do {
            let p = try await ZAPI.shared.search(q, page: store.page, filters: account.filters)
            let known = Set(store.results.map(\.id))
            store.results += p.items.filter { !known.contains($0.id) }
            store.hasMore = p.hasMore
            store.page += 1
        } catch { handle(error) }
    }
}
