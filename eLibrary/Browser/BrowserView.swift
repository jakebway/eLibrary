import SwiftUI
import WebKit

struct WebHost: UIViewRepresentable {
    let webView: WKWebView
    func makeUIView(context: Context) -> WKWebView { webView }
    func updateUIView(_ uiView: WKWebView, context: Context) {}
}

/// The ad-free browser, opened from the compass on Discover. Home is GetComics; any comic you download is shrunk by
/// Space Saver and lands on your shelf. Laid out like Safari's compact bar: address at the top left (clear of the Duo's
/// camera), a glass toolbar at the bottom.
struct BrowserView: View {
    @ObservedObject private var model = BrowserModel.shared
    @ObservedObject private var shield = BrowserShield.shared
    @EnvironmentObject var library: LibraryStore
    @EnvironmentObject var downloads: Downloads
    @EnvironmentObject var account: Account
    let close: () -> Void
    /// Hands a Z-Library book from the website to Discover's book page (Get, formats, read).
    var onBook: ((ZBook) -> Void)? = nil
    @State private var fetchingBook = false
    @State private var text = ""
    @FocusState private var focused: Bool
    @State private var askingHome = false
    @State private var showBookmarks = false
    @State private var homeText = ""

    var body: some View {
        VStack(spacing: 0) {
            topBar
            content
            downloadsList
            toolbar
        }
        .background(Theme.bg.ignoresSafeArea())
        .preferredColorScheme(.dark)
        .task {
            model.attach(library)
            model.onZLibraryDownload = { id, hash in sendToLibrary(id: id, hash: hash) }
            await model.prepare()
        }
        .sheet(isPresented: $showBookmarks) {
            BookmarksSheet { url in showBookmarks = false; model.go(url) }
                .presentationDetents([.medium, .large]).presentationBackground(Theme.bg)
        }
        .alert("Home Page", isPresented: $askingHome) {
            TextField("website.com", text: $homeText)
                .textInputAutocapitalization(.never).autocorrectionDisabled().keyboardType(.URL)
            Button("Save") { model.setHome(homeText) }
            Button("Cancel", role: .cancel) {}
        } message: { Text("The browser opens here, and the Home button brings you back.") }
        .onChange(of: model.addressText) { _, new in if !focused { text = new } }
        .onChange(of: focused) { _, now in
            if now { model.beginEditing() } else { model.endEditing() }
            text = model.addressText
        }
    }

    // MARK: Top: close + address

