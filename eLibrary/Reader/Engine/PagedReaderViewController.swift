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
final class PagedReaderViewController: ReaderSurfaceViewController, UIPageViewControllerDataSource, UIPageViewControllerDelegate, UIEditMenuInteractionDelegate {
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

    // Picking text: press and hold on a word, drag to extend, let go for the menu (Highlight, Note, Copy, Look Up).
    private let selectionView = SelectionOverlay()
    private var selection: TextSelection?
    private var selectFrom: CGPoint?
    private var selectBusy = false
    private var selectPending: CGPoint?
    private var menuWanted = false
    private var editMenu: UIEditMenuInteraction?
    /// The page a search jump marked; leaving it clears the mark.
    private var searchPage: PageAddress?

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
        selectionView.frame = view.bounds
        selectionView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        selectionView.isUserInteractionEnabled = false
        view.addSubview(selectionView)
        let menu = UIEditMenuInteraction(delegate: self)
        view.addInteraction(menu)
        editMenu = menu
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        let size = view.bounds.size
        // The hidden web views only draw once they are inside a window, so wait until the reader is on screen.
        guard view.window != nil, size.width > 0, size.height > 0, size != configuredSize || configuredPrefs != prefs else {
            if cover != nil, layoutTask == nil { morphStart = nil; captureTask = nil; thaw() }      // the size came back to what it was: nothing to wait for
            return
        }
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

    /// How the page looked (and where its words sat) just before it was laid out again.
    private struct MorphStart {
        let image: UIImage
        let address: PageAddress
        var words: [WordBox] = []
        var captured = false
    }
    private var morphStart: MorphStart?
    private var captureTask: Task<Void, Never>?

    /// The page freezes the moment the window starts to turn or resize, so the old words are collected then, while the
    /// window is still moving, instead of making the new layout wait for them.
    override func freeze() {
        super.freeze()
        guard morphStart == nil, cover != nil, let a = current, let img = source.cachedImage(a) else { return }
        morphStart = MorphStart(image: img, address: a)
        captureTask = Task { [weak self] in
            guard let self else { return }
            let words = await source.wordBoxes(on: a)
            morphStart?.words = words
            morphStart?.captured = true
        }
    }

    /// Lays the book out again for the current size and settings and returns to the same place.
    private func relayout() {
        layoutTask?.cancel()
        if pageVC != nil, !busyTurning { freeze() }      // a new size already froze the page; a text-size or theme change does it here
        let place = lastLocator
        let t0 = CACurrentMediaTime()
        layoutTask = Task { [weak self] in
            guard let self else { return }
            // The old words are being collected (started the moment the page froze); the old layout must outlive that.
            if let t = captureTask { await t.value }
            guard !Task.isCancelled else { return }
            let t1 = CACurrentMediaTime()
            source.setAnchor(place)          // the first word on screen stays the first word, e.g. when the phone unfolds or folds
            source.configure(prefs: prefs, size: configuredSize)
            let start: PageAddress
            if let place, let a = await source.address(for: place) { start = a } else { start = PageAddress(section: 0, page: 0) }
            let t2 = CACurrentMediaTime()
            // Lay out and draw the page first; the old page stays on screen until the new one is ready.
            _ = await source.pageCount(in: start.section)
            let t3 = CACurrentMediaTime()
            let newImage = await source.render(start)
            guard !Task.isCancelled else { return }
            let t4 = CACurrentMediaTime()
            let newWords = morphStart != nil ? await source.wordBoxes(on: start) : []
            guard !Task.isCancelled else { return }
            let t5 = CACurrentMediaTime()
            rebuildPageController()
            await show(start)
            releasePinch()
            layoutTask = nil
            let t6 = CACurrentMediaTime()
            func ms(_ a: Double, _ b: Double) -> Int { Int((b - a) * 1000) }
            NSLog("RELAYOUT oldWords=%d configure+address=%d pageCount=%d render=%d newWords=%d build+show=%d total=%d",
                  ms(t0, t1), ms(t1, t2), ms(t2, t3), ms(t3, t4), ms(t4, t5), ms(t5, t6), ms(t0, t6))
            await finishResize(newImage: newImage, newWords: newWords)
        }
    }

