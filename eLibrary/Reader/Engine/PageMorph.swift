import UIKit

/// The pictures needed to turn one layout of a page into another (the phone turned or folded, or the text size changed).
///
/// - Words that stay near where they were glide to their new place.
/// - Words that wrapped to another line fade out where they were and in where they are now. Flying them across the page
///   tangled them with every line on the way.
///
/// The moving letters are cut from the NEW page on a see-through background, so words can pass each other without boxes
/// around them, and the last frame is exactly the finished page.
struct PageMorph {
    let oldSize: CGSize
    let newSize: CGSize
    let moves: [(old: CGRect, new: CGRect)]
    /// The new page with its background taken out.
    let letters: CGImage
    /// Everything that doesn't glide: what leaves, and what arrives.
    let leaving: CGImage
    let arriving: CGImage

    /// How far sideways a word may travel, as a share of the narrower page.
    private static let reach: CGFloat = 0.3

    /// Nil when the pages share no text. Safe (and meant) to run off the main thread.
    static func make(old: UIImage, oldWords: [WordBox], new: UIImage, newWords: [WordBox]) -> PageMorph? {
        guard let oldCG = old.cgImage, let newCG = new.cgImage, old.size.width > 0, new.size.width > 0 else { return nil }
        let landing = Dictionary(newWords.map { ($0.start, $0) }, uniquingKeysWith: { a, _ in a })
        let shared = oldWords.compactMap { w -> (old: CGRect, new: CGRect)? in
            guard let n = landing[w.start], n.section == w.section else { return nil }
            return (w.rect, n.rect)
        }
        guard !shared.isEmpty else { return nil }
        let limit = min(old.size.width, new.size.width) * reach
        let moves = shared.filter { abs($0.old.minX - $0.new.minX) <= limit }

        guard let o = Canvas(oldCG, size: old.size), let n = Canvas(newCG, size: new.size) else { return nil }
        o.paintOut(moves.map { $0.old })
        n.dropBackground()
        guard let leaving = o.image(), let letters = n.image() else { return nil }
        n.clear(moves.map { $0.new })
        guard let arriving = n.image() else { return nil }
        return PageMorph(oldSize: old.size, newSize: new.size, moves: moves, letters: letters, leaving: leaving, arriving: arriving)
    }

    /// A little room around a word, for letters that lean out of their box.
    static func padded(_ r: CGRect) -> CGRect { r.insetBy(dx: -1, dy: 0) }

    /// A page picture whose pixels can be changed.
    private final class Canvas {
        private let ctx: CGContext
        private let scale: CGFloat
        private let width: Int, height: Int
        private let pixels: UnsafeMutablePointer<UInt8>

        init?(_ image: CGImage, size: CGSize) {
            width = image.width; height = image.height
            scale = CGFloat(image.width) / size.width
            let info = CGImageAlphaInfo.premultipliedLast.rawValue
            func context(_ space: CGColorSpace) -> CGContext? {
                CGContext(data: nil, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: image.width * 4, space: space, bitmapInfo: info)
            }
            guard let c = image.colorSpace.flatMap({ $0.model == .rgb ? context($0) : nil }) ?? context(CGColorSpaceCreateDeviceRGB()) else { return nil }
            c.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
            guard let d = c.data else { return nil }
            ctx = c
            pixels = d.assumingMemoryBound(to: UInt8.self)
        }

        /// Page coordinates (points from the top left) to the picture's own (pixels from the bottom left).
        private func box(_ r: CGRect) -> CGRect {
            let p = PageMorph.padded(r)
            return CGRect(x: p.minX * scale, y: CGFloat(height) - p.maxY * scale, width: p.width * scale, height: p.height * scale).integral
        }

        /// Covers the boxes with the page's own background (its corner pixel).
        func paintOut(_ rects: [CGRect]) {
            let c = [CGFloat(pixels[0]) / 255, CGFloat(pixels[1]) / 255, CGFloat(pixels[2]) / 255, 1]
            guard let space = ctx.colorSpace, let color = CGColor(colorSpace: space, components: c) else { return }
            ctx.setFillColor(color)
            for r in rects { ctx.fill(box(r)) }
        }

