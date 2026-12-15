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
            var mime = publication.linkWithHREF(any)?.mediaType?.string ?? Self.mime(for: decoded)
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

/// Lays EPUB chapters out into fixed pages with hidden web views and photographs each page.
///
/// Up to three chapters (the one you're in and its neighbours) stay laid out at once, each in its own web view, so
/// turning pages never reloads a chapter. All work still happens one job at a time.
@MainActor
final class EPUBSource: NSObject, PageSource, WKNavigationDelegate {
    private final class Slot {
        let web: WKWebView
        var section: Int?
        var generation = -1
        var lastUsed = 0
        var navigation: CheckedContinuation<Bool, Never>?
        init(web: WKWebView) { self.web = web }
    }

    private struct LinkRect { let rect: CGRect; let href: String }

    private let publication: Publication
    private let index: PositionIndex
    private let handler: EBSchemeHandler
    private let fonts: [FontFile]
    private var slots: [Slot] = []
    private weak var host: UIView?

    private var prefs = ReaderPrefs()
    private var size = CGSize(width: 390, height: 844)
    private var generation = 0
    private var epoch = 0                       // bumped by cancelSpeculative()
    private var clock = 0
    private var counts: [Int: Int] = [:]
    private var queueTail: Task<Void, Never> = Task {}
    private let images = NSCache<NSString, UIImage>()
    private var linkRects: [String: [LinkRect]] = [:]

    private static let maxSlots = 3

    init(publication: Publication, index: PositionIndex, fonts: [FontFile]) {
        self.publication = publication
        self.index = index
        self.fonts = fonts
        handler = EBSchemeHandler(publication: publication)
        handler.fontFiles = Dictionary(fonts.map { ($0.route, $0.url) }, uniquingKeysWith: { a, _ in a })
        super.init()
        images.countLimit = 24
    }

    var sectionCount: Int { index.readingOrder.count }

    func attach(to host: UIView) { self.host = host }

    func configure(prefs: ReaderPrefs, size: CGSize) {
        self.prefs = prefs
        self.size = CGSize(width: size.width.rounded(.down), height: size.height.rounded(.down))   // whole points, so page N starts exactly at N * width
        generation += 1
        epoch += 1
        counts = [:]
        linkRects = [:]
        images.removeAllObjects()
        for slot in slots { slot.web.frame = CGRect(origin: .zero, size: self.size) }
    }

    // MARK: Web views

    private func makeSlot() -> Slot {
        let cfg = WKWebViewConfiguration()
        cfg.setURLSchemeHandler(handler, forURLScheme: "eb")
        cfg.defaultWebpagePreferences.allowsContentJavaScript = false   // the book's own scripts stay off; ours still run
        let web = WKWebView(frame: CGRect(origin: .zero, size: size), configuration: cfg)
        web.navigationDelegate = self
        web.scrollView.isScrollEnabled = false
        web.scrollView.contentInsetAdjustmentBehavior = .never
        web.isUserInteractionEnabled = false
        web.isOpaque = false
        host?.insertSubview(web, at: 0)     // behind the page views, so it is never seen
        return Slot(web: web)
    }

    /// The web view that holds `section`: the one already showing it, else a free one, else the least recently used.
    private func slot(for section: Int) -> Slot {
        clock += 1
        let chosen: Slot
        if let s = slots.first(where: { $0.section == section }) { chosen = s }
        else if let free = slots.first(where: { $0.section == nil }) { chosen = free }
        else if slots.count < Self.maxSlots { chosen = makeSlot(); slots.append(chosen) }
        else { chosen = slots.min { $0.lastUsed < $1.lastUsed }! }
        chosen.lastUsed = clock
        return chosen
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

    private func navigate(_ slot: Slot, _ url: URL) async -> Bool {
        await withCheckedContinuation { c in
            slot.navigation = c
            slot.web.load(URLRequest(url: url))
        }
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { finish(webView, true) }
    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) { finish(webView, false) }
    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) { finish(webView, false) }
    private func finish(_ web: WKWebView, _ ok: Bool) {
        guard let slot = slots.first(where: { $0.web === web }) else { return }
        slot.navigation?.resume(returning: ok)
        slot.navigation = nil
    }

