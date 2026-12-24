import SwiftUI
import WebKit

struct BrowserDownload: Identifiable {
    enum State { case queued, downloading, adding, done(String), failed(String) }
    var id = UUID()
    var name: String
    var progress: Double = 0
    var bytes: Int64 = 0
    var total: Int64 = 0
    var speed: Double = 0              // bytes per second
    var fast = false                   // using several connections at once
    var state: State = .downloading
    var retryURL: URL? = nil
}

struct Bookmark: Identifiable, Codable, Hashable {
    var id = UUID()
    var title: String
    var url: String
}

struct BrowserNotice: Identifiable {
    let id = UUID()
    var text: String
    var openURL: URL? = nil
}

/// The in-app browser (from PanelSnap). Ads are blocked by `BrowserShield`, pop-ups never open on their own, and any
/// comic (or e-book) that gets downloaded goes through Space Saver and straight onto the shelf.
@MainActor
final class BrowserModel: NSObject, ObservableObject, WKNavigationDelegate, WKUIDelegate, WKDownloadDelegate {
    static let shared = BrowserModel()

    @Published var webView: WKWebView?
    @Published var hasPage = false
    /// The page's own background colour, so the space around the page matches it (the full-screen look).
    @Published var pageColor: UIColor = .black
    /// Scrolling down tucks the address bar and buttons away; scrolling up (or the very top) brings them back.
    @Published var chromeHidden = false
    private var lastY: CGFloat = 0, travel: CGFloat = 0
    @Published var addressText = ""
    /// The page showing now, so the browser can offer to open a Z-Library book in eLibrary.
    @Published var currentURL: URL?
    @Published var canGoBack = false
    @Published var canGoForward = false
    @Published var isLoading = false
    @Published var progress: Double = 0
    @Published var downloads: [BrowserDownload] = []
    @Published var notice: BrowserNotice?
    @Published var blockedCount = 0
    @Published var bookmarks: [Bookmark] = {
        guard let d = UserDefaults.standard.data(forKey: "browserBookmarks"),
              let list = try? JSONDecoder().decode([Bookmark].self, from: d) else { return [] }
        return list
    }() {
        didSet { UserDefaults.standard.set(try? JSONEncoder().encode(bookmarks), forKey: "browserBookmarks") }
    }
    /// The page the browser opens on and the house button returns to. Empty means none is set.
    @Published var homeURL: String = UserDefaults.standard.string(forKey: "browserHome") ?? "https://getcomics.org" {
        didSet { UserDefaults.standard.set(homeURL, forKey: "browserHome") }
    }

    private weak var library: LibraryStore?
    private var observers: [NSKeyValueObservation] = []
    private var downloadIDs: [ObjectIdentifier: UUID] = [:]
    private var wkDownloads: [UUID: WKDownload] = [:]
    private var destinations: [UUID: URL] = [:]
    private var progressObservers: [UUID: NSKeyValueObservation] = [:]
    private var samples: [UUID: (time: Date, bytes: Int64)] = [:]
    private var fastDownloads: [UUID: SegmentedDownloader] = [:]
    private var noFast = Set<String>()                  // URLs that must use a single connection
    private(set) var isEditing = false

    private static let comicMIME: Set<String> = [
        "application/x-cbz", "application/x-cbr", "application/x-cb7", "application/vnd.comicbook+zip",
        "application/vnd.comicbook-rar", "application/epub+zip", "application/x-7z-compressed",
        "application/x-rar-compressed", "application/vnd.rar", "application/zip", "application/x-zip-compressed",
    ]
    private static let sniffExtensions: Set<String> = ["", "php", "aspx", "html", "htm", "bin", "download", "tmp", "file"]

    func attach(_ library: LibraryStore) { self.library = library }

    /// Files the browser keeps: comics and e-books (archives are sniffed and renamed to what they really are).
    nonisolated static let keptExtensions: Set<String> = ["cbz", "cbr", "cb7", "zip", "rar", "7z", "pdf", "epub"]

    /// Set by Discover: a title to search for on the Home website, or a page to open, once the browser is showing.
    private var pendingSearch: String?
    private var pendingOpen: URL?