    private func finishResize(newImage: UIImage?, newWords: [WordBox]) async {
        let start = morphStart
        morphStart = nil
        captureTask = nil
        guard let m = start, cover != nil, newImage != nil, !m.words.isEmpty, !newWords.isEmpty,
              !UIAccessibility.isReduceMotionEnabled else { thaw(); return }
        guard cover != nil else { return }
        if !playMorph(from: m, newWords: newWords) { thaw() }
    }

    /// Glides every word that is on both the old and the new page from where it was to where it is now, while the
    /// rest of the old page fades out and the new one fades in. The words are cut out of the old page's picture.
    private func playMorph(from m: MorphStart, newWords: [WordBox]) -> Bool {
        guard let cg = m.image.cgImage, let pageView = pageVC?.view else { return false }
        let oldSize = m.image.size
        let bounds = view.bounds
        let off = CGPoint(x: (bounds.width - oldSize.width) / 2, y: (bounds.height - oldSize.height) / 2)
        var byStart: [Int: WordBox] = [:]
        for w in newWords where w.section == m.address.section { byStart[w.start] = w }
        var pairs: [(old: CGRect, new: CGRect)] = []
        for w in m.words where w.section == m.address.section {
            if let n = byStart[w.start], w.rect.width > 0, w.rect.height > 0 { pairs.append((w.rect, n.rect)) }
        }
        guard pairs.count >= 3 else { return false }

        // The old page without the words that will travel (they are painted over), so what stays is only what can't move.
        let fmt = UIGraphicsImageRendererFormat(); fmt.scale = m.image.scale; fmt.opaque = true
        let bg = prefs.look.bg
        let ghost = UIGraphicsImageRenderer(size: oldSize, format: fmt).image { ctx in
            m.image.draw(at: .zero)
            ctx.cgContext.setFillColor(bg.cgColor)
            for p in pairs { ctx.cgContext.fill(p.old.insetBy(dx: -1.5, dy: -0.5)) }
        }

        let container = UIView(frame: bounds)
        container.isUserInteractionEnabled = false
        let ghostView = UIImageView(image: ghost)
        ghostView.frame = CGRect(origin: off, size: oldSize)
        container.addSubview(ghostView)
        // Pick up exactly where the still's slow "lift" has got to, then settle back to full size while the words glide.
        let lift = cover?.layer.presentation()
        container.transform = lift?.affineTransform() ?? .identity
        container.alpha = CGFloat(lift?.opacity ?? 1)
        view.addSubview(container)
        view.bringSubviewToFront(selectionView)
        view.bringSubviewToFront(container)
        dropCover()
        UIView.animate(withDuration: 0.55, delay: 0, options: [.curveEaseInOut, .allowUserInteraction]) {
            container.transform = .identity
            container.alpha = 1
        }
        pageView.alpha = 0
        selectionView.alpha = 1

        let D: CFTimeInterval = 0.55
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for p in pairs {
            let src = p.old.insetBy(dx: -1, dy: 0)
            let l = CALayer()
            l.contents = cg
            l.contentsScale = m.image.scale
            l.contentsRect = CGRect(x: src.minX / oldSize.width, y: src.minY / oldSize.height,
                                    width: src.width / oldSize.width, height: src.height / oldSize.height)
            let from = CGPoint(x: p.old.midX + off.x, y: p.old.midY + off.y)
            let to = CGPoint(x: p.new.midX, y: p.new.midY)
            l.bounds = CGRect(origin: .zero, size: src.size)
            l.position = to
            l.opacity = 0
            container.layer.addSublayer(l)

            let move = CABasicAnimation(keyPath: "position")
            move.fromValue = from; move.toValue = to; move.duration = D
            move.timingFunction = CAMediaTimingFunction(controlPoints: 0.45, 0, 0.2, 1)
            let grow = CABasicAnimation(keyPath: "bounds.size")
            grow.fromValue = src.size
            grow.toValue = CGSize(width: p.new.width + 2, height: p.new.height)
            grow.duration = D; grow.timingFunction = move.timingFunction
            let fade = CABasicAnimation(keyPath: "opacity")
            fade.fromValue = 1; fade.toValue = 0
            fade.beginTime = l.convertTime(CACurrentMediaTime(), from: nil) + D * 0.78; fade.duration = D * 0.22
            fade.fillMode = .backwards
            for a in [move, grow] { a.fillMode = .backwards }
            l.add(move, forKey: "move"); l.add(grow, forKey: "grow"); l.add(fade, forKey: "fade")
            l.bounds = CGRect(origin: .zero, size: CGSize(width: p.new.width + 2, height: p.new.height))
        }
        CATransaction.commit()
        UIView.animate(withDuration: D * 0.55, delay: 0, options: [.curveEaseOut, .allowUserInteraction]) { ghostView.alpha = 0 }
        UIView.animate(withDuration: D * 0.3, delay: D * 0.7, options: [.curveLinear, .allowUserInteraction]) { pageView.alpha = 1 }
        Task { [weak container, weak pageView] in
            try? await Task.sleep(nanoseconds: UInt64((D + 0.1) * 1_000_000_000))
            container?.removeFromSuperview()
            pageView?.alpha = 1
        }
        return true
    }

