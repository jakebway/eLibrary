import UIKit
import ReadiumShared

@MainActor
protocol PagedReaderDelegate: AnyObject {
    /// A page finished turning (or the book finished opening).
    func pager(_ pager: PagedReaderViewController, didSettleOn locator: Locator)
    /// Tap in the middle of the page: show or hide the menus.
    func pagerDidTapCenter(_ pager: PagedReaderViewController)
    /// Pinch finished: the text size should be multiplied by `scale`.
    func pager(_ pager: PagedReaderViewController, didPinchBy scale: CGFloat)
    /// Swiping up/down along the left edge changes brightness. `level` is 0...1.
    func pager(_ pager: PagedReaderViewController, didChangeBrightness level: CGFloat)
}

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
        view.addSubview(imageView)
        if let img = source.cachedImage(address) { imageView.image = img; return }
        spinner.color = .gray
        spinner.center = CGPoint(x: view.bounds.midX, y: view.bounds.midY)
        spinner.autoresizingMask = [.flexibleLeftMargin, .flexibleRightMargin, .flexibleTopMargin, .flexibleBottomMargin]
        view.addSubview(spinner)
        spinner.startAnimating()
        Task { [weak self] in
            guard let self else { return }
            let img = await source.render(address)
            imageView.image = img
            spinner.stopAnimating()
        }
    }
}

/// The reading surface. Pages are pictures inside a `UIPageViewController`, so turning is Apple's own page curl
/// (or a slide), dragged by finger, and works the same for EPUB, PDF and comics.
///
/// Gestures follow Apple Books, Kindle and Kobo:
/// - tap the right quarter: next page; the left quarter: previous page; the middle: show or hide the menus
/// - drag a page to curl it
/// - pinch to change the text size
/// - swipe up or down along the left edge for brightness
@MainActor
final class PagedReaderViewController: UIViewController, UIPageViewControllerDataSource, UIPageViewControllerDelegate, UIGestureRecognizerDelegate {
    weak var delegate: PagedReaderDelegate?

    private let source: PageSource
    private var prefs: ReaderPrefs
    private var pageVC: UIPageViewController?
    private var current: PageAddress?
    private var lastLocator: Locator?
    private var configuredSize: CGSize = .zero
    private var configuredPrefs: ReaderPrefs?
    private var layoutTask: Task<Void, Never>?
    private var busyTurning = false
    private var brightnessStart: CGFloat = 0

    init(source: PageSource, prefs: ReaderPrefs, start: Locator?) {
        self.source = source
        self.prefs = prefs
        lastLocator = start
        super.init(nibName: nil, bundle: nil)
    }
    required init?(coder: NSCoder) { fatalError() }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = prefs.look.bg
        source.attach(to: view)
        view.addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(tapped(_:))))
        let pinch = UIPinchGestureRecognizer(target: self, action: #selector(pinched(_:)))
        view.addGestureRecognizer(pinch)
        let brightness = UIPanGestureRecognizer(target: self, action: #selector(brightnessPan(_:)))
        brightness.delegate = self
        view.addGestureRecognizer(brightness)
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        let size = view.bounds.size
        guard size.width > 0, size.height > 0, size != configuredSize || configuredPrefs != prefs else { return }
        configuredSize = size
        configuredPrefs = prefs
        relayout()
    }

    // MARK: Settings

    func apply(_ newPrefs: ReaderPrefs) {
        prefs = newPrefs
        view.backgroundColor = prefs.look.bg
        if isViewLoaded { viewDidLayoutSubviews() }
    }

    /// Lays the book out again for the current size and settings and returns to the same place.
    private func relayout() {
        layoutTask?.cancel()
        let place = lastLocator
        layoutTask = Task { [weak self] in
            guard let self else { return }
            source.configure(prefs: prefs, size: configuredSize)
            rebuildPageController()
            let start: PageAddress
            if let place, let a = await source.address(for: place) { start = a } else { start = PageAddress(section: 0, page: 0) }
            guard !Task.isCancelled else { return }
            await show(start)
        }
    }

    private func rebuildPageController() {
        if let old = pageVC {
            old.willMove(toParent: nil); old.view.removeFromSuperview(); old.removeFromParent()
        }
        let curl = prefs.pageTurn == .curl
        let vc = UIPageViewController(transitionStyle: curl ? .pageCurl : .scroll, navigationOrientation: .horizontal,
                                      options: [.interPageSpacing: 0])
        vc.isDoubleSided = false
        vc.dataSource = self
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

    func go(to locator: Locator) async {
        guard let a = await source.address(for: locator) else { return }
        await show(a)
    }

    func go(to link: ReadiumShared.Link) async {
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
        if let l = source.locator(for: a) {
            lastLocator = l
            delegate?.pager(self, didSettleOn: l)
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

    /// Gets the pages around the current one ready, so a turn never waits.
    private func prefetch(around a: PageAddress) {
        Task { [weak self] in
            guard let self else { return }
            _ = await source.pageCount(in: a.section)
            if let n = next(after: a) { _ = await source.render(n) }
            if let p = previous(before: a) { _ = await source.render(p) }
            if a.section + 1 < source.sectionCount { _ = await source.pageCount(in: a.section + 1) }
            if a.section > 0 { _ = await source.pageCount(in: a.section - 1) }
            guard current == a else { return }
            if let n = next(after: a) { _ = await source.render(n) }
            if let p = previous(before: a) { _ = await source.render(p) }
        }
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

    @objc private func tapped(_ g: UITapGestureRecognizer) {
        let x = g.location(in: view).x / max(view.bounds.width, 1)
        if x > 0.75 { turn(forward: true) }
        else if x < 0.25 { turn(forward: false) }
        else { delegate?.pagerDidTapCenter(self) }
    }

    private func turn(forward: Bool) {
        guard !busyTurning, let a = current, let pageVC else { return }
        busyTurning = true
        Task { [weak self] in
            guard let self else { return }
            // Neighbouring chapters may still be laying out; wait for them rather than ignoring the tap.
            if forward, a.section + 1 < source.sectionCount { _ = await source.pageCount(in: a.section + 1) }
            if !forward, a.section > 0 { _ = await source.pageCount(in: a.section - 1) }
            guard let target = forward ? next(after: a) : previous(before: a) else { busyTurning = false; return }
            _ = await source.render(target)
            pageVC.setViewControllers([makePage(target)], direction: forward ? .forward : .reverse, animated: true) { [weak self] _ in
                self?.settle(on: target)
            }
        }
    }

    @objc private func pinched(_ g: UIPinchGestureRecognizer) {
        guard g.state == .ended else { return }
        delegate?.pager(self, didPinchBy: g.scale)
    }

    /// Only a mostly vertical drag that starts on the left edge counts; everything else stays a page drag.
    func gestureRecognizerShouldBegin(_ g: UIGestureRecognizer) -> Bool {
        guard let pan = g as? UIPanGestureRecognizer else { return true }
        let start = pan.location(in: view).x
        let v = pan.velocity(in: view)
        return start < view.bounds.width * 0.10 && abs(v.y) > abs(v.x) * 1.5
    }

    func gestureRecognizer(_ a: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith b: UIGestureRecognizer) -> Bool { false }

    @objc private func brightnessPan(_ g: UIPanGestureRecognizer) {
        switch g.state {
        case .began: brightnessStart = UIScreen.main.brightness
        case .changed:
            let dy = -g.translation(in: view).y / max(view.bounds.height * 0.6, 1)
            let level = min(1, max(0.02, brightnessStart + dy))
            UIScreen.main.brightness = level
            delegate?.pager(self, didChangeBrightness: level)
        default: break
        }
    }
}
