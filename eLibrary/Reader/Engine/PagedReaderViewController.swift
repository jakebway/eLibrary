import UIKit
import ReadiumShared

/// One page on screen. It shows a finished picture of the page straight away if it has one.
final class PageImageViewController: UIViewController {
    let address: PageAddress
    private let source: PageSource
    private let imageView = UIImageView()
    private let spinner = UIActivityIndicatorView(style: .medium)

    init(address: PageAddress, source: PageSource, background: UIColor) {
        self.address = address
        self.source = source
        super.init(nibName: nil, bundle: nil)
        view.backgroundColor = background
    }
    required init?(coder: NSCoder) { fatalError() }

    override func viewDidLoad() {
        super.viewDidLoad()
        imageView.frame = view.bounds
        imageView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        imageView.contentMode = .topLeft        // drawn 1:1 at its own size: never stretched by a fraction of a point, so text stays sharp
        view.addSubview(imageView)
        if let img = source.cachedImage(address) { imageView.image = img; return }
        spinner.color = .gray
        spinner.center = CGPoint(x: view.bounds.midX, y: view.bounds.midY)
        spinner.autoresizingMask = [.flexibleLeftMargin, .flexibleRightMargin, .flexibleTopMargin, .flexibleBottomMargin]
        spinner.hidesWhenStopped = true
        view.addSubview(spinner)
        Task { [weak self] in
            // Most pages arrive in a blink; only show the spinner if this one is genuinely slow, so it never flashes.
            try? await Task.sleep(nanoseconds: 250_000_000)
            guard let self, self.imageView.image == nil else { return }
            self.spinner.startAnimating()
        }
        Task { [weak self] in
            guard let self else { return }
            // A render can be dropped when the layout changes underneath it, so ask again a few times.
            var img = await source.render(address)
            var tries = 0
            while img == nil, tries < 4 {
                tries += 1
                try? await Task.sleep(nanoseconds: 400_000_000)
                img = await source.render(address)
            }
            spinner.stopAnimating()
            imageView.alpha = 0
            imageView.image = img
            UIView.animate(withDuration: 0.12) { self.imageView.alpha = 1 }
        }
    }
}

/// The reading surface. Pages are pictures inside a `UIPageViewController`, so turning is Apple's own page curl
/// (or a slide), dragged by finger, and works the same for EPUB, PDF and comics.
///
/// Turn styles follow Apple Books: Page curl, Slide, Fade (a quick cross-fade) and, elsewhere, Scroll.
///
/// Gestures follow Apple Books, Kindle and Kobo:
/// - tap a link to follow it; tap the right quarter: next page; the left quarter: previous page; the middle: show or hide the menus
/// - drag a page to curl it
/// - pinch to change the text size
/// - swipe up or down along the left edge for brightness
@MainActor
final class PagedReaderViewController: ReaderSurfaceViewController, UIPageViewControllerDataSource, UIPageViewControllerDelegate {
    private let source: PageSource
    private var prefs: ReaderPrefs
    private var pageVC: UIPageViewController?
    private var current: PageAddress?
    private var lastLocator: Locator?
    private var configuredSize: CGSize = .zero
    private var configuredPrefs: ReaderPrefs?
    private var layoutTask: Task<Void, Never>?
    private var busyTurning = false
    /// Taps that arrived while a page was still turning (+ forward, - back). They run straight after, like Apple Books,
    /// instead of being dropped, so tapping quickly through pages never feels ignored.
    private var pendingTurns = 0
    private var swipes: [UISwipeGestureRecognizer] = []
    private var prefetchTask: Task<Void, Never>?

    init(source: PageSource, prefs: ReaderPrefs, start: Locator?) {
        self.source = source
        self.prefs = prefs
        lastLocator = start
        super.init(nibName: nil, bundle: nil)
    }
    required init?(coder: NSCoder) { fatalError() }