        func clear(_ rects: [CGRect]) { for r in rects { ctx.clear(box(r)) } }

        /// Turns the background see-through: every pixel becomes the least opaque colour that gives the same picture back
        /// when it is laid over that background.
        func dropBackground() {
            let b0 = Int(pixels[0]), b1 = Int(pixels[1]), b2 = Int(pixels[2])
            @inline(__always) func cover(_ v: Int, _ back: Int) -> Int {
                let d = v - back
                return d == 0 ? 0 : d > 0 ? (d * 255 + 254 - back) / (255 - back) : (-d * 255 + back - 1) / back
            }
            let count = width * height
            pixels.withMemoryRebound(to: UInt32.self, capacity: count) { whole in
                let empty = whole[0]                 // most of a page is background: one comparison each
                for i in 0..<count {
                    if whole[i] == empty { whole[i] = 0; continue }
                    let p = pixels + i * 4
                    let r = Int(p[0]), g = Int(p[1]), l = Int(p[2])
                    let a = min(255, max(cover(r, b0), max(cover(g, b1), cover(l, b2))))
                    p[0] = UInt8(min(a, max(0, r - b0 * (255 - a) / 255)))
                    p[1] = UInt8(min(a, max(0, g - b1 * (255 - a) / 255)))
                    p[2] = UInt8(min(a, max(0, l - b2 * (255 - a) / 255)))
                    p[3] = UInt8(a)
                }
            }
        }

        func image() -> CGImage? { ctx.makeImage() }
    }
}

/// Plays a `PageMorph`: sits over the page while its words travel, and is taken away once they have landed.
final class PageMorphView: UIView {
    static let duration: CFTimeInterval = 0.42

    /// `start` is where the old page's corner is on screen right now (it may still be moving with the phone's own turn).
    init(_ m: PageMorph, frame: CGRect, background: UIColor, start: CGPoint) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        autoresizingMask = [.flexibleWidth, .flexibleHeight]
        backgroundColor = background
        let D = Self.duration
        let curve = CAMediaTimingFunction(controlPoints: 0.25, 0.1, 0.25, 1)

        func page(_ image: CGImage, _ size: CGSize, at origin: CGPoint) -> UIImageView {
            let v = UIImageView(image: UIImage(cgImage: image))
            v.frame = CGRect(origin: origin, size: size)
            addSubview(v)
            return v
        }
        let leaving = page(m.leaving, m.oldSize, at: start)
        let arriving = page(m.arriving, m.newSize, at: .zero)
        arriving.alpha = 0
        UIView.animate(withDuration: D * 0.45, delay: 0, options: .curveEaseOut) {
            leaving.alpha = 0
            leaving.frame.origin = .zero
        }
        UIView.animate(withDuration: D * 0.6, delay: D * 0.3, options: .curveEaseInOut) { arriving.alpha = 1 }

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for p in m.moves {
            let from = PageMorph.padded(p.old), to = PageMorph.padded(p.new)
            let l = CALayer()
            l.contents = m.letters
            l.contentsRect = CGRect(x: to.minX / m.newSize.width, y: to.minY / m.newSize.height,
                                    width: to.width / m.newSize.width, height: to.height / m.newSize.height)
            l.frame = to
            layer.addSublayer(l)
            let move = CABasicAnimation(keyPath: "position")
            move.fromValue = CGPoint(x: from.midX + start.x, y: from.midY + start.y)
            let size = CABasicAnimation(keyPath: "bounds.size")
            size.fromValue = from.size
            for a in [move, size] { a.duration = D; a.timingFunction = curve; l.add(a, forKey: a.keyPath) }
        }
        CATransaction.commit()
    }
    required init?(coder: NSCoder) { fatalError() }
}
