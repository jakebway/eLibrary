import UIKit
import ReadiumShared

/// A link found on a page.
enum BookLink {
    case inside(ReadiumShared.Link)
    case outside(URL)
}

@MainActor
protocol ReaderSurfaceDelegate: AnyObject {
    /// The reading position changed (a page finished turning, or scrolling stopped).
    func surface(_ s: ReaderSurfaceViewController, didSettleOn locator: Locator)
    /// A tap that wasn't a link or a page turn: show or hide the menus.
    func surfaceDidTapCenter(_ s: ReaderSurfaceViewController)
    /// The fingers are still down: the text size would become `scale` times the current one.
    func surface(_ s: ReaderSurfaceViewController, isPinchingBy scale: CGFloat)
    /// Pinch finished: the text size should be multiplied by `scale`.
    @discardableResult
    func surface(_ s: ReaderSurfaceViewController, didPinchBy scale: CGFloat) -> Bool
    /// Swiping up or down along the left edge changes brightness. `level` is 0...1.
    func surface(_ s: ReaderSurfaceViewController, didChangeBrightness level: CGFloat)
    /// About to follow a link inside the book, so "Back to page N" can be offered.
    func surfaceWillFollowLink(_ s: ReaderSurfaceViewController)
    /// A long press landed on a word: look it up.
    func surface(_ s: ReaderSurfaceViewController, lookUp word: String)
    /// Text was picked and Highlight (or Note, `note` true) chosen from its menu.
    func surface(_ s: ReaderSurfaceViewController, highlight selection: TextSelection, note: Bool)
    /// A highlight on the page was tapped.
    func surface(_ s: ReaderSurfaceViewController, didTapHighlight id: String)
}

/// What every way of reading shares: where to go, how to restyle, and the gestures that work the same everywhere
/// (pinch for text size, left-edge swipe for brightness, opening outside links).
@MainActor
class ReaderSurfaceViewController: UIViewController, UIGestureRecognizerDelegate {
    weak var delegate: ReaderSurfaceDelegate?
    private var brightnessStart: CGFloat = 0
    private var pinchHeld = false
    private(set) var brightnessGesture: UIPanGestureRecognizer?

    // Subclasses fill these in.
    func apply(_ prefs: ReaderPrefs) {}
    func go(to locator: Locator) async {}
    func go(to link: ReadiumShared.Link) async {}
    func setHighlights(_ list: [BookHighlight]) {}
    /// Goes to a highlight's exact page where the surface can, else to `fallback`.
    func go(toHighlight h: BookHighlight, fallback: Locator?) async { if let fallback { await go(to: fallback) } }
    /// Goes to the page of a search match, marking it, where the surface can.
    func go(toSearch query: String, near l: Locator) async { await go(to: l) }

    // MARK: Smooth resizing
    //
    // Folding, unfolding and turning the phone change the page size, and the pages are pictures that have to be laid out
    // again for it. Stretching the old picture while that happens (and then swapping it) looks broken, so the old page is
    // frozen as a picture at its old size, held in the middle while the window moves, and cross-faded into the new page
    // once that is ready. (The same trick UIKit's own rotation uses: old and new states cross-fade rather than morph.)

    private(set) var cover: UIView?
    private var coverTimeout: Task<Void, Never>?
    /// True while the window is still turning or resizing.
    private(set) var transitioning = false

    /// Waits (briefly) for the window's own turn to finish.
    func waitForTransition() async {
        var n = 0
        while transitioning, n < 100 { try? await Task.sleep(nanoseconds: 20_000_000); n += 1 }
    }

    /// Takes the still away at once (a morph is about to stand in for it).
    func dropCover() {
        cover?.removeFromSuperview()
        cover = nil
        coverTimeout?.cancel()
    }

    /// Subclasses say whether this new size means laying the book out again.
    func needsRelayout(for size: CGSize) -> Bool { false }
    /// Subclasses hide or show the live content (the cover stands in for it).
    func setContentHidden(_ hidden: Bool) {}

    override func viewWillTransition(to size: CGSize, with coordinator: UIViewControllerTransitionCoordinator) {
        super.viewWillTransition(to: size, with: coordinator)
        guard isViewLoaded, view.window != nil, size != view.bounds.size, needsRelayout(for: size) else { return }
        freeze()
        transitioning = true
        coordinator.animate(alongsideTransition: nil) { [weak self] _ in self?.transitioning = false }
    }