    func prepare() async {
        // Signed in to Z-Library's website on the current server with the app's account, so downloads there just work.
        if let host = ZAPI.shared.base?.host {
            let store = WKWebsiteDataStore.default().httpCookieStore
            for c in ZAPI.shared.websiteCookies(for: host) { await store.setCookie(c) }
        }
        await BrowserShield.shared.prepare()
        Task { await BrowserShield.shared.refreshIfDue(); useNewLists() }
        if webView == nil {
            build()
            if let u = pendingOpen { pendingOpen = nil; webView?.load(URLRequest(url: u)) }
            else if !homeURL.isEmpty { go(homeURL) }
        }
    }

    private var shieldRevision = 0

    /// Newer ad-block lists arrived: the open browser uses them from its next page.
    private func useNewLists() {
        guard let c = webView?.configuration.userContentController, shieldRevision != BrowserShield.shared.revision else { return }
        shieldRevision = BrowserShield.shared.revision
        c.removeAllContentRuleLists()
        for list in BrowserShield.shared.lists { c.add(list) }
    }

    /// Opens a Z-Library website page signed in to your account (the app's sign-in cookies go to the site first).
    func openZLibrary(_ url: URL) async {
        if let host = url.host {
            let store = WKWebsiteDataStore.default().httpCookieStore
            for c in ZAPI.shared.websiteCookies(for: host) { await store.setCookie(c) }
        }
        open(url)
    }

    /// Opens a page (the browser may not exist yet).
    func open(_ url: URL) {
        pendingSearch = nil
        if let wv = webView { wv.load(URLRequest(url: url)) } else { pendingOpen = url }
    }

    /// Goes to the Home website and types the title into its search box.
    func searchHome(_ query: String) {
        pendingOpen = nil
        guard !homeURL.isEmpty else {
            pendingSearch = nil
            show("Set a Home website first: ••• › Set Home Address…")
            return
        }
        pendingSearch = query
        if webView != nil { go(homeURL) }       // otherwise prepare() goes there when the browser appears
    }