    private let shield = UIView()

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = prefs.look.bg
        source.attach(to: view)
        // The hidden web views live behind the pages and show their chapter from its first page. This shield sits above
        // them (they are always inserted underneath), so the first page of a chapter never flashes while a book opens.
        shield.backgroundColor = prefs.look.bg
        shield.frame = view.bounds
        shield.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        shield.isUserInteractionEnabled = false
        view.addSubview(shield)
        view.addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(tapped(_:))))
        let press = UILongPressGestureRecognizer(target: self, action: #selector(pressed(_:)))
        press.minimumPressDuration = 0.45
        view.addGestureRecognizer(press)
        // Fade mode has no drag to follow, so a flick turns the page instead.
        for dir in [UISwipeGestureRecognizer.Direction.left, .right] {
            let sw = UISwipeGestureRecognizer(target: self, action: #selector(swiped(_:)))
            sw.direction = dir
            sw.isEnabled = false
            view.addGestureRecognizer(sw)
            swipes.append(sw)
        }
        installCommonGestures()
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        let size = view.bounds.size
        // The hidden web views only draw once they are inside a window, so wait until the reader is on screen.
        guard view.window != nil, size.width > 0, size.height > 0, size != configuredSize || configuredPrefs != prefs else { return }
        // Only the turn style changed: swap the page controller in place, nothing needs laying out again.
        if size == configuredSize, var old = configuredPrefs, let a = current, pageVC != nil {
            old.turn = prefs.turn
            if old == prefs {
                configuredPrefs = prefs
                rebuildPageController()
                pageVC?.setViewControllers([makePage(a)], direction: .forward, animated: false)
                return
            }
        }
        configuredSize = size
        configuredPrefs = prefs
        relayout()
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        viewDidLayoutSubviews()
    }

    // MARK: Settings

    override func apply(_ newPrefs: ReaderPrefs) {
        prefs = newPrefs
        view.backgroundColor = prefs.look.bg
        shield.backgroundColor = prefs.look.bg
        if isViewLoaded { viewDidLayoutSubviews() }
    }

    /// Lays the book out again for the current size and settings and returns to the same place.
    private func relayout() {
        layoutTask?.cancel()
        let place = lastLocator
        layoutTask = Task { [weak self] in
            guard let self else { return }
            source.setAnchor(place)          // the first word on screen stays the first word, e.g. when the phone unfolds or folds
            source.configure(prefs: prefs, size: configuredSize)
            let start: PageAddress
            if let place, let a = await source.address(for: place) { start = a } else { start = PageAddress(section: 0, page: 0) }
            // Lay out and draw the page first; the old page stays on screen until the new one is ready.
            _ = await source.pageCount(in: start.section)
            _ = await source.render(start)
            guard !Task.isCancelled else { return }
            rebuildPageController()
            await show(start)
            releasePinch()
        }
    }

    private func rebuildPageController() {
        if let old = pageVC {
            old.willMove(toParent: nil); old.view.removeFromSuperview(); old.removeFromParent()
        }
        let curl = prefs.pageTurn == .curl
        let fade = prefs.pageTurn == .fade
        let vc = UIPageViewController(transitionStyle: curl ? .pageCurl : .scroll, navigationOrientation: .horizontal,
                                      options: [.interPageSpacing: 0])
        vc.isDoubleSided = false
        vc.dataSource = fade ? nil : self          // no data source: nothing to drag, pages change by fading
        for sw in swipes { sw.isEnabled = fade }
        vc.delegate = self
        addChild(vc)
        vc.view.frame = view.bounds
        vc.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        view.addSubview(vc.view)
        vc.didMove(toParent: self)
        // Taps are handled by this class (so the middle shows the menus); the page controller keeps only its drag.
        for g in vc.gestureRecognizers where g is UITapGestureRecognizer { g.isEnabled = false }
        pageVC = vc
    }

    // MARK: Going places

    override func go(to locator: Locator) async {
        prefetchTask?.cancel(); source.cancelSpeculative()
        guard let a = await source.address(for: locator) else { return }
        await show(a)
    }

    override func go(to link: ReadiumShared.Link) async {
        prefetchTask?.cancel(); source.cancelSpeculative()      // the person's request goes first
        guard let a = await source.address(for: link) else { return }
        await show(a)
    }

    private func makePage(_ a: PageAddress) -> PageImageViewController {
        PageImageViewController(address: a, source: source, background: prefs.look.bg)
    }

    private func show(_ a: PageAddress) async {
        _ = await source.pageCount(in: a.section)
        _ = await source.render(a)
        guard let pageVC else { return }
        pageVC.setViewControllers([makePage(a)], direction: .forward, animated: false)
        settle(on: a)
    }

    private func settle(on a: PageAddress) {
        current = a
        busyTurning = false
        defer { runPendingTurn() }
        if let l = source.locator(for: a) {
            lastLocator = l
            delegate?.surface(self, didSettleOn: l)
        }
        prefetch(around: a)
    }

    // MARK: Neighbours

    private func next(after a: PageAddress) -> PageAddress? {
        guard let n = source.knownPageCount(in: a.section) else { return nil }
        if a.page + 1 < n { return PageAddress(section: a.section, page: a.page + 1) }
        var s = a.section + 1
        while s < source.sectionCount {
            guard let c = source.knownPageCount(in: s) else { return nil }
            if c > 0 { return PageAddress(section: s, page: 0) }
            s += 1
        }
        return nil
    }

    private func previous(before a: PageAddress) -> PageAddress? {
        if a.page > 0 { return PageAddress(section: a.section, page: a.page - 1) }
        var s = a.section - 1
        while s >= 0 {
            guard let c = source.knownPageCount(in: s) else { return nil }
            if c > 0 { return PageAddress(section: s, page: c - 1) }
            s -= 1
        }
        return nil
    }

    /// Gets the pages around the current one ready, nearest first, so a turn never waits. Anything not started yet is
    /// dropped the moment the reader moves on.
    private func prefetch(around a: PageAddress) {
        prefetchTask?.cancel()
        source.cancelSpeculative()
        prefetchTask = Task { [weak self] in
            guard let self else { return }
            _ = await source.pageCount(in: a.section)
            // Check the chapter's real length straight away, so a swipe off its last page can't skip anything.
            await source.confirmLength(of: a.section, force: nearEnd(a))
            guard !Task.isCancelled, current == a else { return }
            var ahead = a, behind = a
            for step in 0..<5 {
                guard !Task.isCancelled, current == a else { return }
                if step != 3, let n = await resolveNext(ahead) { ahead = n; await source.prefetch(n) }
                guard !Task.isCancelled, current == a else { return }
                if step < 2, let p = await resolvePrevious(behind) { behind = p; await source.prefetch(p) }
            }
        }
    }

    private func resolveNext(_ a: PageAddress) async -> PageAddress? {
        if let n = next(after: a) { return n }
        if a.section + 1 < source.sectionCount { await source.prefetchLayout(section: a.section + 1) }
        return next(after: a)
    }

    private func resolvePrevious(_ a: PageAddress) async -> PageAddress? {
        if let p = previous(before: a) { return p }
        if a.section > 0 { await source.prefetchLayout(section: a.section - 1) }
        return previous(before: a)
    }

    // MARK: Data source

    func pageViewController(_ pvc: UIPageViewController, viewControllerAfter vc: UIViewController) -> UIViewController? {
        guard let a = (vc as? PageImageViewController)?.address, let n = next(after: a) else { return nil }
        return makePage(n)
    }

    func pageViewController(_ pvc: UIPageViewController, viewControllerBefore vc: UIViewController) -> UIViewController? {
        guard let a = (vc as? PageImageViewController)?.address, let p = previous(before: a) else { return nil }
        return makePage(p)
    }

    func pageViewController(_ pvc: UIPageViewController, willTransitionTo pending: [UIViewController]) { busyTurning = true }

    func pageViewController(_ pvc: UIPageViewController, didFinishAnimating finished: Bool, previousViewControllers: [UIViewController], transitionCompleted completed: Bool) {
        busyTurning = false
        guard completed, let a = (pvc.viewControllers?.first as? PageImageViewController)?.address else { return }
        settle(on: a)
    }

    // MARK: Gestures

    @objc private func swiped(_ g: UISwipeGestureRecognizer) { turn(forward: g.direction == .left) }

    private func runPendingTurn() {
        guard pendingTurns != 0, !busyTurning else { return }
        let forward = pendingTurns > 0
        pendingTurns += forward ? -1 : 1
        turn(forward: forward)
    }

    @objc private func tapped(_ g: UITapGestureRecognizer) {
        let point = g.location(in: view)
        if let a = current, let link = source.link(at: point, on: a) { follow(link); return }
        let x = point.x / max(view.bounds.width, 1)
        if x > 0.75 { turn(forward: true) }
        else if x < 0.25 { turn(forward: false) }
        else { delegate?.surfaceDidTapCenter(self) }
    }

    /// Press and hold a word to look it up, like Kindle and Kobo.
    @objc private func pressed(_ g: UILongPressGestureRecognizer) {
        guard g.state == .began, let a = current else { return }
        let point = g.location(in: view)
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        Task { [weak self] in
            guard let self, let w = await source.word(at: point, on: a) else { return }
            delegate?.surface(self, lookUp: w)
        }
    }

    private func turn(forward: Bool) {
        if busyTurning {
            // Remember a few quick taps; a tap the other way cancels them.
            if (pendingTurns > 0) != forward { pendingTurns = 0 }
            pendingTurns = max(-3, min(3, pendingTurns + (forward ? 1 : -1)))
            return
        }
        guard let a = current, let pageVC else { return }
        busyTurning = true
        Task { [weak self] in
            guard let self else { return }
            // The next chapter may still be laying out; wait for it rather than ignoring the tap.
            guard let target = await (forward ? resolveNextNow(a) : resolvePreviousNow(a)) else {
                busyTurning = false; pendingTurns = 0
                bump(forward: forward)
                return
            }
            _ = await source.render(target)
            let page = makePage(target)
            if prefs.pageTurn == .fade {
                UIView.transition(with: pageVC.view, duration: 0.16, options: [.transitionCrossDissolve, .allowUserInteraction]) {
                    pageVC.setViewControllers([page], direction: .forward, animated: false)
                } completion: { [weak self] _ in self?.settle(on: target) }
            } else {
                pageVC.setViewControllers([page], direction: forward ? .forward : .reverse, animated: true) { [weak self] _ in
                    self?.settle(on: target)
                }
            }
        }
    }

    /// At the first or last page: a small nudge, so a tap there visibly did something.
    private func bump(forward: Bool) {
        guard let v = pageVC?.view else { return }
        UISelectionFeedbackGenerator().selectionChanged()
        let dx: CGFloat = forward ? -14 : 14
        UIView.animate(withDuration: 0.12, delay: 0, options: [.curveEaseOut, .allowUserInteraction]) {
            v.transform = CGAffineTransform(translationX: dx, y: 0)
        } completion: { _ in
            UIView.animate(withDuration: 0.35, delay: 0, usingSpringWithDamping: 0.6, initialSpringVelocity: 0, options: [.allowUserInteraction]) {
                v.transform = .identity
            }
        }
    }

    private func nearEnd(_ a: PageAddress) -> Bool {
        guard let n = source.knownPageCount(in: a.section) else { return true }
        return a.page >= n - 2
    }

    private func resolveNextNow(_ a: PageAddress) async -> PageAddress? {
        // On a chapter's last page, measure its real length once more right now: a stale count is what skips pages.
        await source.confirmLength(of: a.section, force: nearEnd(a))
        if let n = next(after: a) { return n }
        if a.section + 1 < source.sectionCount { _ = await source.pageCount(in: a.section + 1) }
        return next(after: a)
    }

    private func resolvePreviousNow(_ a: PageAddress) async -> PageAddress? {
        if a.page == 0, a.section > 0 { await source.confirmLength(of: a.section - 1) }   // land on its true last page
        if let p = previous(before: a) { return p }
        if a.section > 0 { _ = await source.pageCount(in: a.section - 1) }
        return previous(before: a)
    }
}
