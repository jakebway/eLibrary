import UIKit
import WebKit
import UniformTypeIdentifiers
import ReadiumShared

/// Serves the book's files (chapters, images, styles) and installed fonts to the page web view as `eb://book/...`.
final class EBSchemeHandler: NSObject, WKURLSchemeHandler {
    private let publication: Publication
    var fontFiles: [String: URL] = [:]
    private var stopped = Set<ObjectIdentifier>()

    init(publication: Publication) { self.publication = publication }

    func webView(_ webView: WKWebView, start task: WKURLSchemeTask) {
        guard let url = task.request.url else { task.didFailWithError(URLError(.badURL)); return }
        let id = ObjectIdentifier(task)
        stopped.remove(id)
        Task { @MainActor in
            let (data, mime) = await self.load(url)
            guard !self.stopped.contains(id) else { return }
            guard let data else { task.didFailWithError(URLError(.fileDoesNotExist)); return }
            let headers = ["Content-Type": mime, "Content-Length": "\(data.count)", "Access-Control-Allow-Origin": "*"]
            task.didReceive(HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: headers)!)
            task.didReceive(data)
            task.didFinish()
        }
    }

    func webView(_ webView: WKWebView, stop task: WKURLSchemeTask) { stopped.insert(ObjectIdentifier(task)) }

    @MainActor private func load(_ url: URL) async -> (Data?, String) {
        let encoded = String(url.absoluteString.dropFirst("eb://book/".count)).split(separator: "?").first.map(String.init) ?? ""
        let decoded = encoded.removingPercentEncoding ?? encoded
        if decoded.hasPrefix("__fonts/") {
            let file = fontFiles[decoded]
            return (file.flatMap { try? Data(contentsOf: $0) }, "font/ttf")
        }
        let forceHTML = url.query?.contains("html=1") == true
        for candidate in [encoded, decoded] {
            guard let any = AnyURL(string: candidate), let res = publication.get(any), let data = try? await res.read().get() else { continue }
            var mime = publication.linkWithHREF(candidate)?.mediaType?.string ?? Self.mime(for: decoded)
            if forceHTML { mime = "text/html" }
            return (data, mime)
        }
        return (nil, "application/octet-stream")
    }

    private static func mime(for path: String) -> String {
        let ext = (path as NSString).pathExtension.lowercased()
        switch ext {
        case "xhtml", "xml": return "application/xhtml+xml"
        case "html", "htm": return "text/html"
        case "css": return "text/css"
        case "svg": return "image/svg+xml"
        default: return UTType(filenameExtension: ext)?.preferredMIMEType ?? "application/octet-stream"
        }
    }
}

/// Lays EPUB chapters out into fixed pages with a hidden web view and photographs each page.
/// One web view does everything, one job at a time, so chapter changes never overlap.
@MainActor
final class EPUBSource: NSObject, PageSource, WKNavigationDelegate {
    private let publication: Publication
    private let index: PositionIndex
    private let handler: EBSchemeHandler
    private let web: WKWebView
    private let fonts: [FontFile]

    private var prefs = ReaderPrefs()
    private var size = CGSize(width: 390, height: 844)
    private var generation = 0
    private var counts: [Int: Int] = [:]
    private var loaded: (section: Int, generation: Int)?
    private var navigation: CheckedContinuation<Bool, Never>?
    private var queueTail: Task<Void, Never> = Task {}
    private let images = NSCache<NSString, UIImage>()

    init(publication: Publication, index: PositionIndex, fonts: [FontFile]) {
        self.publication = publication
        self.index = index
        self.fonts = fonts
        handler = EBSchemeHandler(publication: publication)
        handler.fontFiles = Dictionary(fonts.map { ($0.route, $0.url) }, uniquingKeysWith: { a, _ in a })
        let cfg = WKWebViewConfiguration()
        cfg.setURLSchemeHandler(handler, forURLScheme: "eb")
        cfg.defaultWebpagePreferences.allowsContentJavaScript = false   // the book's own scripts stay off; ours still run
        web = WKWebView(frame: CGRect(x: 0, y: 0, width: 390, height: 844), configuration: cfg)
        super.init()
        web.navigationDelegate = self
        web.scrollView.isScrollEnabled = false
        web.scrollView.contentInsetAdjustmentBehavior = .never
        web.isUserInteractionEnabled = false
        web.isOpaque = false
        images.countLimit = 14
    }

    var sectionCount: Int { index.readingOrder.count }

    func attach(to host: UIView) {
        web.frame = CGRect(origin: .zero, size: size)
        host.insertSubview(web, at: 0)      // behind the page views, so it is never seen
    }

    func configure(prefs: ReaderPrefs, size: CGSize) {
        self.prefs = prefs
        self.size = size
        web.frame = CGRect(origin: .zero, size: size)
        generation += 1
        counts = [:]
        images.removeAllObjects()
    }

    // MARK: Job queue

    private func serialized<T>(_ work: @escaping () async -> T) async -> T {
        let previous = queueTail
        let job = Task { () -> T in
            await previous.value
            return await work()
        }
        queueTail = Task { _ = await job.value }
        return await job.value
    }

    // MARK: Layout

    private func chapterURL(_ section: Int, html: Bool) -> URL? {
        let href = PositionIndex.base(index.readingOrder[section].href)
        return URL(string: "eb://book/" + href.trimmingCharacters(in: CharacterSet(charactersIn: "/")) + (html ? "?html=1" : ""))
    }