    private static let measureJS = """
    document.body.style.transform = 'none';
    await document.fonts.ready;
    await Promise.all(Array.from(document.images).map(i => i.decode ? i.decode().catch(() => {}) : null));
    await new Promise(r => requestAnimationFrame(() => requestAnimationFrame(r)));
    const w = window.innerWidth, el = document.scrollingElement || document.documentElement;
    return { count: Math.max(1, Math.ceil((el.scrollWidth - 2) / w)), parseError: !!document.querySelector('parsererror') };
    """

    private func run(_ slot: Slot, _ js: String, _ args: [String: Any] = [:]) async -> Any? {
        try? await slot.web.callAsyncJavaScript(js, arguments: args, in: nil, contentWorld: .defaultClient)
    }

    /// Makes sure `section` is laid out in its web view for the current settings, and counts its pages.
    private func prepare(_ section: Int) async -> Slot? {
        guard section >= 0, section < sectionCount else { return nil }
        let slot = slot(for: section)
        if slot.section == section, slot.generation == generation, counts[section] != nil { return slot }
        let gen = generation
        if slot.section != section {
            slot.section = nil
            guard let url = chapterURL(section, html: false), await navigate(slot, url) else { counts[section] = 1; return nil }
            slot.section = section
        }
        var result = await style(slot)
        if (result?["parseError"] as? Bool) == true, let url = chapterURL(section, html: true), await navigate(slot, url) {
            result = await style(slot)      // chapter wasn't valid XHTML; read it as plain HTML instead
        }
        guard gen == generation else { return nil }
        counts[section] = max(1, (result?["count"] as? Int) ?? 1)
        slot.generation = gen
        return slot
    }

    private func style(_ slot: Slot) async -> [String: Any]? {
        let css = EPUBStyle.css(prefs: prefs, size: size, fonts: fonts)
        _ = await run(slot, """
        const d = document, h = d.head || d.documentElement;
        let m = d.querySelector('meta[name=viewport]');
        if (!m) { m = d.createElement('meta'); m.name = 'viewport'; h.appendChild(m); }
        m.content = 'width=device-width, initial-scale=1, maximum-scale=1, user-scalable=no';
        let s = d.getElementById('eb-style');
        if (!s) { s = d.createElement('style'); s.id = 'eb-style'; h.appendChild(s); }
        s.textContent = css;
        """, ["css": css])
        return await run(slot, Self.measureJS) as? [String: Any]
    }

    /// Scrolls the web view to `page`, photographs it, and notes where its links are.
    private func snapshot(_ slot: Slot, page: Int, key: String) async -> UIImage? {
        let found = await run(slot, """
        const el = document.scrollingElement || document.documentElement;
        // Slide the page into view with a transform: unlike scrollLeft it can never be clamped short on the last page.
        el.scrollLeft = 0;
        document.body.style.transform = 'translateX(' + (-page * window.innerWidth) + 'px)';
        await new Promise(r => requestAnimationFrame(() => requestAnimationFrame(r)));
        const out = [];
        for (const a of document.querySelectorAll('a[href]')) {
          for (const r of a.getClientRects()) {
            if (r.width > 2 && r.right > 0 && r.left < window.innerWidth) out.push({ x: r.left, y: r.top, w: r.width, h: r.height, href: a.href });
          }
        }
        return out;
        """, ["page": page])
        linkRects[key] = (found as? [[String: Any]] ?? []).compactMap { d in
            guard let x = (d["x"] as? NSNumber)?.doubleValue, let y = (d["y"] as? NSNumber)?.doubleValue,
                  let w = (d["w"] as? NSNumber)?.doubleValue, let h = (d["h"] as? NSNumber)?.doubleValue,
                  let href = d["href"] as? String else { return nil }
            return LinkRect(rect: CGRect(x: x, y: y, width: w, height: h), href: href)
        }
        let cfg = WKSnapshotConfiguration()
        cfg.rect = CGRect(origin: .zero, size: size)
        cfg.snapshotWidth = NSNumber(value: Double(size.width))
        return try? await slot.web.takeSnapshot(configuration: cfg)
    }

    // MARK: PageSource

    func knownPageCount(in section: Int) -> Int? { counts[section] }

    func pageCount(in section: Int) async -> Int { await layout(section, speculativeEpoch: nil) }
    func prefetchLayout(section: Int) async { _ = await layout(section, speculativeEpoch: epoch) }