    private var topBar: some View {
        HStack(spacing: 10) {
            GlassIconButton(icon: "xmark") { close() }.accessibilityLabel("Close browser")
            HStack(spacing: 8) {
                Image(systemName: "shield.lefthalf.filled")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(shield.isReady ? Theme.accent : Theme.text3)
                TextField("Search or enter address", text: $text)
                    .focused($focused)
                    .font(.subheadline)
                    .textInputAutocapitalization(.never).autocorrectionDisabled()
                    .keyboardType(.webSearch).submitLabel(.go)
                    .foregroundStyle(.white)
                    .onSubmit { model.go(text); focused = false }
                if focused && !text.isEmpty {
                    Button { text = "" } label: { Image(systemName: "xmark.circle.fill").foregroundStyle(Theme.text3) }
                        .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 14).frame(height: Theme.controlHeight)
            .background(Theme.card, in: Capsule())
        }
        .padding(.leading, 16).padding(.trailing, 70)        // the Duo's camera sits in the top-right corner
        .padding(.top, 6).padding(.bottom, 8)
        .overlay(alignment: .bottom) {
            if model.isLoading && model.hasPage {
                ProgressView(value: model.progress).tint(Theme.accent).scaleEffect(x: 1, y: 0.6)
            }
        }
    }

    // MARK: The page

    /// On a Z-Library book page: the book's id and hash, so it can be opened in eLibrary.
    private var bookOnPage: (id: String, hash: String)? {
        guard onBook != nil, let u = model.currentURL, ZAPI.shared.isZLibraryHost(u.host) else { return nil }
        return ZAPI.bookRef(from: u)
    }

    /// The site's own Download button: the app fetches the book with your account and puts it on the shelf.
    private func sendToLibrary(id: String, hash: String) {
        Task {
            func say(_ text: String, clearAfter: Double? = nil) {
                let n = BrowserNotice(text: text)
                model.notice = n
                if let t = clearAfter { Task { try? await Task.sleep(nanoseconds: UInt64(t * 1e9)); if model.notice?.id == n.id { model.notice = nil } } }
            }
            guard account.signedIn else { say("Sign in to Z-Library in Settings to download books.", clearAfter: 5); return }
            say("Getting this book…")
            guard let b = try? await ZAPI.shared.book(id: id, hash: hash) else {
                say("Couldn't get this book. Try the Get in eLibrary button.", clearAfter: 6); return
            }
            downloads.start(b, library: library, account: account, onDone: { _ in say("Added “\(b.title)” to your library.", clearAfter: 5) })
            while let st = downloads.states[b.id] {
                switch st {
                case .failed(let m): say(m, clearAfter: 6); downloads.dismissError(b); return
                case .downloading(let p): say("Downloading “\(b.title)” \(Int(p * 100))%")
                case .converting: say("Converting “\(b.title)”…")
                case .preparing: say("Getting “\(b.title)”…")
                }
                try? await Task.sleep(nanoseconds: 400_000_000)
            }
        }
    }

    private func getBook(_ ref: (id: String, hash: String)) {
        guard !fetchingBook else { return }
        fetchingBook = true
        Task {
            defer { fetchingBook = false }
            if let b = try? await ZAPI.shared.book(id: ref.id, hash: ref.hash) { onBook?(b) }
            else { model.notice = BrowserNotice(text: "Couldn't open this book in eLibrary. You can still download it from this page.") }
        }
    }

    private var content: some View {
        ZStack {
            if let wv = model.webView { WebHost(webView: wv).opacity(model.hasPage ? 1 : 0) }
            if !model.hasPage { startPage }
            if let ref = bookOnPage {
                VStack {
                    Spacer()
                    Button { getBook(ref) } label: {
                        HStack(spacing: 8) {
                            if fetchingBook { ProgressView().tint(.black) } else { Image(systemName: "books.vertical.fill") }
                            Text("Get in eLibrary").font(.subheadline.weight(.bold))
                        }
                        .foregroundStyle(.black).padding(.horizontal, 20).frame(height: Theme.controlHeight)
                        .background(Theme.accent, in: Capsule())
                    }
                    .buttonStyle(.plain).padding(.bottom, 16)
                }
            }
            if let n = model.notice {
                VStack {
                    Spacer()
                    HStack(spacing: 12) {
                        Text(n.text).font(.footnote.weight(.medium)).foregroundStyle(.white)
                        if let url = n.openURL {
                            Button("Open") { model.webView?.load(URLRequest(url: url)); model.notice = nil }
                                .font(.footnote.weight(.bold)).foregroundStyle(Theme.accent)
                        }
                    }
                    .padding(.horizontal, 16).frame(minHeight: 40)
                    .glass(Capsule())
                    .padding(.bottom, 12)
                }
                .transition(.opacity)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .animation(.easeInOut(duration: 0.2), value: model.notice?.id)
    }

    private var startPage: some View {
        VStack(spacing: 12) {
            Spacer()
            Image(systemName: "safari").font(.system(size: 44, weight: .light)).foregroundStyle(Theme.accent)
            Text(shield.isReady ? "Ad-free browsing" : "Getting the ad blocker ready…")
                .font(.title3.weight(.bold)).foregroundStyle(.white)
            if shield.isReady {
                Text("Download a comic anywhere and it's shrunk and added to your library.")
                    .font(.subheadline).foregroundStyle(Theme.text2).multilineTextAlignment(.center)
                    .frame(maxWidth: 340)
            } else {
                ProgressView().tint(Theme.accent)
                Text("Only the first time.").font(.footnote).foregroundStyle(Theme.text3)
            }
            Spacer(); Spacer()
        }
        .padding(.horizontal, 28)
    }

    // MARK: Downloads

    private var downloadsList: some View {
        VStack(spacing: 6) {
            ForEach(shownDownloads) { downloadRow($0) }
        }
        .padding(.horizontal, 14)
        .padding(.top, model.downloads.isEmpty ? 0 : 8)
        .animation(.snappy, value: model.downloads.count)
    }

    private func downloadRow(_ item: BrowserDownload) -> some View {
        HStack(spacing: 12) {
            stateIcon(item.state).frame(width: 22)
            VStack(alignment: .leading, spacing: 3) {
                Text(item.name).font(.footnote.weight(.semibold)).foregroundStyle(.white).lineLimit(1).truncationMode(.middle)
                switch item.state {
                case .queued: Text("Waiting…").font(.caption).foregroundStyle(Theme.text3)
                case .downloading:
                    ProgressView(value: item.progress).tint(Theme.accent)
                    Text(detail(item)).font(.caption2.monospacedDigit()).foregroundStyle(Theme.text3)
                case .adding: Text("Shrinking and adding to your library…").font(.caption).foregroundStyle(Theme.text2)
                case .done(let s): Text(s).font(.caption).foregroundStyle(Theme.text2)
                case .failed(let s): Text(s).font(.caption).foregroundStyle(Theme.danger)
                }
            }
            Spacer(minLength: 0)
            if case .failed = item.state, item.retryURL != nil {
                Button("Retry") { model.retryDownload(item.id) }.font(.footnote.weight(.bold)).foregroundStyle(Theme.accent).buttonStyle(.plain)
            }
            if !isBusy(item.state) {
                Button { model.dismissDownload(item.id) } label: {
                    Image(systemName: "xmark").font(.caption.weight(.bold)).foregroundStyle(Theme.text3).frame(width: 28, height: 28)
                }.buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 14).padding(.vertical, 10)
        .background(Theme.card, in: RoundedRectangle(cornerRadius: Theme.cardRadius, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: Theme.cardRadius, style: .continuous).stroke(Theme.line, lineWidth: 0.5))
        .contextMenu {
            Button(role: .destructive) { model.dismissDownload(item.id) } label: { Label(isBusy(item.state) ? "Stop" : "Remove", systemImage: "xmark") }
        }
    }

    private func isBusy(_ s: BrowserDownload.State) -> Bool {
        switch s { case .downloading, .adding: return true; default: return false }
    }

    @ViewBuilder private func stateIcon(_ s: BrowserDownload.State) -> some View {
        switch s {
        case .downloading, .queued: Image(systemName: "arrow.down.circle.fill").foregroundStyle(Theme.accent)
        case .adding: ProgressView().controlSize(.small).tint(Theme.accent)
        case .done: Image(systemName: "checkmark.circle.fill").foregroundStyle(Theme.accent)
        case .failed: Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(Theme.danger)
        }
    }

    private func detail(_ d: BrowserDownload) -> String {
        var parts: [String] = []
        if d.total > 0 { parts.append("\(ByteCountFormatter.string(fromByteCount: d.bytes, countStyle: .file)) of \(ByteCountFormatter.string(fromByteCount: d.total, countStyle: .file))") }
        if d.speed > 1000 { parts.append("\(ByteCountFormatter.string(fromByteCount: Int64(d.speed), countStyle: .file))/s") }
        return parts.joined(separator: " · ")
    }

    /// Running downloads first, then waiting ones; at most three rows so the page keeps its room.
    private var shownDownloads: [BrowserDownload] {
        func waiting(_ d: BrowserDownload) -> Bool { if case .queued = d.state { return true } else { return false } }
        return Array((model.downloads.filter { !waiting($0) } + model.downloads.filter { waiting($0) }).prefix(3))
    }

    // MARK: Bottom toolbar

    private var toolbar: some View {
        HStack(spacing: 0) {
            tool("chevron.left", enabled: model.canGoBack) { model.webView?.goBack() }
            tool("chevron.right", enabled: model.canGoForward) { model.webView?.goForward() }
            tool(model.isLoading ? "xmark" : "arrow.clockwise", enabled: model.hasPage) { model.reloadOrStop() }
            tool("house", enabled: true) {
                if model.homeURL.isEmpty { homeText = ""; askingHome = true } else { model.goHome() }
            }
            Menu {
                if model.hasPage {
                    Button { model.toggleBookmark() } label: {
                        Label(model.currentIsBookmarked ? "Remove Bookmark" : "Add Bookmark",
                              systemImage: model.currentIsBookmarked ? "bookmark.slash" : "bookmark")
                    }
                }
                Button { showBookmarks = true } label: { Label("Bookmarks", systemImage: "book") }
                Divider()
                if model.hasPage {
                    Button { model.setHomeToCurrentPage() } label: { Label("Use This Page as Home", systemImage: "house.fill") }
                }
                Button { homeText = model.homeURL; askingHome = true } label: { Label("Set Home Address…", systemImage: "pencil") }
            } label: {
                Image(systemName: "ellipsis").font(.system(size: 17, weight: .semibold)).foregroundStyle(.white)
                    .frame(maxWidth: .infinity, minHeight: Theme.controlHeight).contentShape(Rectangle())
            }
        }
        .padding(.horizontal, 8)
        .glass(Capsule())
        .padding(.horizontal, 14).padding(.top, 8).padding(.bottom, 4)
    }

    private func tool(_ icon: String, enabled: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon).font(.system(size: 17, weight: .semibold))
                .foregroundStyle(enabled ? Color.white : Theme.text3.opacity(0.6))
                .frame(maxWidth: .infinity, minHeight: Theme.controlHeight).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
    }
}

/// Saved pages.
struct BookmarksSheet: View {
    @ObservedObject private var model = BrowserModel.shared
    let open: (String) -> Void

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                Text("Bookmarks").font(.title2.weight(.bold)).foregroundStyle(.white).padding(.bottom, 12)
                if model.bookmarks.isEmpty {
                    Text("Open a page, then choose Add Bookmark from the ••• menu.")
                        .font(.subheadline).foregroundStyle(Theme.text2)
                }
                ForEach(model.bookmarks) { b in
                    Button { open(b.url) } label: {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(b.title).font(.body.weight(.semibold)).foregroundStyle(.white).lineLimit(1)
                            Text(b.url).font(.caption).foregroundStyle(Theme.text3).lineLimit(1)
                        }
                        .padding(.vertical, 10).frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .contextMenu {
                        Button(role: .destructive) { model.bookmarks.removeAll { $0.id == b.id } } label: { Label("Delete", systemImage: "trash") }
                    }
                    Divider().overlay(Theme.line)
                }
            }
            .padding(24)
        }
    }
}