    private func navigate(_ url: URL) async -> Bool {
        await withCheckedContinuation { c in
            navigation = c
            web.load(URLRequest(url: url))
        }
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { finishNavigation(true) }
    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) { finishNavigation(false) }
    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) { finishNavigation(false) }
    private func finishNavigation(_ ok: Bool) { navigation?.resume(returning: ok); navigation = nil }

    private static let measureJS = """
    await document.fonts.ready;
    await Promise.all(Array.from(document.images).map(i => i.decode ? i.decode().catch(() => {}) : null));
    await new Promise(r => requestAnimationFrame(() => requestAnimationFrame(r)));
    const w = window.innerWidth, el = document.scrollingElement || document.documentElement;
    return { count: Math.max(1, Math.ceil((el.scrollWidth - 2) / w)), parseError: !!document.querySelector('parsererror') };
    """

    private func run(_ js: String, _ args: [String: Any] = [:]) async -> Any? {
        try? await web.callAsyncJavaScript(js, arguments: args, in: nil, contentWorld: .defaultClient)
    }

    /// Makes sure `section` is on screen in the web view, styled for the current settings, and counts its pages.
    private func prepare(_ section: Int) async -> Bool {
        guard section >= 0, section < sectionCount else { return false }
        if loaded?.section == section, loaded?.generation == generation, counts[section] != nil { return true }
        let gen = generation
        if loaded?.section != section || loaded == nil {
            guard let url = chapterURL(section, html: false), await navigate(url) else { counts[section] = 1; return false }
        }
        var result = await style()
        if (result?["parseError"] as? Bool) == true, let url = chapterURL(section, html: true), await navigate(url) {
            result = await style()     // chapter wasn't valid XHTML; read it as plain HTML instead
        }
        guard gen == generation else { return false }
        counts[section] = max(1, (result?["count"] as? Int) ?? 1)
        loaded = (section, gen)
        return true
    }

    private func style() async -> [String: Any]? {
        let css = EPUBStyle.css(prefs: prefs, size: size, fonts: fonts)
        _ = await run("""
        const d = document, h = d.head || d.documentElement;
        let m = d.querySelector('meta[name=viewport]');
        if (!m) { m = d.createElement('meta'); m.name = 'viewport'; h.appendChild(m); }
        m.content = 'width=device-width, initial-scale=1, maximum-scale=1, user-scalable=no';
        let s = d.getElementById('eb-style');
        if (!s) { s = d.createElement('style'); s.id = 'eb-style'; h.appendChild(s); }
        s.textContent = css;
        """, ["css": css])
        return await run(Self.measureJS) as? [String: Any]
    }

    private func snapshot(page: Int) async -> UIImage? {
        _ = await run("""
        const el = document.scrollingElement || document.documentElement;
        el.scrollLeft = page * window.innerWidth;
        await new Promise(r => requestAnimationFrame(() => requestAnimationFrame(r)));
        """, ["page": page])
        let cfg = WKSnapshotConfiguration()
        cfg.rect = CGRect(origin: .zero, size: size)
        cfg.snapshotWidth = NSNumber(value: Double(size.width))
        return try? await web.takeSnapshot(configuration: cfg)
    }

    // MARK: PageSource

    func knownPageCount(in section: Int) -> Int? { counts[section] }

    func pageCount(in section: Int) async -> Int {
        if let n = counts[section] { return n }
        let gen = generation
        return await serialized { [self] in
            guard gen == generation else { return counts[section] ?? 1 }
            _ = await prepare(section)
            return counts[section] ?? 1
        }
    }

    private func key(_ a: PageAddress) -> NSString { "\(generation):\(a.section):\(a.page)" as NSString }
    func cachedImage(_ a: PageAddress) -> UIImage? { images.object(forKey: key(a)) }

    func render(_ a: PageAddress) async -> UIImage? {
        if let c = cachedImage(a) { return c }
        let gen = generation
        return await serialized { [self] in
            guard gen == generation else { return nil }
            if let c = cachedImage(a) { return c }
            guard await prepare(a.section) else { return nil }
            let page = min(a.page, (counts[a.section] ?? 1) - 1)
            guard let img = await snapshot(page: page), gen == generation else { return nil }
            images.setObject(img, forKey: key(a))
            return img
        }
    }

    func address(for locator: Locator) async -> PageAddress? {
        guard let s = index.section(ofHref: locator.href.string) else { return nil }
        let n = await pageCount(in: s)
        let p = index.progression(of: locator)
        return PageAddress(section: s, page: max(0, min(n - 1, Int((p * Double(n)).rounded(.down)))))
    }

    func address(for link: ReadiumShared.Link) async -> PageAddress? {
        guard let s = index.section(ofHref: link.href) else { return nil }
        let n = await pageCount(in: s)
        guard let fragment = PositionIndex.fragment(link.href) else { return PageAddress(section: s, page: 0) }
        let gen = generation
        let page: Int? = await serialized { [self] in
            guard gen == generation, await prepare(s) else { return nil }
            let r = await run("""
            const el = document.getElementById(id) || document.getElementsByName(id)[0];
            if (!el) return null;
            const sc = document.scrollingElement || document.documentElement;
            return Math.floor((el.getBoundingClientRect().left + sc.scrollLeft) / window.innerWidth);
            """, ["id": fragment])
            return r as? Int
        }
        return PageAddress(section: s, page: max(0, min(n - 1, page ?? 0)))
    }

    func locator(for a: PageAddress) -> Locator? {
        guard let n = counts[a.section] else { return index.locator(section: a.section, progression: 0) }
        return index.locator(section: a.section, progression: Double(a.page) / Double(n))
    }
}
