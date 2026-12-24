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
        /// The anchor split applied to this chapter's page (nil: the chapter is as the book has it).
        var anchorKey: Double?
        /// Which version of the highlights this page has painted (-1: none yet).
        var marksVersion = -1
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
    /// For each laid-out chapter: how far through its text every page starts (0...1).
    private var starts: [Int: [Double]] = [:]
    private var queueTail: Task<Void, Never> = Task {}
    /// Set by the reader so measured layouts are remembered between openings (same book, same text settings, same screen).
    var cacheID: String?
    /// Called each time another chapter has been measured, so page totals can be refreshed.
    var onMeasured: (() -> Void)?
    private var measureTask: Task<Void, Never>?
    private var saveTask: Task<Void, Never>?
    private var cacheSig = ""
    /// A web view of its own for measuring chapters in the background, so it never pushes out the chapters being read.
    private var measurer: Slot?
    /// Jobs waiting in the queue. Background measuring only runs while this is zero, so turning pages always comes first.
    private var queued = 0
    /// Chapters measured in a reading web view for the current settings. Only these are trusted to end a chapter.
    private var verified = Set<Int>()
    /// UI tests only (-pageDebug): who measured which chapter, and what they found.
    private(set) var debugLog: [String] = []
    private static let debugging = ProcessInfo.processInfo.arguments.contains("-pageDebug")
    private let images = NSCache<NSString, UIImage>()
    private var linkRects: [String: [LinkRect]] = [:]
    /// Where the new layout must start a page: (chapter, how far through its text). See `anchorJS`.
    private var anchor: (section: Int, progression: Double)?
    private var pendingAnchor: (section: Int, progression: Double)?
    /// The page the anchor landed on, per chapter.
    private var anchorPages: [Int: Int] = [:]
    /// Highlights by chapter, the search match to mark, and where highlights sit on each photographed page.
    private var highlightsBySection: [Int: [BookHighlight]] = [:]
    private var searchMark: (section: Int, start: Int, end: Int)?
    private var marksVersion = 0
    private struct MarkRect { let rect: CGRect; let id: String }
    private var markRects: [String: [MarkRect]] = [:]

    private static let maxSlots = 3

    init(publication: Publication, index: PositionIndex, fonts: [FontFile]) {
        self.publication = publication
        self.index = index
        self.fonts = fonts
        handler = EBSchemeHandler(publication: publication)
        handler.fontFiles = Dictionary(fonts.map { ($0.route, $0.url) }, uniquingKeysWith: { a, _ in a })
        super.init()
        images.countLimit = 12           // a page is up to 11 MB; the reader looks at most four ahead and two behind
    }

    var sectionCount: Int { index.readingOrder.count }

    func attach(to host: UIView) { self.host = host }

    func setAnchor(_ locator: Locator?) {
        guard let locator, let s = index.section(ofHref: locator.href.string) else { pendingAnchor = nil; return }
        let p = index.progression(of: locator)
        pendingAnchor = p > 0.000001 && p < 1 ? (s, p) : nil
    }

    private func anchorKey(for section: Int) -> Double? { anchor?.section == section ? anchor?.progression : nil }

    func configure(prefs: ReaderPrefs, size: CGSize) {
        finishSave()
        anchor = pendingAnchor
        pendingAnchor = nil
        anchorPages = [:]
        self.prefs = prefs
        self.size = CGSize(width: size.width.rounded(.down), height: size.height.rounded(.down))   // whole points, so page N starts exactly at N * width
        generation += 1
        epoch += 1
        counts = [:]
        starts = [:]
        measureTask?.cancel(); measureTask = nil
        verified = []
        loadCache()
        linkRects = [:]
        markRects = [:]
        images.removeAllObjects()
        for slot in slots + [measurer].compactMap({ $0 }) { slot.web.frame = CGRect(origin: .zero, size: self.size) }
        measurer?.section = nil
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
        queued += 1
        let job = Task { () -> T in
            await previous.value
            defer { queued -= 1 }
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
    /// iOS can stop a hidden web view's process to free memory. Forget what it held so the chapter is simply loaded again.
    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        finish(webView, false)
        for slot in slots + [measurer].compactMap({ $0 }) where slot.web === webView { slot.section = nil; slot.generation = -1 }
        images.removeAllObjects()
    }
    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) { finish(webView, false) }
    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) { finish(webView, false) }
    private func finish(_ web: WKWebView, _ ok: Bool) {
        guard let slot = slots.first(where: { $0.web === web }) ?? (measurer?.web === web ? measurer : nil) else { return }
        slot.navigation?.resume(returning: ok)
        slot.navigation = nil
    }

    /// Lays the chapter out, then reports its page count and, for every page, how far through the chapter's TEXT that page
    /// starts. Saving "how far through the text" (not "page N of M") keeps your place exact when the layout changes.
    private static let measureJS = """
    document.body.style.transform = 'none';
    const el = document.scrollingElement || document.documentElement;
    const nap = ms => new Promise(r => setTimeout(r, ms));
    const frames = () => new Promise(r => requestAnimationFrame(() => requestAnimationFrame(r)));
    // Lay the page out FIRST so the fonts and images it needs start loading, then wait for them. Waiting for
    // `fonts.ready` before any layout returns at once, and the count would depend on how fast the font arrived.
    // `quick` is for a chapter that is already laid out here (its fonts and pictures are in) and only changes size.
    void el.scrollWidth;
    await frames();
    await document.fonts.ready;
    await Promise.all(Array.from(document.images).map(i => i.complete ? null : Promise.race([
      new Promise(r => { i.addEventListener('load', r, { once: true }); i.addEventListener('error', r, { once: true }); }), nap(2500)])));
    await Promise.all(Array.from(document.images).map(i => i.decode ? i.decode().catch(() => {}) : null));
    // The count is only trusted once the layout stops changing: two equal readings in a row.
    const need = quick ? 1 : 2;
    let last = -1, stable = 0, width = 0;
    for (let i = 0; i < 12 && stable < need; i++) {
      if (i > 0 || !quick) await frames();
      width = el.scrollWidth;
      if (quick && Math.abs(window.innerWidth - screenW) > 1.5) { last = -1; stable = 0; continue; }   // the web view hasn't resized yet
      if (width === last) stable++; else { stable = 0; last = width; }
      if (stable < need && !quick) await nap(40);
    }
    const w = window.innerWidth;
    const count = Math.max(1, Math.ceil((width - 2) / w));
    const starts = new Array(count).fill(null);
    starts[0] = 0;
    try {
      if (count > 1) {
        const nodes = []; let total = 0;
        const walker = document.createTreeWalker(document.body, NodeFilter.SHOW_TEXT);
        for (let n = walker.nextNode(); n; n = walker.nextNode()) {
          const tag = n.parentElement ? n.parentElement.tagName : '';
          if (tag === 'SCRIPT' || tag === 'STYLE' || !n.nodeValue.trim()) continue;
          nodes.push({ n: n, start: total }); total += n.nodeValue.length;
        }
        const range = document.createRange();
        const pageOf = (n, j) => {
          range.setStart(n, j); range.setEnd(n, j + 1);
          const r = range.getClientRects();
          return (r.length && r[0].width > 0) ? Math.floor((r[0].left + 1) / w) : null;
        };
        const pageFwd = (n, o) => { for (let j = o; j < Math.min(n.nodeValue.length, o + 12); j++) { const p = pageOf(n, j); if (p !== null) return p; } return null; };
        const pageBack = (n, lo) => { for (let j = n.nodeValue.length - 1; j >= Math.max(lo, n.nodeValue.length - 12); j--) { const p = pageOf(n, j); if (p !== null) return p; } return null; };
        let next = 1;
        for (const item of nodes) {
          if (next >= count || total === 0) break;
          let lo = 0;
          while (next < count) {
            const last = pageBack(item.n, lo);
            if (last === null || last < next) break;
            let a = lo, b = item.n.nodeValue.length - 1;
            while (a < b) {
              const m = (a + b) >> 1, pg = pageFwd(item.n, m);
              if (pg !== null && pg >= next) b = m; else a = m + 1;
            }
            const pgA = pageFwd(item.n, a);
            const at = (item.start + a) / total;
            const top = pgA === null ? next : Math.min(count - 1, pgA);
            for (let k = next; k <= top; k++) starts[k] = at;
            next = top + 1;
            lo = a;
          }
        }
      }
    } catch (e) {}
    return { count: count, w: w, starts: starts, steady: stable >= need, parseError: !!document.querySelector('parsererror') };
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
        var result: [String: Any]?
        // A chapter that was split for an anchor is put back together first, so an old split never lingers. If that can't be
        // done it is loaded fresh. Otherwise it is only restyled in place, which keeps rotating and folding quick.
        if slot.section == section, slot.anchorKey != nil, (await run(slot, Self.unsplitJS) as? Bool) == true {
            slot.anchorKey = nil
            slot.marksVersion = -1
        }
        if slot.section != section || slot.anchorKey != nil {
            slot.section = nil
            let r = await load(section, into: slot)
            guard r.loaded else { return nil }        // nothing recorded: a failed load must never pass for a 1-page chapter
            slot.section = section
            result = r.result
        } else {
            result = await style(slot, section: section, quick: anchorKey(for: section) != nil)
        }
        // A measurement that failed (the page's script was interrupted) is never trusted: load the chapter again and
        // measure once more. Recording "1 page" here is what used to make the reader skip to the next chapter.
        if result?["count"] == nil, gen == generation {
            slot.section = nil
            let r = await load(section, into: slot)
            guard r.loaded else { return nil }
            slot.section = section
            result = r.result
        }
        guard gen == generation else { return nil }
        if result?["count"] != nil {
            record(section, result)
            if result?["quick"] == nil { verified.insert(section) }        // a quick reading is checked again right after (`confirmLength`)
        }
        else if counts[section] == nil { record(section, nil) }       // still unmeasurable: show it as one page rather than nothing
        slot.generation = gen
        return slot
    }

    /// Before the reader leaves a chapter, checks its length in the very web view showing it. Counts measured elsewhere
    /// (in the background, or remembered from last time) can then never cut a chapter short and skip pages.
    func confirmLength(of section: Int, force: Bool) async {
        guard section >= 0, section < sectionCount, force || !verified.contains(section) else { return }
        let gen = generation
        await serialized { [self] in
            guard gen == generation, force || !verified.contains(section) else { return }
            if let slot = slots.first(where: { $0.section == section && $0.generation == generation }) {
                let r = await withAnchorPage(slot, await measureAgreed(slot))
                guard gen == generation, let n = r?["count"] as? Int else { return }
                if n != counts[section] {              // photographed from a layout that hadn't settled: take them again
                    images.removeAllObjects()
                    linkRects = [:]
                    markRects = [:]
                }
                record(section, r)
                verified.insert(section)
            } else {
                _ = await prepare(section)        // lays it out in a reading web view, which measures it for real
            }
        }
    }

    /// Loads and styles a chapter in `slot`, falling back to plain HTML when the chapter isn't valid XHTML.
    /// Returns false when the chapter couldn't be loaded at all; otherwise the measurement (nil if the page's script failed).
    private func load(_ section: Int, into slot: Slot) async -> (loaded: Bool, result: [String: Any]?) {
        slot.anchorKey = nil
        slot.marksVersion = -1
        guard let url = chapterURL(section, html: false), await navigate(slot, url) else { return (false, nil) }
        var result = await style(slot, section: section)
        if (result?["parseError"] as? Bool) == true, let url = chapterURL(section, html: true), await navigate(slot, url) {
            result = await style(slot, section: section)
        }
        return (true, result)
    }

    private func record(_ section: Int, _ result: [String: Any]?, by who: String = "r") {
        let n = max(1, (result?["count"] as? Int) ?? 1)
        if Self.debugging { debugLog.append("\(who)\(section)=\(result?["count"].map { "\($0)" } ?? "nil")") }
        let st = Self.cleanStarts(result?["starts"] as? [Any], count: n)
        let changed = counts[section] != n || starts[section] != st
        counts[section] = n
        starts[section] = st
        if let ap = (result?["anchorPage"] as? NSNumber)?.intValue { anchorPages[section] = min(max(0, ap), n - 1) }
        if changed { scheduleSave(); onMeasured?() }
    }

    /// Page starts from the page, made strictly increasing; pages the page couldn't place get an even share.
    private static func cleanStarts(_ raw: [Any]?, count n: Int) -> [Double] {
        var out = [Double](repeating: 0, count: n)
        let vals: [Double?] = (0..<n).map { i in (raw != nil && i < raw!.count) ? (raw![i] as? NSNumber)?.doubleValue : nil }
        if n > 1, !vals.dropFirst().contains(where: { $0 != nil }) { return (0..<n).map { Double($0) / Double(n) } }
        for i in 1..<max(n, 1) {
            let v = vals[i] ?? out[i - 1]
            out[i] = max(v, out[i - 1] + 1e-7)
        }
        return out
    }

    // MARK: Remembered layouts

    /// One measured layout: a page size with a set of text settings.
    private struct SavedLayout: Codable { var sig: String; var counts: [Int: Int]; var starts: [Int: [Double]] }
    /// The last few layouts of this book, newest first, so turning or folding the phone back, or undoing a text size, finds
    /// its page numbers ready instead of measuring the whole book again. Nil until read from disk.
    private var layouts: [SavedLayout]?
    private static let keptLayouts = 6

    private var cacheURL: URL? {
        guard let id = cacheID, !id.isEmpty else { return nil }
        let dir = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("layouts", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let safe = id.unicodeScalars.map { CharacterSet.alphanumerics.contains($0) ? String($0) : "_" }.joined()
        return dir.appendingPathComponent(safe + ".json")
    }

    /// Everything that changes where pages break: the text settings and the page size.
    private func currentSig() -> String {
        let enc = JSONEncoder(); enc.outputFormatting = [.sortedKeys]
        var layoutOnly = prefs
        layoutOnly.look = .oled; layoutOnly.turn = nil      // colours and turn style don't move page breaks
        let p = (try? enc.encode(layoutOnly)).flatMap { String(data: $0, encoding: .utf8) } ?? ""
        return "v5|\(Int(size.width))x\(Int(size.height))|\(sectionCount)|\(p)"
    }

    private func loadCache() {
        cacheSig = currentSig()
        if layouts == nil {
            layouts = cacheURL.flatMap { try? Data(contentsOf: $0) }.flatMap { try? JSONDecoder().decode([SavedLayout].self, from: $0) } ?? []
        }
        guard let f = layouts?.first(where: { $0.sig == cacheSig }) else { return }
        for (i, n) in f.counts { if let st = f.starts[i], st.count == n { counts[i] = n; starts[i] = st } }
        if let a = anchor { counts[a.section] = nil; starts[a.section] = nil }      // split for the anchor: measured live
        if Self.debugging { debugLog.append("cache:" + counts.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: ",")) }
    }

    private func scheduleSave() {
        saveTask?.cancel()
        saveTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            if !Task.isCancelled { self?.saveCache() }
        }
    }

    /// A save still waiting its second is done now (the layout is about to be replaced).
    private func finishSave() {
        guard let t = saveTask else { return }
        t.cancel()
        saveCache()
    }

    private func saveCache() {
        saveTask = nil
        guard let url = cacheURL else { return }
        let old = layouts?.first { $0.sig == cacheSig }
        var f = SavedLayout(sig: cacheSig, counts: counts, starts: starts)
        if let s = anchor?.section { f.counts[s] = old?.counts[s]; f.starts[s] = old?.starts[s] }     // the split chapter isn't the book's own layout
        let list = [f] + (layouts ?? []).filter { $0.sig != cacheSig }.prefix(Self.keptLayouts - 1)
        layouts = list
        Self.saveQueue.async { if let d = try? JSONEncoder().encode(list) { try? d.write(to: url, options: .atomic) } }
    }
    private static let saveQueue = DispatchQueue(label: "elibrary.layouts", qos: .utility)

    /// True once every chapter has a measured page count, so page numbers are exact rather than estimates.
    var fullyMeasured: Bool { counts.count >= sectionCount }

    /// Measures every chapter in the background so page numbers and the total are exact, not estimates. Chapters
    /// before `from` go first (they decide the current page's number), then the rest. Runs in its own web view and
    /// only while nothing else is waiting, so it never slows a page turn.
    func measureAll(from current: Int = 0) {
        guard measureTask == nil, !fullyMeasured else { return }
        let gen = generation
        let order = Array((0..<min(current, sectionCount)).reversed()) + Array(min(current, sectionCount)..<sectionCount)
        measureTask = Task { [weak self] in
            for s in order {
                guard let self, !Task.isCancelled, gen == self.generation else { return }
                if self.counts[s] != nil { continue }
                while self.queued > 0 {
                    try? await Task.sleep(nanoseconds: 60_000_000)
                    if Task.isCancelled || gen != self.generation { return }
                }
                let slot = self.measurer ?? { let m = self.makeSlot(); self.measurer = m; return m }()
                slot.section = nil
                let r = await self.load(s, into: slot)
                guard gen == self.generation, !Task.isCancelled else { return }
                if self.counts[s] == nil {
                    if r.loaded, r.result?["count"] != nil { self.record(s, r.result, by: "m") }
                }
            }
        }
    }

    /// What has been laid out so far, for page numbering.
    func layoutSnapshot() -> (counts: [Int: Int], starts: [Int: [Double]]) { (counts, starts) }

    /// Applies the settings to a loaded chapter, splits it at the anchor if there is one, and measures it.
    /// `quick`: the chapter was already laid out here, so one settled reading is enough to show the page.
    private func style(_ slot: Slot, section: Int, quick: Bool = false) async -> [String: Any]? {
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
        guard let key = anchorKey(for: section) else { return await measureAgreed(slot) }
        // Kindle-style anchoring: start a page exactly at the anchored word, so it stays the first word on screen.
        let split = await run(slot, Self.anchorJS, ["frac": key]) as? Bool
        if split != false { slot.anchorKey = key }          // unsure (nil) counts as split, so it is undone or reloaded later
        guard split == true else { return await measureAgreed(slot) }
        slot.marksVersion = -1                               // the split moved text the highlights were painted on
        // With two columns per screen the word may land in the right-hand column: push it to the next screen.
        let two = EPUBStyle.columns(for: prefs, width: size.width) == 2
        if two { _ = await run(slot, Self.anchorColumnJS) }
        var r = await measure(slot, quick: quick)
        if two, (await run(slot, Self.anchorColumnJS) as? Bool) == true { r = await measure(slot, quick: quick) }
        return await withAnchorPage(slot, r)
    }

    /// Adds the page the anchored word is on to a measurement.
    private func withAnchorPage(_ slot: Slot, _ r: [String: Any]?) async -> [String: Any]? {
        guard var res = r, slot.anchorKey != nil, let page = (await run(slot, Self.anchorPageJS) as? NSNumber)?.intValue else { return r }
        res["anchorPage"] = page
        return res
    }

    /// Finds the character `frac` of the way through the chapter's text (counted exactly like `measureJS`), steps back
    /// to the start of its word, and makes that word begin a new column: the paragraph is split in two there and the
    /// second half gets a forced column break. The page before it simply ends a little early (as Kindle does).
    private static let anchorJS = """
    document.body.style.transform = 'none';
    const nodes = []; let total = 0;
    const walker = document.createTreeWalker(document.body, NodeFilter.SHOW_TEXT);
    for (let n = walker.nextNode(); n; n = walker.nextNode()) {
      const tag = n.parentElement ? n.parentElement.tagName : '';
      if (tag === 'SCRIPT' || tag === 'STYLE' || !n.nodeValue.trim()) continue;
      nodes.push({ n: n, start: total }); total += n.nodeValue.length;
    }
    if (!total || frac <= 0) return false;
    const target = Math.min(total - 1, Math.round(frac * total));
    let node = null, off = 0;
    for (const it of nodes) { if (target < it.start + it.n.nodeValue.length) { node = it.n; off = target - it.start; break; } }
    if (!node) return false;
    const t = node.nodeValue;
    while (off > 0 && !/\\s/.test(t[off - 1])) off--;
    while (off < t.length && /\\s/.test(t[off])) off++;
    if (off >= t.length) return false;
    // Never leave a scrap of nothing but spaces behind: it would drop out of the text count and shift every later position.
    if (!t.slice(0, off).trim()) off = 0;
    const inline = e => { const d = getComputedStyle(e).display || ''; return d.startsWith('inline') || d === 'contents'; };
    let block = node.parentElement;
    while (block && block !== document.body && inline(block)) block = block.parentElement;
    if (!block) return false;
    const pre = document.createRange();
    pre.setStart(block, 0); pre.setEnd(node, off);
    let mark = block;
    const keep = block === document.body ? null : block.cloneNode(true);      // for `unsplitJS`
    if (block === document.body || pre.toString().trim().length > 0) {
      const r = document.createRange();
      r.setStart(node, off); r.setEnd(block, block.childNodes.length);
      const frag = r.extractContents();
      const c = block === document.body ? document.createElement('div') : block.cloneNode(false);
      if (c.removeAttribute) c.removeAttribute('id');
      c.appendChild(frag);
      if (block === document.body) block.appendChild(c); else block.after(c);
      if (block !== document.body) {
        for (const k of ['margin-bottom', 'padding-bottom', 'border-bottom-width']) block.style.setProperty(k, '0', 'important');
        for (const k of ['text-indent', 'margin-top', 'padding-top', 'border-top-width']) c.style.setProperty(k, '0', 'important');
        if (c.tagName === 'LI') c.style.setProperty('list-style-type', 'none', 'important');
      }
      c.setAttribute('data-eb-cont', '');
      mark = c;
      if (!document.getElementById('eb-cont-style')) {
        const st = document.createElement('style'); st.id = 'eb-cont-style';
        st.textContent = '[data-eb-cont]::first-letter{font-size:inherit!important;float:none!important;line-height:inherit!important;margin:0!important;padding:0!important;}';
        (document.head || document.documentElement).appendChild(st);
      }
    }
    mark.setAttribute('data-eb-anchor', '');
    mark.style.setProperty('-webkit-column-break-before', 'always', 'important');
    mark.style.setProperty('break-before', 'column', 'important');
    window.__ebUndo = keep ? { keep: keep, block: block, cont: mark === block ? null : mark } : null;
    return true;
    """

    /// Undoes `anchorJS` by putting the untouched copy of the paragraph back. False when it can't (then the chapter is reloaded).
    private static let unsplitJS = """
    const u = window.__ebUndo;
    window.__ebUndo = null;
    if (!u || !u.block.isConnected || (u.cont && !u.cont.isConnected)) return false;
    const pad = document.getElementById('eb-pad');
    if (pad) pad.remove();
    if (u.cont) u.cont.remove();
    u.block.replaceWith(u.keep);
    return true;
    """

    /// True if the anchor sat in the right-hand column of a two-column screen and was moved to the left one, by adding an
    /// empty column before it (or taking away one added earlier).
    private static let anchorColumnJS = """
    document.body.style.transform = 'none';
    const a = document.querySelector('[data-eb-anchor]');
    const r = a && a.getClientRects()[0];
    if (!r) return false;
    const w = window.innerWidth, x = r.left - Math.floor((r.left + 1) / w) * w;
    if (x < w / 2) return false;
    const old = document.getElementById('eb-pad');
    if (old) { old.remove(); return true; }
    const pad = document.createElement('div');
    pad.id = 'eb-pad';
    pad.style.cssText = 'height:1px!important;margin:0!important;padding:0!important;-webkit-column-break-before:always!important;break-before:column!important;';
    a.before(pad);
    return true;
    """

    private static let anchorPageJS = """
    document.body.style.transform = 'none';
    const a = document.querySelector('[data-eb-anchor]');
    const r = a && a.getClientRects()[0];
    return r ? Math.floor((r.left + 1) / window.innerWidth) : null;
    """

    private func measure(_ slot: Slot, quick: Bool) async -> [String: Any]? {
        if quick, var r = await run(slot, Self.measureJS, ["quick": true, "screenW": Double(size.width)]) as? [String: Any],
           r["count"] is Int, (r["steady"] as? Bool) == true, (r["parseError"] as? Bool) != true,
           abs(((r["w"] as? NSNumber)?.doubleValue ?? 0) - Double(size.width)) <= 1.5 {
            r["quick"] = true
            return r
        }
        return await measureAgreed(slot)
    }

    /// Measures until two readings in a row agree, and only when the page is as wide as the screen. A reading taken
    /// while the web view was still settling (the cause of the same chapter counting 7 pages one time and 14 the next)
    /// can then never be recorded. Returns nil when no stable reading came, which callers treat as "not measured".
    private func measureAgreed(_ slot: Slot) async -> [String: Any]? {
        var previous: [String: Any]?, loose: [String: Any]?, looseAgreed: [String: Any]?
        for _ in 0..<5 {
            guard let r = await run(slot, Self.measureJS, ["quick": false, "screenW": Double(size.width)]) as? [String: Any], let n = r["count"] as? Int else { return nil }
            let wide = (r["w"] as? NSNumber)?.doubleValue ?? 0
            if abs(wide - Double(size.width)) <= 1.5 {
                if let p = previous, (p["count"] as? Int) == n, (p["parseError"] as? Bool) == (r["parseError"] as? Bool) { return r }
                previous = r
            } else {
                previous = nil
                if let l = loose, (l["count"] as? Int) == n { looseAgreed = r }
                loose = r
            }
            try? await Task.sleep(nanoseconds: 60_000_000)
        }
        return previous ?? looseAgreed        // a page that is never exactly screen-wide still gets its (agreed) count
    }

    /// Scrolls the web view to `page`, photographs it, and notes where its links are.
    private func snapshot(_ slot: Slot, page: Int, key: String) async -> UIImage? {
        let sec = slot.section ?? -1
        if slot.marksVersion != marksVersion {
            let mark = searchMark.flatMap { $0.section == sec ? (start: $0.start, end: $0.end) : nil }
            _ = await run(slot, EPUBStyle.marksJS, ["marks": EPUBStyle.marks(highlightsBySection[sec] ?? [], search: mark)])
            slot.marksVersion = marksVersion
        }
        let hl: [[String: Any]] = (highlightsBySection[sec] ?? []).map { ["id": $0.id, "s": $0.start, "e": $0.end] }
        let found = await run(slot, EPUBStyle.textJS + """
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
        const marks = [];
        if (hl.length) {
          const T = __ebText();
          for (const h of hl) for (const r of __ebRects(h.s, h.e, T)) marks.push({ x: r.x, y: r.y, w: r.w, h: r.h, id: h.id });
        }
        return { links: out, marks: marks };
        """, ["page": page, "hl": hl]) as? [String: Any]
        markRects[key] = (found?["marks"] as? [[String: Any]] ?? []).compactMap { d in
            guard let r = Self.rect(d), let id = d["id"] as? String else { return nil }
            return MarkRect(rect: r, id: id)
        }
        linkRects[key] = (found?["links"] as? [[String: Any]] ?? []).compactMap { d in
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

    private static func rect(_ d: [String: Any]) -> CGRect? {
        guard let x = (d["x"] as? NSNumber)?.doubleValue, let y = (d["y"] as? NSNumber)?.doubleValue,
              let w = (d["w"] as? NSNumber)?.doubleValue, let h = (d["h"] as? NSNumber)?.doubleValue else { return nil }
        return CGRect(x: x, y: y, width: w, height: h)
    }

    // MARK: Highlights and exact places

    var supportsSelection: Bool { true }

    private func href(of section: Int) -> String { PositionIndex.base(index.readingOrder[section].href) }

    /// Repaints highlights: every page photo is dropped, and each page paints the new set before its next photo.
    private func marksChanged() {
        marksVersion += 1
        images.removeAllObjects()
    }

    func setHighlights(_ list: [BookHighlight]) {
        var by: [Int: [BookHighlight]] = [:]
        for h in list { if let s = index.section(ofHref: h.href) { by[s, default: []].append(h) } }
        guard by != highlightsBySection else { return }
        highlightsBySection = by
        marksChanged()
    }

    func clearSearchMark() {
        guard searchMark != nil else { return }
        searchMark = nil
        marksChanged()
    }

    func highlight(at point: CGPoint, on a: PageAddress) -> String? {
        markRects[key(a)]?.first { $0.rect.insetBy(dx: -4, dy: -4).contains(point) }?.id
    }

    private static let selectJS = EPUBStyle.textJS + """
    document.body.style.transform = 'translateX(' + (-page * window.innerWidth) + 'px)';
    await new Promise(r => requestAnimationFrame(r));
    const T = __ebText();
    const at = (x, y, dir) => { const r = __ebCaret(x, y, dir); return r ? __ebIndexOf(r.startContainer, r.startOffset, T) : null; };
    let a = at(x1, y1, 1);
    if (a === null) return null;
    let b = x2 >= 0 ? at(x2, y2, -1) : a;
    if (b === null) b = a;
    const a0 = a;
    if (b < a) { const t = a; a = b; b = t; }
    const full = T.nodes.map(i => i.n.nodeValue).join('');
    const isW = c => /[\\p{L}\\p{N}'’-]/u.test(c);
    const tidy = () => {
      while (a > 0 && isW(full[a - 1])) a--;
      while (b < full.length && isW(full[b])) b++;
      while (a < b && /\\s/.test(full[a])) a++;
      while (b > a && /\\s/.test(full[b - 1])) b--;
    };
    tidy();
    if (b <= a) { a = a0; while (a < full.length && !isW(full[a])) a++; b = a; tidy(); }          // nothing but space between the two points: just the word pressed
    if (b <= a) return null;
    return { s: a, e: b, text: full.slice(a, b), total: T.total, rects: __ebRects(a, b, T) };
    """

    func select(on a: PageAddress, from: CGPoint, to: CGPoint?) async -> TextSelection? {
        let gen = generation
        return await serialized { [self] in
            guard gen == generation, let slot = await prepare(a.section) else { return nil }
            let page = min(a.page, (counts[a.section] ?? 1) - 1)
            guard let r = await run(slot, Self.selectJS, ["page": page, "x1": Double(from.x), "y1": Double(from.y),
                                                          "x2": Double(to?.x ?? -1), "y2": Double(to?.y ?? -1)]) as? [String: Any],
                  let s = (r["s"] as? NSNumber)?.intValue, let e = (r["e"] as? NSNumber)?.intValue,
                  let text = r["text"] as? String else { return nil }
            let total = max(1, (r["total"] as? NSNumber)?.intValue ?? 1)
            let rects = (r["rects"] as? [[String: Any]] ?? []).compactMap(Self.rect)
            return TextSelection(href: href(of: a.section), start: s, end: e, text: text,
                                 progression: Double(s) / Double(total), rects: rects)
        }
    }

    /// The page a character sits on, read off the laid-out chapter.
    private static let pageOfOffsetJS = EPUBStyle.textJS + """
    document.body.style.transform = 'none';
    const T = __ebText();
    const r = __ebRange(off, Math.min(off + 1, T.total), T);
    const rc = r && r.getClientRects()[0];
    return rc ? Math.floor((rc.left + 1) / window.innerWidth) : null;
    """

    func address(forTextOffset offset: Int, href: String) async -> PageAddress? {
        guard let s = index.section(ofHref: href) else { return nil }
        let n = await pageCount(in: s)
        let gen = generation
        let page: Int? = await serialized { [self] in
            guard gen == generation, let slot = await prepare(s) else { return nil }
            return (await run(slot, Self.pageOfOffsetJS, ["off": offset]) as? NSNumber)?.intValue
        }
        guard let page else { return nil }
        return PageAddress(section: s, page: max(0, min(n - 1, page)))
    }

    /// Finds every match in the chapter's text (ignoring case and accents) and takes the one nearest `frac`.
    private static let findJS = EPUBStyle.textJS + """
    document.body.style.transform = 'none';
    const T = __ebText();
    // One character in, one out, so positions in the folded text are positions in the real text.
    const fold = t => t.split('').map(c => c.normalize('NFD').toLowerCase()[0] || c).join('');
    const full = fold(T.nodes.map(i => i.n.nodeValue).join(''));
    const want = fold(q);
    if (!want) return null;
    const target = frac * T.total;
    let best = -1;
    for (let i = full.indexOf(want); i >= 0; i = full.indexOf(want, i + 1)) {
      if (best < 0 || Math.abs(i - target) < Math.abs(best - target)) best = i;
      if (i > target && best >= 0) break;
    }
    if (best < 0) return null;
    const r = __ebRange(best, Math.min(best + 1, T.total), T);
    const rc = r && r.getClientRects()[0];
    return rc ? { s: best, e: best + want.length, page: Math.floor((rc.left + 1) / window.innerWidth) } : null;
    """

    func address(forSearch query: String, near: Locator) async -> PageAddress? {
        guard let s = index.section(ofHref: near.href.string) else { return nil }
        let n = await pageCount(in: s)
        let gen = generation
        let frac = index.progression(of: near)
        let found: (page: Int, start: Int, end: Int)? = await serialized { [self] in
            guard gen == generation, let slot = await prepare(s),
                  let r = await run(slot, Self.findJS, ["q": query, "frac": frac]) as? [String: Any],
                  let p = (r["page"] as? NSNumber)?.intValue, let a = (r["s"] as? NSNumber)?.intValue,
                  let b = (r["e"] as? NSNumber)?.intValue else { return nil }
            return (p, a, b)
        }
        guard let found else { return nil }
        searchMark = (s, found.start, found.end)
        marksChanged()
        return PageAddress(section: s, page: max(0, min(n - 1, found.page)))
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

    private static let wordJS = EPUBStyle.textJS + """
    document.body.style.transform = 'translateX(' + (-page * window.innerWidth) + 'px)';
    await new Promise(r => requestAnimationFrame(() => requestAnimationFrame(r)));
    const r = __ebCaret(x, y, 1);
    if (!r || !r.startContainer || r.startContainer.nodeType !== 3) return '';
    const t = r.startContainer.textContent;
    const isW = c => /[\\p{L}\\p{N}'’-]/u.test(c);
    let s = r.startOffset, e = r.startOffset;
    while (s > 0 && isW(t[s - 1])) s--;
    while (e < t.length && isW(t[e])) e++;
    return t.slice(s, e).replace(/^['’-]+|['’-]+$/g, '');
    """

    // MARK: Word positions (for the resize morph)

    func wordBoxes(on a: PageAddress) async -> [WordBox] {
        let gen = generation
        return await serialized { [self] in
            guard gen == generation, let slot = await prepare(a.section) else { return [] }
            let page = min(a.page, (counts[a.section] ?? 1) - 1)
            let raw = await run(slot, Self.wordsJS, ["page": page]) as? [[Any]] ?? []
            return raw.compactMap { r -> WordBox? in
                guard r.count == 5, let s = (r[0] as? NSNumber)?.intValue,
                      let x = (r[1] as? NSNumber)?.doubleValue, let y = (r[2] as? NSNumber)?.doubleValue,
                      let w = (r[3] as? NSNumber)?.doubleValue, let h = (r[4] as? NSNumber)?.doubleValue else { return nil }
                return WordBox(section: a.section, start: s, rect: CGRect(x: x, y: y, width: w, height: h))
            }
        }
    }

    /// Every word on the shown page: [text offset, x, y, width, height]. Chapters can be long, so a paragraph that
    /// lies wholly off the page is skipped before its words are measured.
    private static let wordsJS = EPUBStyle.textJS + """
    document.body.style.transform = 'translateX(' + (-page * window.innerWidth) + 'px)';
    const W = window.innerWidth, H = window.innerHeight;
    const T = __ebText();
    const out = [];
    const re = /\\S+/g;
    for (const it of T.nodes) {
      const n = it.n, t = n.nodeValue;
      const nr = document.createRange(); nr.selectNodeContents(n);
      const b = nr.getBoundingClientRect();
      if (b.right < 0 || b.left > W || b.bottom < 0 || b.top > H) continue;
      re.lastIndex = 0;
      let m;
      while ((m = re.exec(t))) {
        const r = document.createRange();
        r.setStart(n, m.index); r.setEnd(n, m.index + m[0].length);
        // A word can come in several boxes on one line (its first letter is styled apart); one broken by a hyphen keeps its start.
        let l = 1e9, rt = -1e9, top = null, bot = 0;
        for (const q of r.getClientRects()) {
          if (q.width < 0.5) continue;
          if (top === null) { top = q.top; bot = q.bottom; } else if (Math.abs(q.top - top) > 3) break;
          l = Math.min(l, q.left); rt = Math.max(rt, q.right);
        }
        if (top === null || rt <= 0 || l >= W || bot <= 0 || top >= H) continue;
        out.push([it.start + m.index, l, top, rt - l, bot - top]);
        if (out.length >= 900) return out;
      }
    }
    return out;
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
        if let a = anchor, a.section == s, abs(a.progression - p) < 1e-9, let ap = anchorPages[s] {
            return PageAddress(section: s, page: min(ap, n - 1))       // the page that now starts with the anchored word
        }
        if let st = starts[s], st.count == n {
            // The last page that starts at or before the saved spot in the text.
            var page = 0
            for i in 0..<n where st[i] <= p + 1e-6 { page = i }
            return PageAddress(section: s, page: page)
        }
        return PageAddress(section: s, page: max(0, min(n - 1, Int((p * Double(n) + 1e-6).rounded(.down)))))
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
        let p = starts[a.section].flatMap { a.page < $0.count ? $0[a.page] : nil } ?? Double(a.page) / Double(n)
        return index.locator(section: a.section, progression: p)
    }
}