    override func needsRelayout(for size: CGSize) -> Bool { size != configuredSize && pageVC != nil }

    override func setContentHidden(_ hidden: Bool) {
        pageVC?.view.alpha = hidden ? 0 : 1
        selectionView.alpha = hidden ? 0 : 1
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
        view.bringSubviewToFront(selectionView)
        raiseCover()
        // Taps are handled by this class (so the middle shows the menus); the page controller keeps only its drag.
        for g in vc.gestureRecognizers where g is UITapGestureRecognizer { g.isEnabled = false }
        pageVC = vc
        // While the old page is held as a still, the new page waits out of sight (it would peek out around the still's edges).
        if cover != nil { setContentHidden(true) }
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

    override func setHighlights(_ list: [BookHighlight]) {
        source.setHighlights(list)
        refreshCurrentPage()
    }

    /// Draws the page on screen again (its highlights changed).
    private func refreshCurrentPage() {
        guard let a = current, pageVC != nil, !busyTurning else { return }
        Task { [weak self] in
            guard let self else { return }
            _ = await source.render(a)
            guard current == a, !busyTurning, let pageVC else { return }
            pageVC.setViewControllers([makePage(a)], direction: .forward, animated: false)
        }
    }

    override func go(toHighlight h: BookHighlight, fallback: Locator?) async {
        prefetchTask?.cancel(); source.cancelSpeculative()
        if let a = await source.address(forTextOffset: h.start, href: h.href) { await show(a); return }
        if let fallback { await go(to: fallback) }
    }

    override func go(toSearch query: String, near l: Locator) async {
        prefetchTask?.cancel(); source.cancelSpeculative()
        if let a = await source.address(forSearch: query, near: l) { searchPage = a; await show(a); return }
        await go(to: l)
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
        if let sp = searchPage, sp != a { searchPage = nil; source.clearSearchMark() }
        if a != current { clearSelection() }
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
        if selection != nil { clearSelection(); return }          // a tap away from picked text just lets it go
        if let a = current, let link = source.link(at: point, on: a) { follow(link); return }
        if let a = current, let id = source.highlight(at: point, on: a) { delegate?.surface(self, didTapHighlight: id); return }
        let x = point.x / max(view.bounds.width, 1)
        if x > 0.75 { turn(forward: true) }
        else if x < 0.25 { turn(forward: false) }
        else { delegate?.surfaceDidTapCenter(self) }
    }

    /// Press and hold a word to pick it, drag to pick more, and let go for Highlight, Note, Copy and Look Up
    /// (Apple Books and Kindle). Books without selectable text just look the word up.
    @objc private func pressed(_ g: UILongPressGestureRecognizer) {
        if source.supportsSelection { picking(g); return }
        guard g.state == .began, let a = current else { return }
        let point = g.location(in: view)
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        Task { [weak self] in
            guard let self, let w = await source.word(at: point, on: a) else { return }
            delegate?.surface(self, lookUp: w)
        }
    }

    // MARK: Picking text

    private func picking(_ g: UILongPressGestureRecognizer) {
        let point = g.location(in: view)
        switch g.state {
        case .began:
            guard current != nil else { return }
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            setPaging(false)                         // dragging now picks text instead of turning the page
            selectFrom = point
            menuWanted = false
            updateSelection(to: nil)
        case .changed:
            updateSelection(to: point)
        case .ended:
            setPaging(true)
            menuWanted = true
            if !selectBusy { showMenuIfWanted() }
        default:
            setPaging(true)
            clearSelection()
        }
    }

    /// Asks the page for the words between the press and the finger; one question at a time, the newest point wins.
    private func updateSelection(to point: CGPoint?) {
        guard let a = current, let from = selectFrom else { return }
        if selectBusy { selectPending = point; return }
        selectBusy = true
        Task { [weak self] in
            guard let self else { return }
            let sel = await source.select(on: a, from: from, to: point)
            selectBusy = false
            guard current == a, selectFrom != nil else { return }
            if let sel { selection = sel; selectionView.show(sel.rects) }
            if let next = selectPending { selectPending = nil; updateSelection(to: next) }
            else { showMenuIfWanted() }
        }
    }

    private func showMenuIfWanted() {
        guard menuWanted else { return }
        menuWanted = false
        guard let sel = selection, let r = sel.rects.first else { clearSelection(); return }
        let box = sel.rects.dropFirst().reduce(r) { $0.union($1) }
        editMenu?.presentEditMenu(with: UIEditMenuConfiguration(identifier: nil, sourcePoint: CGPoint(x: box.midX, y: box.minY)))
    }

    private func clearSelection() {
        selection = nil; selectFrom = nil; selectPending = nil; menuWanted = false
        selectionView.show([])
    }

    private func setPaging(_ on: Bool) {
        guard let pageVC else { return }
        for g in pageVC.gestureRecognizers where !(g is UITapGestureRecognizer) { g.isEnabled = on }
        for case let sv as UIScrollView in pageVC.view.subviews { sv.panGestureRecognizer.isEnabled = on }
    }

    func editMenuInteraction(_ interaction: UIEditMenuInteraction, menuFor configuration: UIEditMenuConfiguration,
                             suggestedActions: [UIMenuElement]) -> UIMenu? {
        guard let sel = selection else { return nil }
        let highlight = UIAction(title: "Highlight", image: UIImage(systemName: "highlighter")) { [weak self] _ in
            guard let self else { return }
            delegate?.surface(self, highlight: sel, note: false); clearSelection()
        }
        let note = UIAction(title: "Note", image: UIImage(systemName: "square.and.pencil")) { [weak self] _ in
            guard let self else { return }
            delegate?.surface(self, highlight: sel, note: true); clearSelection()
        }
        let copy = UIAction(title: "Copy", image: UIImage(systemName: "doc.on.doc")) { [weak self] _ in
            UIPasteboard.general.string = sel.text; self?.clearSelection()
        }
        let look = UIAction(title: "Look Up", image: UIImage(systemName: "character.book.closed")) { [weak self] _ in
            guard let self else { return }
            delegate?.surface(self, lookUp: sel.text); clearSelection()
        }
        return UIMenu(children: [highlight, note, copy, look])
    }

    func editMenuInteraction(_ interaction: UIEditMenuInteraction, willDismissMenuFor configuration: UIEditMenuConfiguration,
                             animator: any UIEditMenuInteractionAnimating) {
        animator.addCompletion { [weak self] in
            // Dismissed without choosing anything: let the picked text go.
            if self?.selectFrom != nil, self?.menuWanted == false { self?.clearSelection() }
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


/// The tint over text you're picking, drawn above the page picture.
final class SelectionOverlay: UIView {
    private let shape = CAShapeLayer()
    override init(frame: CGRect) {
        super.init(frame: frame)
        shape.fillColor = UIColor(red: 1, green: 0.42, blue: 0.17, alpha: 0.32).cgColor
        layer.addSublayer(shape)
    }
    required init?(coder: NSCoder) { fatalError() }
    func show(_ rects: [CGRect]) {
        let path = UIBezierPath()
        for r in rects { path.append(UIBezierPath(roundedRect: r.insetBy(dx: -1, dy: -1), cornerRadius: 3)) }
        CATransaction.begin(); CATransaction.setDisableActions(true)
        shape.path = path.cgPath
        CATransaction.commit()
    }
}
