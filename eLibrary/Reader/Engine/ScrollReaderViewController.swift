import UIKit
import WebKit
import ReadiumShared

/// Continuous scrolling: one chapter at a time in a normal, scrolling web view (so text selection and links just work).
/// Pull a little past the end of a chapter to continue into the next one, or past the top to go back.
@MainActor
final class ScrollReaderViewController: ReaderSurfaceViewController, WKNavigationDelegate, UIScrollViewDelegate {
    override var swipeDownZone: CGFloat { 0.22 }
    private let publication: Publication
    private let index: PositionIndex
    private let fonts: [FontFile]
    private let handler: EBSchemeHandler
    private var prefs: ReaderPrefs
    private var web: WKWebView!

    private var section = 0
    private var pending: (section: Int, progression: Double, fragment: String?)?
    private var navigation: CheckedContinuation<Bool, Never>?
    private var loading = false
    private var reportTask: Task<Void, Never>?
    private let haptic = UIImpactFeedbackGenerator(style: .light)

    init(publication: Publication, index: PositionIndex, fonts: [FontFile], prefs: ReaderPrefs, start: Locator?) {
        self.publication = publication
        self.index = index
        self.fonts = fonts
        self.prefs = prefs
        handler = EBSchemeHandler(publication: publication)
        handler.fontFiles = Dictionary(fonts.map { ($0.route, $0.url) }, uniquingKeysWith: { a, _ in a })
        super.init(nibName: nil, bundle: nil)
        let s = start.flatMap { index.section(ofHref: $0.href.string) } ?? 0
        pending = (s, start.map { index.progression(of: $0) } ?? 0, nil)
    }
    required init?(coder: NSCoder) { fatalError() }

    override func viewDidLoad() {
        super.viewDidLoad()
        let cfg = WKWebViewConfiguration()
        cfg.setURLSchemeHandler(handler, forURLScheme: "eb")
        cfg.defaultWebpagePreferences.allowsContentJavaScript = false
        web = WKWebView(frame: view.bounds, configuration: cfg)
        web.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        web.navigationDelegate = self
        web.scrollView.delegate = self
        web.scrollView.contentInsetAdjustmentBehavior = .never
        web.scrollView.alwaysBounceVertical = true
        web.isOpaque = false
        view.addSubview(web)
        view.backgroundColor = prefs.look.bg
        web.scrollView.backgroundColor = prefs.look.bg
        let tap = UITapGestureRecognizer(target: self, action: #selector(tapped(_:)))
        tap.delegate = self
        view.addGestureRecognizer(tap)
        installCommonGestures()
        if let b = brightnessGesture { web.scrollView.panGestureRecognizer.require(toFail: b) }
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        if let p = pending { pending = nil; Task { await open(p.section, progression: p.progression, fragment: p.fragment) } }
    }

    // MARK: Loading

    private func open(_ s: Int, progression: Double, fragment: String?) async {
        guard s >= 0, s < index.readingOrder.count, !loading else { return }
        loading = true; defer { loading = false }
        let href = PositionIndex.base(index.readingOrder[s].href).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard let url = URL(string: "eb://book/" + href) else { return }
        section = s
        _ = await navigate(url)
        await restyle()
        await scroll(to: progression, fragment: fragment)
        report()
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

    private func run(_ js: String, _ args: [String: Any] = [:]) async -> Any? {
        try? await web.callAsyncJavaScript(js, arguments: args, in: nil, contentWorld: .defaultClient)
    }

    private func restyle() async {
        let css = EPUBStyle.css(prefs: prefs, size: view.bounds.size, fonts: fonts, scrolling: true)
        _ = await run("""
        const d = document, h = d.head || d.documentElement;
        let m = d.querySelector('meta[name=viewport]');
        if (!m) { m = d.createElement('meta'); m.name = 'viewport'; h.appendChild(m); }
        m.content = 'width=device-width, initial-scale=1, maximum-scale=1, user-scalable=no';
        let s = d.getElementById('eb-style');
        if (!s) { s = d.createElement('style'); s.id = 'eb-style'; h.appendChild(s); }
        s.textContent = css;
        await document.fonts.ready;
        await Promise.all(Array.from(document.images).map(i => i.decode ? i.decode().catch(() => {}) : null));
        await new Promise(r => requestAnimationFrame(() => requestAnimationFrame(r)));
        """, ["css": css])
    }

    private func scroll(to progression: Double, fragment: String?) async {
        if let fragment {
            _ = await run("""
            const el = document.getElementById(id) || document.getElementsByName(id)[0];
            if (el) el.scrollIntoView({ block: 'start' });
            """, ["id": fragment.removingPercentEncoding ?? fragment])
        } else {
            _ = await run("""
            const el = document.scrollingElement || document.documentElement;
            window.scrollTo(0, p * Math.max(0, el.scrollHeight - window.innerHeight));
            """, ["p": progression])
        }
    }

    // MARK: Going places

    override func go(to locator: Locator) async {
        guard let s = index.section(ofHref: locator.href.string) else { return }
        await open(s, progression: index.progression(of: locator), fragment: nil)
    }

    override func go(to link: ReadiumShared.Link) async {
        guard let s = index.section(ofHref: link.href) else { return }
        await open(s, progression: 0, fragment: PositionIndex.fragment(link.href))
    }

    override func apply(_ newPrefs: ReaderPrefs) {
        prefs = newPrefs
        view.backgroundColor = prefs.look.bg
        web.scrollView.backgroundColor = prefs.look.bg
        let p = progression()
        Task { await restyle(); await scroll(to: p, fragment: nil) }
    }

    // MARK: Position

    private func progression() -> Double {
        let sv = web.scrollView
        let range = sv.contentSize.height - sv.bounds.height
        return range > 1 ? min(1, max(0, Double(sv.contentOffset.y / range))) : 0
    }

    private func report() {
        guard let l = index.locator(section: section, progression: progression()) else { return }
        delegate?.surface(self, didSettleOn: l)
    }

    func scrollViewDidScroll(_ scrollView: UIScrollView) {
        reportTask?.cancel()
        reportTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 250_000_000)
            if !Task.isCancelled { self?.report() }
        }
    }

