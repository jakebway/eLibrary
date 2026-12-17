import SwiftUI

/// One of your Z-Library lists (what you've downloaded, or saved), fetched a page at a time.
@MainActor
final class ZList: ObservableObject {
    enum Kind { case downloaded, saved }
    let kind: Kind
    @Published var items: [ZBook] = []
    @Published var loading = false
    @Published var error: String?
    @Published var hasMore = true
    @Published var loaded = false
    private var page = 1

    init(_ kind: Kind) { self.kind = kind }

    func load(reset: Bool) async {
        guard !loading, reset || hasMore else { return }
        loading = true; error = nil; defer { loading = false }
        if reset { page = 1; hasMore = true }
        do {
            let p = kind == .downloaded ? try await ZAPI.shared.downloadedBooks(page: page) : try await ZAPI.shared.savedBooks(page: page)
            if reset { items = p.items } else {
                let known = Set(items.map(\.id))
                items += p.items.filter { !known.contains($0.id) }
            }
            hasMore = p.hasMore; page += 1; loaded = true
        } catch is CancellationError {
        } catch {
            self.error = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
        }
    }
}

/// The books on your own Z-Library account (the plugin's "Downloaded" and "Favorites"), to put on this shelf.
struct ZLibraryLibraryView: View {
    @EnvironmentObject var library: LibraryStore
    @EnvironmentObject var account: Account
    @Environment(\.dismiss) private var dismiss
    let openBook: (LocalBook) -> Void

    private enum Tab: String, CaseIterable { case downloaded = "Downloaded", saved = "Saved" }
    @State private var tab: Tab = .downloaded
    @StateObject private var downloaded = ZList(.downloaded)
    @StateObject private var saved = ZList(.saved)
    @State private var query = ""
    @State private var detail: ZBook?
    @State private var showSignIn = false

    private var list: ZList { tab == .downloaded ? downloaded : saved }
    private var shown: [ZBook] {
        let q = query.trimmingCharacters(in: .whitespaces)
        return q.isEmpty ? list.items : list.items.filter { $0.title.localizedCaseInsensitiveContains(q) || $0.author.localizedCaseInsensitiveContains(q) }
    }

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 16) {
                SheetHeader(title: "Z-Library", close: { dismiss() })
                if !account.signedIn {
                    EmptyState(icon: "person.crop.circle.badge.exclamationmark", title: "Not signed in",
                               message: "Sign in with your Z-Library account to see the books you've downloaded and saved.")
                    Button("Sign in") { showSignIn = true }.buttonStyle(PrimaryButtonStyle()).frame(maxWidth: 260).frame(maxWidth: .infinity)
                } else {
                    Picker("List", selection: $tab) {
                        ForEach(Tab.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                    }
                    .pickerStyle(.segmented)
                    SearchField(prompt: "Search this list", text: $query)

                    if let e = list.error { Text(e).font(.footnote).foregroundStyle(Theme.danger) }
                    if list.loading && list.items.isEmpty { ProgressView().tint(Theme.accent).frame(maxWidth: .infinity).padding(40) }
                    ForEach(shown) { b in
                        row(b)
                            .onAppear { if query.isEmpty, b.id == list.items.last?.id { Task { await list.load(reset: false) } } }
                        Divider().overlay(Theme.line)
                    }
                    if list.loading && !list.items.isEmpty { ProgressView().tint(Theme.accent).frame(maxWidth: .infinity).padding(.vertical, 16) }
                    if list.loaded && !list.loading && shown.isEmpty && list.error == nil {
                        Text(list.items.isEmpty ? (tab == .downloaded ? "You haven't downloaded any books on Z-Library yet." : "You haven't saved any books on Z-Library yet.") : "No matches.")
                            .font(.subheadline).foregroundStyle(Theme.text2).frame(maxWidth: .infinity).padding(30)
                    }
                }
            }
            .padding(.horizontal, 20).padding(.top, 22).padding(.bottom, 30)
        }
        .scrollIndicators(.hidden)
        .scrollDismissesKeyboard(.immediately)
        .refreshable { if account.signedIn { await list.load(reset: true) } }
        .background(Theme.bg)
        .task(id: tab) { if account.signedIn, !list.loaded { await list.load(reset: true) } }
        .onChange(of: account.signedIn) { _, on in if on { Task { await list.load(reset: true) } } }
        .sheet(isPresented: $showSignIn) { SignInView().presentationDetents([.medium, .large]).presentationBackground(Theme.bg) }
        .fullScreenCover(item: $detail) { b in
            BookDetailView(book: BookInfoCache.shared.best(b), openBook: { l in detail = nil; open(l) },
                           onNeedSignIn: { detail = nil; showSignIn = true }, onAuthor: { _ in })
                .background(Theme.bg.ignoresSafeArea())
        }
    }

    private func open(_ l: LocalBook) {
        dismiss()
        Task { try? await Task.sleep(nanoseconds: 450_000_000); openBook(l) }
    }

    private func row(_ b: ZBook) -> some View {
        HStack(spacing: 14) {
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
            GetButton(book: b, compact: true, onRead: open, onNeedSignIn: { showSignIn = true })
        }
    }
}
