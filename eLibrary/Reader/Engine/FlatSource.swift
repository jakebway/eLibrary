import UIKit
import PDFKit
import ReadiumShared

/// PDFs and comics (CBZ): every page is already a picture, so there is just one section and nothing to lay out.
@MainActor
final class FlatSource: PageSource {
    enum Kind {
        case pdf(PDFKit.PDFDocument)
        case images(Publication)
    }

    private let kind: Kind
    private let index: PositionIndex
    private var size = CGSize(width: 390, height: 844)
    private var background = UIColor.black
    private let cache = NSCache<NSNumber, UIImage>()
    private var inFlight: [Int: Task<UIImage?, Never>] = [:]
    private var generation = 0

    init(kind: Kind, index: PositionIndex) {
        self.kind = kind
        self.index = index
        cache.countLimit = 10
    }

    private var count: Int {
        switch kind {
        case .pdf(let d): return d.pageCount
        case .images: return index.readingOrder.count
        }
    }

    var sectionCount: Int { 1 }
    func attach(to host: UIView) {}

    func configure(prefs: ReaderPrefs, size: CGSize) {
        self.size = size
        background = prefs.look.bg
        generation += 1
        inFlight = [:]
        cache.removeAllObjects()
    }

    func knownPageCount(in section: Int) -> Int? { section == 0 ? count : nil }
    func pageCount(in section: Int) async -> Int { section == 0 ? count : 0 }
    func prefetch(_ a: PageAddress) async { _ = await render(a) }
    func prefetchLayout(section: Int) async {}
    func cancelSpeculative() {}
    func link(at point: CGPoint, on a: PageAddress) -> BookLink? { nil }
    func cachedImage(_ a: PageAddress) -> UIImage? { cache.object(forKey: NSNumber(value: a.page)) }

    /// Pages are drawn off the main thread, so turning never stutters while the next page is being prepared, and a page
    /// asked for twice at once (prefetch, then the turn itself) is only drawn once.
    func render(_ a: PageAddress) async -> UIImage? {
        guard a.page >= 0, a.page < count else { return nil }
        let key = NSNumber(value: a.page)
        if let c = cache.object(forKey: key) { return c }
        if let running = inFlight[a.page] { return await running.value }
        let gen = generation
        let size = size, bg = background, scale = UIScreen.main.scale
        let job: Task<UIImage?, Never>
        switch kind {
        case .pdf(let doc):
            guard let page = doc.page(at: a.page) else { return nil }
            let box = Unchecked(page)
            job = Task.detached(priority: .userInitiated) { Self.renderPDF(box.value, size: size, background: bg, scale: scale) }
        case .images(let pub):
            let link = index.readingOrder[a.page]
            guard let res = pub.get(link), let data = try? await res.read().get() else { return nil }
            job = Task.detached(priority: .userInitiated) {
                guard let img = UIImage(data: data) else { return nil }
                return UIImage.fitted(img, in: size, background: bg, scale: scale)
            }
        }
        inFlight[a.page] = job
        let img = await job.value
        inFlight[a.page] = nil
        if let img, gen == generation { cache.setObject(img, forKey: key) }
        return img
    }

    private nonisolated static func renderPDF(_ page: PDFPage, size: CGSize, background: UIColor, scale: CGFloat) -> UIImage {
        var box = page.bounds(for: .cropBox)
        if page.rotation % 180 != 0 { box = CGRect(x: 0, y: 0, width: box.height, height: box.width) }
        let s = min(size.width / box.width, size.height / box.height)
        let px = CGSize(width: box.width * s * scale, height: box.height * s * scale)
        let thumb = page.thumbnail(of: px, for: .cropBox)
        return UIImage.fitted(thumb, in: size, background: background, scale: scale)
    }

    // MARK: Locations

    func address(for locator: Locator) async -> PageAddress? {
        let n = count
        guard n > 0 else { return nil }
        if let p = locator.locations.position, p >= 1 { return PageAddress(section: 0, page: min(p, n) - 1) }
        if case .images = kind, let s = index.section(ofHref: locator.href.string) { return PageAddress(section: 0, page: s) }
        let t = locator.locations.totalProgression ?? 0
        return PageAddress(section: 0, page: max(0, min(n - 1, Int(t * Double(n)))))
    }

    func address(for link: ReadiumShared.Link) async -> PageAddress? {
        if let r = link.href.range(of: "page="), let n = Int(link.href[r.upperBound...].prefix { $0.isNumber }) {
            return PageAddress(section: 0, page: max(0, min(count - 1, n - 1)))
        }
        if let s = index.section(ofHref: link.href) { return PageAddress(section: 0, page: s) }
        return nil
    }

    func locator(for a: PageAddress) -> Locator? {
        if a.page < index.positions.count { return index.positions[a.page] }
        return index.positions.last
    }
}

/// Hands a non-Sendable value (a PDF page) to a background drawing task. Only ever read there, never changed.
private struct Unchecked<T>: @unchecked Sendable {
    let value: T
    init(_ value: T) { self.value = value }
}
