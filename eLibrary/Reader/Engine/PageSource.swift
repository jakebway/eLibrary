import UIKit
import ReadiumShared

/// One page of a book: which section (EPUB chapter, or the whole PDF/comic) and which page inside it.
struct PageAddress: Hashable {
    var section: Int
    var page: Int
}

/// Text picked on a page by pressing and dragging. `start`/`end` index the chapter's text (see `EPUBStyle.textJS`).
struct TextSelection {
    var href: String
    var start: Int
    var end: Int
    var text: String
    var progression: Double
    var rects: [CGRect]
}

/// One word on a rendered page: where it starts in its chapter's text (see `EPUBStyle.textJS`) and where it sits on the page.
/// The reader uses these to glide every word from its old place to its new one when the page is laid out again.
struct WordBox {
    var section: Int
    var start: Int
    var rect: CGRect
}

/// Something that can turn a book into page pictures. The reader (`PagedReaderViewController`) only knows this protocol,
/// so EPUBs, PDFs and comics all get the same page curl, scrubber and progress saving.
@MainActor
protocol PageSource: AnyObject {
    var sectionCount: Int { get }

    /// Gives the source a place to put any helper views it needs (the EPUB source lays pages out in a hidden web view).
    func attach(to host: UIView)
    /// Called when the page size or any reading setting changes. Forgets everything laid out so far.
    func configure(prefs: ReaderPrefs, size: CGSize)
    /// Called just before `configure`: the spot whose first word must stay the first word on the page after the new
    /// layout (Kindle-style: the page before it simply ends a little short). Sources with fixed pages ignore it.
    func setAnchor(_ locator: Locator?)

    func knownPageCount(in section: Int) -> Int?
    func pageCount(in section: Int) async -> Int

    func cachedImage(_ a: PageAddress) -> UIImage?
    func render(_ a: PageAddress) async -> UIImage?

    /// Same as `render` / `pageCount`, but for pages the reader only expects to need soon. These are dropped
    /// when `cancelSpeculative()` is called (the reader moved on), so they never hold up a page the reader asked for.
    func prefetch(_ a: PageAddress) async
    func prefetchLayout(section: Int) async
    func cancelSpeculative()
    /// Makes sure a chapter's page count is the real one before the reader moves past its end.
    func confirmLength(of section: Int, force: Bool) async

    /// The link under a tap on a rendered page, if any.
    func link(at point: CGPoint, on a: PageAddress) -> BookLink?

    func address(for locator: Locator) async -> PageAddress?
    func address(for link: ReadiumShared.Link) async -> PageAddress?
    func locator(for a: PageAddress) -> Locator?
    /// The word under a long press, for the dictionary. Only sources with real text can answer.
    func word(at point: CGPoint, on a: PageAddress) async -> String?

    // Highlights and exact places (EPUB only; the defaults do nothing).
    var supportsSelection: Bool { get }
    /// The words from `from` to `to` (just the word at `from` when `to` is nil).
    func select(on a: PageAddress, from: CGPoint, to: CGPoint?) async -> TextSelection?
    func setHighlights(_ list: [BookHighlight])
    /// The highlight under a tap, if any.
    func highlight(at point: CGPoint, on a: PageAddress) -> String?
    /// The page holding character `offset` of a chapter.
    func address(forTextOffset offset: Int, href: String) async -> PageAddress?
    /// The page of the match for `query` closest to `near`; the match is marked until `clearSearchMark()`.
    func address(forSearch query: String, near: Locator) async -> PageAddress?
    func clearSearchMark()
    /// Where each word of a rendered page sits (EPUB only).
    func wordBoxes(on a: PageAddress) async -> [WordBox]
}

extension PageSource {
    func wordBoxes(on a: PageAddress) async -> [WordBox] { [] }
    func setAnchor(_ locator: Locator?) {}
    func confirmLength(of section: Int, force: Bool) async {}
    func confirmLength(of section: Int) async { await confirmLength(of: section, force: false) }
    func word(at point: CGPoint, on a: PageAddress) async -> String? { nil }
    var supportsSelection: Bool { false }
    func select(on a: PageAddress, from: CGPoint, to: CGPoint?) async -> TextSelection? { nil }
    func setHighlights(_ list: [BookHighlight]) {}
    func highlight(at point: CGPoint, on a: PageAddress) -> String? { nil }
    func address(forTextOffset offset: Int, href: String) async -> PageAddress? { nil }
    func address(forSearch query: String, near: Locator) async -> PageAddress? { nil }
    func clearSearchMark() {}
}

/// Maps between pages and Readium "positions" (the numbering the scrubber and saved progress use), the same on every device.
struct PositionIndex {
    let positions: [Locator]
    let readingOrder: [ReadiumShared.Link]
    private let sectionByHref: [String: Int]
    /// Each chapter's positions (indices into `positions`), so finding one doesn't walk the whole book on every page turn.
    private let bySection: [Int: [Int]]

    init(publication: Publication, positions: [Locator]) {
        self.positions = positions
        readingOrder = publication.readingOrder
        var map: [String: Int] = [:]
        for (i, l) in readingOrder.enumerated() { map[Self.base(l.href)] = i }
        sectionByHref = map
        bySection = Dictionary(grouping: positions.indices.filter { map[Self.base(positions[$0].href.string)] != nil }) { map[Self.base(positions[$0].href.string)]! }
    }

    static func base(_ href: String) -> String {
        String(href.split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false).first ?? "")
    }

    static func fragment(_ href: String) -> String? {
        guard let i = href.firstIndex(of: "#") else { return nil }
        let f = String(href[href.index(after: i)...])
        return f.isEmpty ? nil : f
    }

    func section(ofHref href: String) -> Int? { sectionByHref[Self.base(href)] }

    /// A locator for a spot `progression` (0...1) of the way through a reading-order section.
    func locator(section: Int, progression: Double) -> Locator? {
        guard section >= 0, section < readingOrder.count else { return nil }
        let link = readingOrder[section]
        var best: (index: Int, locator: Locator)?
        for i in bySection[section] ?? [] where (positions[i].locations.progression ?? 0) <= progression + 0.0001 {
            best = (i, positions[i])
        }
        let total = best?.locator.locations.totalProgression
        return Locator(
            href: link.url(), mediaType: link.mediaType ?? .xhtml, title: link.title,
            locations: .init(progression: progression, totalProgression: total, position: best.map { $0.index + 1 })
        )
    }

    /// How far through its section a locator points.
    func progression(of l: Locator) -> Double {
        if let p = l.locations.progression { return p }
        if let n = l.locations.position, n >= 1, n <= positions.count { return positions[n - 1].locations.progression ?? 0 }
        return 0
    }
}

extension UIImage {
    /// Draws the image centred and scaled to fit inside a canvas of `size`, on a solid background.
    /// Safe to call off the main thread (pass `scale`, since the screen can't be asked there).
    static func fitted(_ image: UIImage, in size: CGSize, background: UIColor, scale: CGFloat? = nil) -> UIImage {
        let fmt = UIGraphicsImageRendererFormat(); fmt.opaque = true
        if let scale { fmt.scale = scale }
        return UIGraphicsImageRenderer(size: size, format: fmt).image { ctx in
            background.setFill(); ctx.fill(CGRect(origin: .zero, size: size))
            let s = min(size.width / image.size.width, size.height / image.size.height)
            let w = image.size.width * s, h = image.size.height * s
            image.draw(in: CGRect(x: (size.width - w) / 2, y: (size.height - h) / 2, width: w, height: h))
        }
    }
}