    private func layout(_ section: Int, speculativeEpoch: Int?) async -> Int {
        if let n = counts[section] { return n }
        let gen = generation
        return await serialized { [self] in
            if let e = speculativeEpoch, e != epoch { return counts[section] ?? 1 }
            guard gen == generation else { return counts[section] ?? 1 }
            _ = await prepare(section)
            return counts[section] ?? 1
        }
    }

    func cancelSpeculative() { epoch += 1 }

    private func key(_ a: PageAddress) -> String { "\(generation):\(a.section):\(a.page)" }
    func cachedImage(_ a: PageAddress) -> UIImage? { images.object(forKey: key(a) as NSString) }

    func render(_ a: PageAddress) async -> UIImage? { await renderJob(a, speculativeEpoch: nil) }
    func prefetch(_ a: PageAddress) async { _ = await renderJob(a, speculativeEpoch: epoch) }

    private func renderJob(_ a: PageAddress, speculativeEpoch: Int?) async -> UIImage? {
        if let c = cachedImage(a) { return c }
        let gen = generation
        return await serialized { [self] in
            if let e = speculativeEpoch, e != epoch { return nil }
            guard gen == generation else { return nil }
            if let c = cachedImage(a) { return c }
            guard let slot = await prepare(a.section) else { return nil }
            let page = min(a.page, (counts[a.section] ?? 1) - 1)
            let k = key(PageAddress(section: a.section, page: page))
            guard let img = await snapshot(slot, page: page, key: k), gen == generation else { return nil }
            images.setObject(img, forKey: k as NSString)
            return img
        }
    }

    // MARK: Words

    /// Puts the page back under the hidden web view and asks it which word sits at the point.
    func word(at point: CGPoint, on a: PageAddress) async -> String? {
        let gen = generation
        return await serialized { [self] in
            guard gen == generation, let slot = await prepare(a.section) else { return nil }
            let page = min(a.page, (counts[a.section] ?? 1) - 1)
            let w = await run(slot, Self.wordJS, ["page": page, "x": Double(point.x), "y": Double(point.y)]) as? String
            return (w?.isEmpty ?? true) ? nil : w
        }
    }

    private static let wordJS = """
    document.body.style.transform = 'translateX(' + (-page * window.innerWidth) + 'px)';
    await new Promise(r => requestAnimationFrame(() => requestAnimationFrame(r)));
    const r = document.caretRangeFromPoint(x, y);
    if (!r || !r.startContainer || r.startContainer.nodeType !== 3) return '';
    const t = r.startContainer.textContent;
    const isW = c => /[\\p{L}\\p{N}'’-]/u.test(c);
    let s = r.startOffset, e = r.startOffset;
    while (s > 0 && isW(t[s - 1])) s--;
    while (e < t.length && isW(t[e])) e++;
    return t.slice(s, e).replace(/^['’-]+|['’-]+$/g, '');
    """

    // MARK: Links

    func link(at point: CGPoint, on a: PageAddress) -> BookLink? {
        guard let rects = linkRects[key(a)] else { return nil }
        for r in rects where r.rect.insetBy(dx: -8, dy: -8).contains(point) { return bookLink(r.href) }
        return nil
    }

    private func bookLink(_ href: String) -> BookLink? {
        let prefix = "eb://book/"
        if href.hasPrefix(prefix) {
            let path = String(href.dropFirst(prefix.count))
            return index.section(ofHref: path) == nil ? nil : .inside(ReadiumShared.Link(href: path))
        }
        if let url = URL(string: href), ["http", "https", "mailto"].contains(url.scheme ?? "") { return .outside(url) }
        return nil
    }

    // MARK: Locations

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
            guard gen == generation, let slot = await prepare(s) else { return nil }
            let r = await run(slot, """
            const el = document.getElementById(id) || document.getElementsByName(id)[0];
            if (!el) return null;
            document.body.style.transform = 'none';
            return Math.floor(el.getBoundingClientRect().left / window.innerWidth);
            """, ["id": fragment.removingPercentEncoding ?? fragment])
            return (r as? NSNumber)?.intValue
        }
        return PageAddress(section: s, page: max(0, min(n - 1, page ?? 0)))
    }

    func locator(for a: PageAddress) -> Locator? {
        guard let n = counts[a.section] else { return index.locator(section: a.section, progression: 0) }
        return index.locator(section: a.section, progression: Double(a.page) / Double(n))
    }
}