    /// iOS closed the page to free memory (it would come back blank): load it again.
    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) { webView.reload() }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        chromeHidden = false
        samplePageColor(webView)
        guard let query = pendingSearch else { return }
        let home = URL(string: homeURL)?.host?.replacingOccurrences(of: "www.", with: "")
        guard let host = webView.url?.host?.replacingOccurrences(of: "www.", with: ""), host == home else { return }
        pendingSearch = nil
        guard let data = try? JSONSerialization.data(withJSONObject: [query]),
              let arg = String(data: data, encoding: .utf8) else { return }
        // Finds the site's search box, types the title in and submits it, the way a person would.
        let script = """
        (function(q){
          var sel='input[type=search],input[name=s],input[name=q],input[name=search],input[name=query],input[name=keyword],input[name=keywords],input[placeholder*="earch" i],input[id*="earch" i],input[class*="earch" i]';
          var els=[].slice.call(document.querySelectorAll(sel)).filter(function(e){return ['hidden','submit','checkbox','radio','button'].indexOf(e.type)<0;});
          var shown=els.filter(function(e){var r=e.getBoundingClientRect();return r.width>0&&r.height>0;});
          var el=shown[0]||els[0]; if(!el) return 'none';
          var set=Object.getOwnPropertyDescriptor(HTMLInputElement.prototype,'value').set; set.call(el,q);
          el.dispatchEvent(new Event('input',{bubbles:true})); el.dispatchEvent(new Event('change',{bubbles:true}));
          var f=el.form; if(f){ if(f.requestSubmit){f.requestSubmit();}else{f.submit();} return 'form'; }
          ['keydown','keypress','keyup'].forEach(function(t){el.dispatchEvent(new KeyboardEvent(t,{key:'Enter',code:'Enter',keyCode:13,which:13,bubbles:true}));});
          return 'enter';
        })(\(arg)[0]);
        """
        webView.evaluateJavaScript(script) { [weak self] result, _ in
            if (result as? String) == "none" || result == nil {
                UIPasteboard.general.string = query
                self?.show("Couldn't find this site's search box. \"\(query)\" is copied, so you can paste it in.")
            }
        }
    }

    var currentIsBookmarked: Bool {
        guard let u = webView?.url?.absoluteString else { return false }
        return bookmarks.contains { $0.url == u }
    }

    /// Adds the current page, or removes it if it is already saved.
    func toggleBookmark() {
        guard let wv = webView, let url = wv.url, url.scheme?.hasPrefix("http") == true else { return }
        if let i = bookmarks.firstIndex(where: { $0.url == url.absoluteString }) {
            bookmarks.remove(at: i)
        } else {
            let t = (wv.title ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            bookmarks.insert(Bookmark(title: t.isEmpty ? (url.host ?? url.absoluteString) : t, url: url.absoluteString), at: 0)
        }
    }

    func retryDownload(_ id: UUID) {
        guard let url = downloads.first(where: { $0.id == id })?.retryURL else { return }
        downloads.removeAll { $0.id == id }
        webView?.load(URLRequest(url: url))
    }

    func setHome(_ input: String) {
        let text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.isEmpty { homeURL = ""; return }
        homeURL = text.contains("://") ? text : "https://" + text
    }

    func setHomeToCurrentPage() {
        if let url = webView?.url, url.scheme?.hasPrefix("http") == true { homeURL = url.absoluteString }
    }

    /// Runs on every page. On a Z-Library page it takes over the Download button: a tap on any link or button that points at
    /// /dl/<id>/<hash> (or is the site's "addDownloadedBook" button on a /book/<id>/<hash> page) is stopped and reported,
    /// and the same for the site's own script opening, fetching or clicking such an address.
    static let zDownloadScript = #"""
    (function(){
      if (window.__zdl) return; window.__zdl = 1;
      function ref(u){ try{ var m = new URL(u, location.href).pathname.match(/^\/dl\/(\d+)\/([A-Za-z0-9]+)/); return m?{id:m[1],hash:m[2]}:null }catch(e){ return null } }
      function page(){ var m = location.pathname.match(/^\/book\/(\d+)\/([A-Za-z0-9]+)/); return m?{id:m[1],hash:m[2]}:null }
      function send(r){ try{ window.webkit.messageHandlers.zdl.postMessage(r) }catch(e){} }
      document.addEventListener('click', function(e){
        var el = e.target && e.target.closest ? e.target.closest('a,button,[class*="ownload"]') : null;
        if(!el) return;
        var r = ref(el.getAttribute('href') || el.getAttribute('data-href') || '');
        if(!r){ var a = el.closest('a[href]'); if(a) r = ref(a.getAttribute('href')) }
        if(!r && (el.classList.contains('addDownloadedBook') || /download/i.test(el.className||'')) ) r = page();
        if(r){ e.preventDefault(); e.stopImmediatePropagation(); send(r); }
      }, true);
      var open = window.open; window.open = function(u){ var r = ref(u); if(r){ send(r); return null } return open.apply(this, arguments) };
      var click = HTMLAnchorElement.prototype.click; HTMLAnchorElement.prototype.click = function(){ var r = ref(this.href); if(r){ send(r); return } return click.apply(this, arguments) };
      var f = window.fetch; if(f) window.fetch = function(u){ var x = ref(typeof u === 'string' ? u : (u && u.url)); if(x){ send(x); return Promise.reject(new Error('handled by eLibrary')) } return f.apply(this, arguments) };
      var xo = XMLHttpRequest.prototype.open; XMLHttpRequest.prototype.open = function(m,u){ var x = ref(u); if(x){ send(x); u = 'about:blank' } return xo.apply(this, [m,u].concat([].slice.call(arguments,2))) };
    })();
    """#

    private func build() {
        let cfg = WKWebViewConfiguration()
        for list in BrowserShield.shared.lists { cfg.userContentController.add(list) }
        shieldRevision = BrowserShield.shared.revision
        // Z-Library's Download button: caught inside the page (however the site's own script handles it) and handed to the app.
        cfg.userContentController.add(ZDownloadBridge(self), name: "zdl")
        cfg.userContentController.addUserScript(WKUserScript(source: Self.zDownloadScript, injectionTime: .atDocumentStart, forMainFrameOnly: true))
        cfg.preferences.javaScriptCanOpenWindowsAutomatically = false      // no pop-ups without a real tap
        cfg.allowsInlineMediaPlayback = true
        cfg.mediaTypesRequiringUserActionForPlayback = .all                // no autoplaying video ads
        let wv = WKWebView(frame: .zero, configuration: cfg)
        wv.navigationDelegate = self
        wv.uiDelegate = self
        wv.allowsBackForwardNavigationGestures = true
        wv.isOpaque = false
        wv.scrollView.contentInsetAdjustmentBehavior = .never      // full screen: the page lays itself out, no safe-area push
        wv.backgroundColor = .black
        wv.scrollView.backgroundColor = .black
        observers = [
            wv.observe(\.estimatedProgress) { [weak self] w, _ in DispatchQueue.main.async { self?.progress = w.estimatedProgress } },
            wv.observe(\.isLoading) { [weak self] w, _ in DispatchQueue.main.async { self?.isLoading = w.isLoading } },
            wv.observe(\.canGoBack) { [weak self] w, _ in DispatchQueue.main.async { self?.canGoBack = w.canGoBack } },
            wv.observe(\.canGoForward) { [weak self] w, _ in DispatchQueue.main.async { self?.canGoForward = w.canGoForward } },
            wv.observe(\.url) { [weak self] w, _ in DispatchQueue.main.async { self?.urlChanged(w.url) } },
            wv.scrollView.observe(\.contentOffset) { [weak self] sv, _ in
                let y = sv.contentOffset.y + sv.adjustedContentInset.top, moving = sv.isDragging || sv.isDecelerating
                DispatchQueue.main.async { self?.scrolled(to: y, userMoving: moving) }
            },
        ]
        webView = wv
    }

    private func scrolled(to y: CGFloat, userMoving: Bool) {
        let dy = y - lastY
        lastY = y
        guard userMoving else { return }
        if y < 12 { if chromeHidden { chromeHidden = false }; travel = 0; return }
        if dy > 0 { travel = max(travel, 0) + dy; if travel > 70, !chromeHidden { chromeHidden = true } }
        else if dy < 0 { travel = min(travel, 0) + dy; if travel < -28, chromeHidden { chromeHidden = false } }
    }

    /// Reads the page's background colour (body, then the page itself) and adopts it.
    private func samplePageColor(_ wv: WKWebView) {
        let js = "(function(){function c(e){return e?getComputedStyle(e).backgroundColor:''}var a=c(document.body),b=c(document.documentElement);"
            + "function ok(x){return x&&x!=='rgba(0, 0, 0, 0)'&&x!=='transparent'}return ok(a)?a:(ok(b)?b:'')})()"
        wv.evaluateJavaScript(js) { [weak self] r, _ in
            guard let str = r as? String else { return }
            let n = str.replacingOccurrences(of: "[^0-9.,]", with: "", options: .regularExpression).split(separator: ",").compactMap { Double($0) }
            guard n.count >= 3 else { return }
            let color = UIColor(red: n[0] / 255, green: n[1] / 255, blue: n[2] / 255, alpha: 1)
            DispatchQueue.main.async { self?.pageColor = color }
        }
    }

    private func urlChanged(_ url: URL?) {
        guard let url = url else { return }
        hasPage = true
        currentURL = url
        if !isEditing { addressText = Self.display(url) }
    }

    static func display(_ url: URL) -> String {
        let host = url.host ?? url.absoluteString
        return host.hasPrefix("www.") ? String(host.dropFirst(4)) : host
    }

    func beginEditing() {
        isEditing = true
        if let url = webView?.url { addressText = url.absoluteString }
    }

    func endEditing() {
        isEditing = false
        if let url = webView?.url { addressText = Self.display(url) } else { addressText = "" }
    }

    // MARK: Navigation

    func go(_ input: String) {
        let text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, let wv = webView else { return }
        var url: URL?
        if text.contains("://"), let u = URL(string: text) {
            url = u
        } else if !text.contains(" "), text.contains("."), let u = URL(string: "https://" + text) {
            url = u
        }
        if url == nil {
            var c = URLComponents(string: "https://duckduckgo.com/")
            c?.queryItems = [URLQueryItem(name: "q", value: text)]
            url = c?.url
        }
        if let url = url { wv.load(URLRequest(url: url)) }
    }

    func reloadOrStop() {
        guard let wv = webView else { return }
        if wv.isLoading { wv.stopLoading() } else if wv.url != nil { wv.reload() }
    }

    private func show(_ text: String, open: URL? = nil) {
        let n = BrowserNotice(text: text, openURL: open)
        notice = n
        Task {
            try? await Task.sleep(nanoseconds: 6_000_000_000)
            if notice?.id == n.id { notice = nil }
        }
    }

    // MARK: Which responses are comics

    /// Set by the browser screen: Z-Library's own Download button (a /dl/<id>/<hash> link) was tapped. The book is then
    /// fetched by the app and put straight on the shelf, instead of relying on the site's download page.
    var onZLibraryDownload: ((String, String) -> Void)?

    private func zlibraryDownload(_ url: URL) -> Bool {
        let parts = url.path.split(separator: "/").map(String.init)
        guard let handler = onZLibraryDownload, parts.count >= 3, parts[0] == "dl", parts[1].allSatisfy(\.isNumber),
              !parts[2].isEmpty, parts[2].allSatisfy({ $0.isLetter || $0.isNumber }), ZAPI.shared.isZLibraryHost(url.host) else { return false }
        handler(parts[1], parts[2])
        return true
    }

    private static func isComicURL(_ url: URL) -> Bool {
        let ext = url.pathExtension.lowercased()
        return ext != "" && Self.keptExtensions.contains(ext)
    }

    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
                 decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        guard let url = navigationAction.request.url else { decisionHandler(.cancel); return }
        let scheme = url.scheme?.lowercased() ?? ""
        // App-store hops, intent:// links and other non-web jumps are never followed.
        guard ["http", "https", "about", "blob", "data"].contains(scheme) else {
            blockedCount += 1
            decisionHandler(.cancel)
            return
        }
        if zlibraryDownload(url) { decisionHandler(.cancel); return }
        if navigationAction.shouldPerformDownload || (scheme != "about" && Self.isComicURL(url)) {
            decisionHandler(.download)
            return
        }
        decisionHandler(.allow)
    }

    func webView(_ webView: WKWebView, decidePolicyFor navigationResponse: WKNavigationResponse,
                 decisionHandler: @escaping (WKNavigationResponsePolicy) -> Void) {
        let response = navigationResponse.response
        let mime = (response.mimeType ?? "").lowercased()
        var attachment = false
        if let http = response as? HTTPURLResponse,
           let cd = http.value(forHTTPHeaderField: "Content-Disposition")?.lowercased(), cd.contains("attachment") {
            attachment = true
        }
        let isFile = response.url.map { Self.isComicURL($0) } ?? false
        if navigationResponse.isForMainFrame,
           !navigationResponse.canShowMIMEType || attachment || isFile || Self.comicMIME.contains(mime) {
            decisionHandler(.download)
        } else {
            decisionHandler(.allow)
        }
    }

    func webView(_ webView: WKWebView, navigationAction: WKNavigationAction, didBecome download: WKDownload) {
        track(download)
    }

    func webView(_ webView: WKWebView, navigationResponse: WKNavigationResponse, didBecome download: WKDownload) {
        track(download)
    }

    // MARK: Pop-ups: a real tap on a link from the same site opens here; everything else is held back

    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                 for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        guard let url = navigationAction.request.url else { return nil }
        if zlibraryDownload(url) { return nil }
        if navigationAction.navigationType == .linkActivated {
            let here = webView.url?.host?.replacingOccurrences(of: "www.", with: "")
            let there = url.host?.replacingOccurrences(of: "www.", with: "")
            if here != nil, here == there || (there ?? "").hasSuffix("." + (here ?? "-")) {
                webView.load(URLRequest(url: url))
            } else {
                blockedCount += 1
                show("Held back a new tab to \(Self.display(url)).", open: url)
            }
        } else {
            blockedCount += 1
        }
        return nil
    }

    // MARK: Downloads

    private func track(_ download: WKDownload) {
        download.delegate = self
        let id = UUID()
        downloadIDs[ObjectIdentifier(download)] = id
        wkDownloads[id] = download
        downloads.insert(BrowserDownload(id: id, name: "Starting download…"), at: 0)
        progressObservers[id] = download.progress.observe(\.fractionCompleted) { [weak self] p, _ in
            let done = p.completedUnitCount, all = p.totalUnitCount
            DispatchQueue.main.async { self?.report(id, bytes: done, total: all) }
        }
    }

    /// Records progress and works out the speed (smoothed over the last second or so).
    private func report(_ id: UUID, bytes: Int64, total: Int64) {
        let now = Date()
        var speed: Double? = nil
        if let last = samples[id] {
            let dt = now.timeIntervalSince(last.time)
            if dt >= 0.8 {
                speed = Double(bytes - last.bytes) / dt
                samples[id] = (now, bytes)
            }
        } else {
            samples[id] = (now, bytes)
        }
        update(id) {
            $0.bytes = bytes
            if total > 0 { $0.total = total; $0.progress = min(1, Double(bytes) / Double(total)) }
            if let s = speed { $0.speed = $0.speed == 0 ? s : ($0.speed * 0.5 + s * 0.5) }
        }
    }

    private func update(_ id: UUID, _ change: (inout BrowserDownload) -> Void) {
        if let i = downloads.firstIndex(where: { $0.id == id }) { change(&downloads[i]) }
        if !waiting.isEmpty { startWaiting() }
    }

    /// Removes a download from the list, stopping it first if it is still coming down.
    func dismissDownload(_ id: UUID) {
        if let w = waiting.first(where: { $0.id == id }) {
            waiting.removeAll { $0.id == id }
            w.abort()
        }
        fastDownloads[id]?.cancel()
        fastDownloads[id] = nil
        if let key = downloadIDs.first(where: { $0.value == id })?.key {
            wkDownloads[id]?.cancel { _ in }
            downloadIDs[key] = nil
        }
        wkDownloads[id] = nil
        progressObservers[id] = nil
        if let d = destinations[id] { try? FileManager.default.removeItem(at: d.deletingLastPathComponent()) }
        destinations[id] = nil
        downloads.removeAll { $0.id == id }
    }

    func download(_ download: WKDownload, decideDestinationUsing response: URLResponse, suggestedFilename: String,
                  completionHandler: @escaping (URL?) -> Void) {
        guard let id = downloadIDs[ObjectIdentifier(download)] else { completionHandler(nil); return }
        var name = suggestedFilename.replacingOccurrences(of: "/", with: "_").trimmingCharacters(in: .whitespaces)
        if name.isEmpty { name = "download" }
        let ext = (name as NSString).pathExtension.lowercased()
        if !ext.isEmpty, !Self.keptExtensions.contains(ext), !Self.sniffExtensions.contains(ext) {
            update(id) { $0.name = name; $0.state = .failed("Not a comic or book. Download canceled.") }
            completionHandler(nil)          // passing nil cancels the download
            return
        }
        // The same file already coming down (a page that starts it twice): keep the first, drop this one.
        let twin = downloads.contains { d in
            if d.id != id, d.name == name {
                if case .downloading = d.state { return true }
                if case .queued = d.state { return true }
            }
            return false
        }
        if twin {
            downloads.removeAll { $0.id == id }
            progressObservers[id] = nil
            downloadIDs[ObjectIdentifier(download)] = nil
            completionHandler(nil)
            return
        }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("eLibraryDownload-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let dest = dir.appendingPathComponent(name)
        let begin: () -> Void = { [weak self] in
            guard let self = self else { completionHandler(nil); return }
            self.destinations[id] = dest
            self.update(id) { $0.name = name; $0.state = .downloading }
            completionHandler(dest)
            if let url = response.url, response.expectedContentLength >= 3_000_000, !self.noFast.contains(url.absoluteString) {
                self.accelerate(id: id, download: download, url: url, length: response.expectedContentLength, name: name)
            }
        }
        // Only a couple of downloads run at once; the rest wait their turn (the transfer simply has not started yet).
        let running = downloads.filter { d in
            if d.id == id { return false }
            if case .downloading = d.state { return true }
            return false
        }.count
        if running >= Self.maxActiveDownloads {
            update(id) { $0.name = name; $0.state = .queued }
            waiting.append(WaitingDownload(id: id, start: begin, abort: { completionHandler(nil) }))
        } else {
            begin()
        }
    }

    static let maxActiveDownloads = 2

    private struct WaitingDownload {
        let id: UUID
        let start: () -> Void
        let abort: () -> Void
    }
    private var waiting: [WaitingDownload] = []

    /// Starts the next waiting downloads while there is room.
    private func startWaiting() {
        while !waiting.isEmpty {
            let active = downloads.filter { if case .downloading = $0.state { return true } else { return false } }.count
            if active >= Self.maxActiveDownloads { return }
            let next = waiting.removeFirst()
            next.start()
        }
    }

    // MARK: Fast downloads: the same file over several connections

    private func requestHeaders(for url: URL) async -> [String: String] {
        var h: [String: String] = ["Accept-Encoding": "identity"]
        if let wv = webView {
            if let ua = try? await wv.evaluateJavaScript("navigator.userAgent") as? String { h["User-Agent"] = ua }
            if let page = wv.url { h["Referer"] = page.absoluteString }
            let host = url.host ?? ""
            let cookies = await wv.configuration.websiteDataStore.httpCookieStore.allCookies().filter {
                let d = $0.domain.hasPrefix(".") ? String($0.domain.dropFirst()) : $0.domain
                return host == d || host.hasSuffix("." + d)
            }
            for (k, v) in HTTPCookie.requestHeaderFields(with: cookies) { h[k] = v }
        }
        return h
    }

    /// Asks the server for the first byte only. If it answers with a proper partial response, the file is split up.
    private func probe(_ url: URL, headers: [String: String], length: Int64) async -> Bool {
        var req = URLRequest(url: url)
        req.timeoutInterval = 10
        for (k, v) in headers { req.setValue(v, forHTTPHeaderField: k) }
        req.setValue("bytes=0-0", forHTTPHeaderField: "Range")
        guard let (_, resp) = try? await URLSession.shared.data(for: req),
              let http = resp as? HTTPURLResponse, http.statusCode == 206,
              let range = http.value(forHTTPHeaderField: "Content-Range"),
              range.hasSuffix("/\(length)") else { return false }
        return true
    }

    private func accelerate(id: UUID, download: WKDownload, url: URL, length: Int64, name: String) {
        Task {
            let headers = await requestHeaders(for: url)
            guard await probe(url, headers: headers, length: length) else {
                Console.log("browser: \(name) stays on one connection")
                return
            }
            // It may have finished, failed or been stopped while we asked: then there is nothing left to speed up.
            guard downloadIDs[ObjectIdentifier(download)] == id else { return }
            // The server supports ranges: stop the single-connection download and fetch it in pieces instead.
            if let old = destinations[id] { try? FileManager.default.removeItem(at: old.deletingLastPathComponent()) }
            fastDownloads[id] = nil
            progressObservers[id] = nil
            downloadIDs[ObjectIdentifier(download)] = nil
            wkDownloads[id] = nil
            download.cancel { _ in }
            let dir = FileManager.default.temporaryDirectory.appendingPathComponent("eLibraryDownload-\(UUID().uuidString)")
            let dest = dir.appendingPathComponent(name)
            destinations[id] = dest
            update(id) { $0.fast = true; $0.total = length }
            Console.log("browser: \(name) downloading over several connections (more are added while it speeds up)")
            let fast = SegmentedDownloader(url: url, headers: headers, total: length, dest: dest, connections: 8)
            fast.onProgress = { [weak self] bytes in
                DispatchQueue.main.async { self?.report(id, bytes: bytes, total: length) }
            }
            fast.onFinish = { [weak self] error in
                DispatchQueue.main.async {
                    guard let self = self else { return }
                    self.fastDownloads[id] = nil
                    if error == nil {
                        self.completed(id: id, dest: dest)
                    } else {
                        Console.log("browser: fast download failed (\(error?.localizedDescription ?? "")), retrying on one connection")
                        self.fallBack(id: id, url: url)
                    }
                }
            }
            fastDownloads[id] = fast
            fast.start()
        }
    }

    /// The pieces would not come through: run the whole download again the ordinary way.
    private func fallBack(id: UUID, url: URL) {
        noFast.insert(url.absoluteString)
        dismissDownload(id)
        guard let wv = webView else { return }
        var req = URLRequest(url: url)
        if let page = wv.url { req.setValue(page.absoluteString, forHTTPHeaderField: "Referer") }
        wv.startDownload(using: req) { [weak self] dl in self?.track(dl) }
    }

    func downloadDidFinish(_ download: WKDownload) {
        let key = ObjectIdentifier(download)
        guard let id = downloadIDs[key], let dest = destinations[id] else { return }
        downloadIDs[key] = nil
        progressObservers[id] = nil
        completed(id: id, dest: dest)
    }

    private func completed(id: UUID, dest destination: URL) {
        var dest = destination
        var ext = dest.pathExtension.lowercased()
        if !Self.keptExtensions.contains(ext) {
            // No usable extension: look inside the file to see what it is.
            if let sniffed = Self.sniff(dest) {
                let renamed = dest.deletingPathExtension().appendingPathExtension(sniffed)
                try? FileManager.default.moveItem(at: dest, to: renamed)
                dest = renamed
                ext = sniffed
            } else {
                try? FileManager.default.removeItem(at: dest.deletingLastPathComponent())
                update(id) { $0.state = .failed("This file isn't a comic or book.") }
                return
            }
        }
        update(id) { $0.progress = 1; $0.state = .adding }
        guard let library = library else { return }
        let name = dest.lastPathComponent
        Task {
            let (book, saved) = await library.addDownload(dest)
            try? FileManager.default.removeItem(at: dest.deletingLastPathComponent())
            update(id) {
                if book == nil { $0.state = .failed("Downloaded, but couldn't be added.") }
                else if saved > 0 { $0.state = .done("In your library · \(ByteCountFormatter.string(fromByteCount: saved, countStyle: .file)) saved") }
                else { $0.state = .done("In your library") }
            }
            Console.log("browser: downloaded \(name)")
        }
    }

    func download(_ download: WKDownload, didFailWithError error: Error, resumeData: Data?) {
        let key = ObjectIdentifier(download)
        guard let id = downloadIDs[key] else { return }          // one we replaced with a faster download
        downloadIDs[key] = nil
        progressObservers[id] = nil
        let cancelled = (error as NSError).code == NSURLErrorCancelled
        if cancelled, case .failed = downloads.first(where: { $0.id == id })?.state ?? .downloading { return }
        let source = download.originalRequest?.url
        update(id) { $0.state = .failed("Download failed."); $0.retryURL = source }
        Console.log("browser: download failed: \(error.localizedDescription)")
    }

    private static func sniff(_ url: URL) -> String? {
        guard let h = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? h.close() }
        let b = [UInt8]((try? h.read(upToCount: 8)) ?? Data())
        if b.starts(with: [0x50, 0x4B]) { return "cbz" }
        if b.starts(with: [0x52, 0x61, 0x72, 0x21]) { return "cbr" }
        if b.starts(with: [0x37, 0x7A, 0xBC, 0xAF]) { return "cb7" }
        if b.starts(with: [0x25, 0x50, 0x44, 0x46]) { return "pdf" }
        return nil
    }
}


/// Passes the page's "download this Z-Library book" message to the browser model (weakly, so the web view can go away).
private final class ZDownloadBridge: NSObject, WKScriptMessageHandler {
    weak var model: BrowserModel?
    init(_ model: BrowserModel) { self.model = model }
    func userContentController(_ c: WKUserContentController, didReceive message: WKScriptMessage) {
        guard let d = message.body as? [String: String], let id = d["id"], let hash = d["hash"],
              ZAPI.shared.isZLibraryHost(message.frameInfo.request.url?.host) else { return }
        Task { @MainActor in self.model?.onZLibraryDownload?(id, hash) }
    }
}