    /// Puts a still of the current page over the reader until `thaw()`.
    func freeze() {
        guard cover == nil, view.transform == .identity, let snap = view.snapshotView(afterScreenUpdates: false) else { return }
        snap.frame = view.bounds
        snap.autoresizingMask = [.flexibleLeftMargin, .flexibleRightMargin, .flexibleTopMargin, .flexibleBottomMargin]
        snap.isUserInteractionEnabled = false
        view.addSubview(snap)
        cover = snap
        setContentHidden(true)
        // The page never sits still while the new layout is worked out: it eases back a touch, as if lifted, and the
        // words then glide out of that state (see `playMorph`), so the whole turn reads as one continuous motion.
        UIView.animate(withDuration: 0.7, delay: 0, options: [.curveEaseOut, .allowUserInteraction]) {
            snap.transform = CGAffineTransform(scaleX: 0.96, y: 0.96)
            snap.alpha = 0.82
        }
        // If the new layout never arrives (the size changed back, say), don't leave the still up for ever.
        coverTimeout?.cancel()
        coverTimeout = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 4_000_000_000)
            if !Task.isCancelled { self?.thaw() }
        }
    }

    /// Fades the still away to show the freshly laid-out page.
    func thaw() {
        guard let c = cover else { return }
        cover = nil
        coverTimeout?.cancel()
        setContentHidden(false)
        UIView.animate(withDuration: 0.3, delay: 0, options: [.curveEaseInOut, .allowUserInteraction]) {
            c.alpha = 0
        } completion: { _ in c.removeFromSuperview() }
    }

    /// Keeps the still above views added after it.
    func raiseCover() { if let c = cover { view.bringSubviewToFront(c) } }

    func installCommonGestures() {
        view.addGestureRecognizer(UIPinchGestureRecognizer(target: self, action: #selector(pinched(_:))))
        let brightness = UIPanGestureRecognizer(target: self, action: #selector(brightnessPan(_:)))
        brightness.delegate = self
        view.addGestureRecognizer(brightness)
        brightnessGesture = brightness
    }

    /// Called once the page has been laid out at its new size: drop the zoom, instantly.
    func releasePinch() {
        guard pinchHeld else { return }
        pinchHeld = false
        view.transform = .identity
    }

    func follow(_ link: BookLink) {
        switch link {
        case .outside(let url): UIApplication.shared.open(url)
        case .inside(let l):
            delegate?.surfaceWillFollowLink(self)
            Task { await go(to: l) }
        }
    }

    @objc private func pinched(_ g: UIPinchGestureRecognizer) {
        switch g.state {
        case .changed:
            // Live feedback: the page swells under the fingers and the size readout follows them.
            view.transform = CGAffineTransform(scaleX: min(1.6, max(0.65, g.scale)), y: min(1.6, max(0.65, g.scale)))
            delegate?.surface(self, isPinchingBy: g.scale)
        case .ended:
            // Keep the page at the size your fingers left it. It is swapped for the re-laid-out page in one go
            // (`releasePinch`), so there is no spring back, blank flash or second jump.
            if delegate?.surface(self, didPinchBy: g.scale) == true {
                pinchHeld = true
                Task { [weak self] in
                    try? await Task.sleep(nanoseconds: 2_500_000_000)
                    self?.releasePinch()      // safety net if the layout never reports back
                }
            } else {
                UIView.animate(withDuration: 0.18) { self.view.transform = .identity }
            }
        case .cancelled, .failed:
            UIView.animate(withDuration: 0.18) { self.view.transform = .identity }
            delegate?.surface(self, isPinchingBy: 1)
        default: break
        }
    }

    /// The brightness swipe only ever looks at touches that start on the left edge, so it never delays anything else.
    func gestureRecognizer(_ g: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        guard g === brightnessGesture else { return true }
        return touch.location(in: view).x < view.bounds.width * 0.10
    }

    /// Only a mostly vertical drag that starts on the left edge counts as brightness.
    func gestureRecognizerShouldBegin(_ g: UIGestureRecognizer) -> Bool {
        guard let pan = g as? UIPanGestureRecognizer else { return true }
        let v = pan.velocity(in: view)
        return pan.location(in: view).x < view.bounds.width * 0.10 && abs(v.y) > abs(v.x) * 1.5
    }

    func gestureRecognizer(_ a: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith b: UIGestureRecognizer) -> Bool { false }

    @objc private func brightnessPan(_ g: UIPanGestureRecognizer) {
        switch g.state {
        case .began: brightnessStart = UIScreen.main.brightness
        case .changed:
            let dy = -g.translation(in: view).y / max(view.bounds.height * 0.6, 1)
            let level = min(1, max(0.02, brightnessStart + dy))
            UIScreen.main.brightness = level
            delegate?.surface(self, didChangeBrightness: level)
        default: break
        }
    }
}