    /// Pulling past the end (or the start) of a chapter moves to the neighbouring chapter.
    func scrollViewWillEndDragging(_ sv: UIScrollView, withVelocity v: CGPoint, targetContentOffset: UnsafeMutablePointer<CGPoint>) {
        let maxY = sv.contentSize.height - sv.bounds.height
        if sv.contentOffset.y > maxY + 36, section + 1 < index.readingOrder.count {
            haptic.impactOccurred()
            Task { await open(section + 1, progression: 0, fragment: nil) }
        } else if sv.contentOffset.y < -36, section > 0 {
            haptic.impactOccurred()
            Task { await open(section - 1, progression: 1, fragment: nil) }
        }
    }

    // MARK: Links and taps

    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction, decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        guard action.navigationType == .linkActivated, let url = action.request.url else { decisionHandler(.allow); return }
        decisionHandler(.cancel)
        let href = url.absoluteString
        let prefix = "eb://book/"
        if href.hasPrefix(prefix) {
            let path = String(href.dropFirst(prefix.count))
            guard index.section(ofHref: path) != nil else { return }
            follow(.inside(ReadiumShared.Link(href: path)))
        } else if ["http", "https", "mailto"].contains(url.scheme ?? "") {
            follow(.outside(url))
        }
    }

    override func gestureRecognizer(_ a: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith b: UIGestureRecognizer) -> Bool {
        a is UITapGestureRecognizer
    }

    @objc private func tapped(_ g: UITapGestureRecognizer) {
        let p = g.location(in: web)
        Task {
            let onLink = await run("return !!document.elementFromPoint(x, y)?.closest('a[href]');", ["x": p.x, "y": p.y]) as? Bool
            if onLink != true { delegate?.surfaceDidTapCenter(self) }
        }
    }
}
