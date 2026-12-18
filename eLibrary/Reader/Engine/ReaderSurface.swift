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
