import SwiftUI
import PDFKit
import ReadiumShared

struct TOCEntry: Identifiable { let id = UUID(); let title: String; let depth: Int; let link: ReadiumShared.Link }

/// Opens a book and drives the page engine. The SwiftUI reader screen only watches this object.
///
/// Pages are numbered with Readium "positions": the same numbering on every device, and what the scrubber shows.
@MainActor
final class ReaderModel: NSObject, ObservableObject, ReaderSurfaceDelegate {
    let book: LocalBook
    private let library: LibraryStore
    private let fonts: FontStore

    // What the screen shows
    @Published var navigatorVC: UIViewController?
    @Published var chrome = true
    @Published var progress: Double
    @Published var chapter = ""
    @Published var toc: [TOCEntry] = []
    @Published var error: String?
    @Published var prefs = ReaderPrefs.load()
    @Published var isEPUB = false
    @Published var brightnessHUD: CGFloat?
    /// Text size (1.0 = 100%) shown while pinching.
    @Published var sizeHUD: Double?
    private var sizeHUDTask: Task<Void, Never>?

    // Pages and the scrubber
    @Published private(set) var totalPages = 0
    @Published private(set) var currentPage = 0
    @Published private(set) var scrubbing = false
    @Published private(set) var scrubPage = 1
    @Published private(set) var previewTitle = ""
    @Published private(set) var previewImage: UIImage?
    @Published private(set) var returnPage: Int?

    private var surface: ReaderSurfaceViewController?
    private var publication: Publication?
    private var source: PageSource?
    private var positions: [Locator] = []
    private var index: PositionIndex?
    private var chapterMarks: [(order: Int, title: String)] = []
    private var pdfChapterMarks: [(page: Int, title: String)] = []
    private var pdf: PDFKit.PDFDocument?
    private var thumbs = NSCache<NSNumber, UIImage>()

    private var lastLocator: Locator?
    private var returnLocator: Locator?
    private var returnTask: Task<Void, Never>?
    private var applyTask: Task<Void, Never>?
    private var hudTask: Task<Void, Never>?
    private var settled = false
    private var suppressHide = false
    private var loadedFamilies: Set<String> = []
    private let haptic = UISelectionFeedbackGenerator()

    init(book: LocalBook, library: LibraryStore, fonts: FontStore) {
        self.book = book
        self.library = library
        self.fonts = fonts
        progress = book.progress
        super.init()
    }

    // MARK: Opening

    func load() async {
        do {
            let url = library.fileURL(for: book)
            let pub = try await ReadiumEnv.shared.open(url)
            positions = (try? await pub.positions().get()) ?? []
            let index = PositionIndex(publication: pub, positions: positions)
            self.index = index
            let fresh = ProcessInfo.processInfo.arguments.contains("-freshReaderPrefs")   // UI tests always open at the start
            let start = fresh ? nil : (lastLocator ?? book.locator.flatMap { try? Locator(jsonString: $0) })

            switch book.format.lowercased() {
            case "pdf":
                guard let doc = PDFKit.PDFDocument(url: url) else { throw ReadiumError.unsupported }
                pdf = doc
                source = FlatSource(kind: .pdf(doc), index: index)
            case "cbz":
                source = FlatSource(kind: .images(pub), index: index)
            default:
                loadedFamilies = Set(fonts.installed.map(\.family))
                isEPUB = true
                source = nil
            }
            publication = pub
            makeSurface(start: start)

            let links = (try? await pub.tableOfContents().get()) ?? []
            toc = Self.flatten(links, depth: 0)
            totalPages = positions.count
            indexChapters()
            if let l = start { updatePage(for: l) }
        } catch {
            self.error = (error as? LocalizedError)?.errorDescription ?? "Couldn't open this book. The file may be damaged or protected."
        }
    }

    private var wantsScroll: Bool { isEPUB && prefs.pageTurn == .scroll }

    /// Creates the page view or the scrolling view, depending on the page-turn setting, at `start`.
    private func makeSurface(start: Locator?) {
        guard let pub = publication, let index else { return }
        let vc: ReaderSurfaceViewController
        if wantsScroll {
            vc = ScrollReaderViewController(publication: pub, index: index, fonts: fonts.files(), prefs: prefs, start: start)
        } else {
            let src: PageSource = source ?? EPUBSource(publication: pub, index: index, fonts: fonts.files())
            vc = PagedReaderViewController(source: src, prefs: prefs, start: start)
        }
        vc.delegate = self
        surface = vc
        navigatorVC = vc
    }

    /// After installing a font while reading: open the book again, at the same place, so the page engine can use it.
    func reloadIfFontsChanged() async {
        guard isEPUB, Set(fonts.installed.map(\.family)) != loadedFamilies else { return }
        navigatorVC = nil; surface = nil; settled = false
        await load()
    }

    private static func flatten(_ links: [ReadiumShared.Link], depth: Int) -> [TOCEntry] {
        links.flatMap { l -> [TOCEntry] in
            let own = (l.title?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.isEmpty ? nil : $0 }
                .map { [TOCEntry(title: $0, depth: depth, link: l)] } ?? []
            return own + flatten(l.children, depth: depth + 1)
        }
    }

    // MARK: Chapters

    private func indexChapters() {
        chapterMarks = []; pdfChapterMarks = []
        for e in toc {
            if !isEPUB, let r = e.link.href.range(of: "page=") {
                let digits = e.link.href[r.upperBound...].prefix { $0.isNumber }
                if let n = Int(digits) { pdfChapterMarks.append((n, e.title)) }
            } else if let o = index?.section(ofHref: e.link.href) {
                chapterMarks.append((o, e.title))
            }
        }
        chapterMarks.sort { $0.order < $1.order }
        pdfChapterMarks.sort { $0.page < $1.page }
    }

    private func chapterTitle(forPage page: Int) -> String {
        guard page >= 1, page <= positions.count else { return "" }
        if !isEPUB { return pdfChapterMarks.last(where: { $0.page <= page })?.title ?? "" }
        let order = index?.section(ofHref: positions[page - 1].href.string) ?? 0
        return chapterMarks.last(where: { $0.order <= order })?.title ?? ""
    }

    // MARK: Pages

    /// The page number for a location, from the same list the scrubber uses so the two always agree.
    private func page(for l: Locator) -> Int {
        if let p = l.locations.position, p >= 1 { return totalPages > 0 ? min(p, totalPages) : p }
        guard !positions.isEmpty else { return 0 }
        let prog = l.locations.progression ?? 0
        var best: Int?
        for (i, p) in positions.enumerated() where p.href == l.href {
            if (p.locations.progression ?? 0) <= prog + 0.0001 { best = i }
        }
        if let best { return best + 1 }
        let total = l.locations.totalProgression ?? progress
        return max(1, min(positions.count, Int((total * Double(positions.count)).rounded(.down)) + 1))
    }

    private func updatePage(for l: Locator) {
        let p = page(for: l)
        if p != currentPage { currentPage = p }
    }

    // MARK: Scrubbing

    func beginScrub() { scrubbing = true; scrubPage = max(1, currentPage); refreshPreview(); haptic.prepare() }

    func scrub(to page: Int) {
        let p = max(1, min(max(totalPages, 1), page))
        guard p != scrubPage else { return }
        scrubPage = p
        refreshPreview()
        haptic.selectionChanged()
    }

    func endScrub() {
        let target = scrubPage
        scrubbing = false; previewImage = nil
        guard totalPages > 0, target != currentPage, target >= 1, target <= positions.count else { return }
        if returnLocator == nil || returnPage == nil { returnLocator = lastLocator; returnPage = currentPage > 0 ? currentPage : nil }
        scheduleReturnExpiry()
        suppressHide = true
        let l = positions[target - 1]
        Task { await surface?.go(to: l) }
    }

    /// "Back to page N" after a long jump, like Kindle.
    func goBack() {
        guard let l = returnLocator else { return }
        returnLocator = nil; returnPage = nil
        suppressHide = true
        Task { await surface?.go(to: l) }
    }

    private func scheduleReturnExpiry() {
        returnTask?.cancel()
        returnTask = Task {
            try? await Task.sleep(nanoseconds: 12_000_000_000)
            if !Task.isCancelled { returnPage = nil; returnLocator = nil }
        }
    }

    private func refreshPreview() {
        previewTitle = chapterTitle(forPage: scrubPage)
        guard let pdf else { previewImage = nil; return }
        let key = NSNumber(value: scrubPage)
        if let c = thumbs.object(forKey: key) { previewImage = c; return }
        if let page = pdf.page(at: scrubPage - 1) {
            let img = page.thumbnail(of: CGSize(width: 150, height: 210), for: .cropBox)
            thumbs.setObject(img, forKey: key)
            previewImage = img
        }
    }

    // MARK: Chrome, contents, appearance

    func toggleChrome() { withAnimation(.snappy(duration: 0.25)) { chrome.toggle() } }

    func go(to entry: TOCEntry) {
        withAnimation(.snappy) { chrome = false }
        Task { await surface?.go(to: entry.link) }
    }

    /// Applies the current settings. Calls are merged so dragging a slider stays smooth.
    func applyPrefs() {
        prefs.save()
        applyTask?.cancel()
        applyTask = Task {
            try? await Task.sleep(nanoseconds: 150_000_000)
            guard !Task.isCancelled else { return }
            if wantsScroll != (surface is ScrollReaderViewController) {
                if !wantsScroll, isEPUB { source = nil }
                settled = false
                makeSurface(start: lastLocator)
            } else {
                surface?.apply(prefs)
            }
        }
    }

    // MARK: Pager callbacks

    func surface(_ s: ReaderSurfaceViewController, didSettleOn locator: Locator) {
        lastLocator = locator
        let p = locator.locations.totalProgression ?? progress
        progress = p
        updatePage(for: locator)
        if let t = locator.title, !t.isEmpty { chapter = t }
        if currentPage > 0 { let c = chapterTitle(forPage: currentPage); if !c.isEmpty { chapter = c } }
        library.saveProgress(book.id, progress: p, locator: try? locator.jsonString())
        if settled, chrome, !scrubbing, !suppressHide { withAnimation(.snappy(duration: 0.25)) { chrome = false } }
        suppressHide = false
        settled = true
    }

    func surfaceDidTapCenter(_ s: ReaderSurfaceViewController) { toggleChrome() }

    func surfaceDidSwipeDown(_ s: ReaderSurfaceViewController) {
        guard !chrome else { return }
        withAnimation(.snappy(duration: 0.25)) { chrome = true }
    }

    /// Following a footnote or contents link: remember where you were so "Back to page N" can return.
    func surfaceWillFollowLink(_ s: ReaderSurfaceViewController) {
        if returnLocator == nil || returnPage == nil { returnLocator = lastLocator; returnPage = currentPage > 0 ? currentPage : nil }
        scheduleReturnExpiry()
        suppressHide = true
    }

    /// Pinch to resize the text, like Kindle. Only EPUBs have adjustable text.
    private func pinchedSize(_ scale: CGFloat) -> Double {
        min(3.0, max(0.5, (prefs.fontSize * Double(scale) / 0.05).rounded() * 0.05))
    }

    func surface(_ s: ReaderSurfaceViewController, isPinchingBy scale: CGFloat) {
        guard isEPUB else { return }
        sizeHUDTask?.cancel()
        sizeHUD = pinchedSize(scale)
    }

    func surface(_ s: ReaderSurfaceViewController, didPinchBy scale: CGFloat) {
        guard isEPUB else { return }
        prefs.fontSize = pinchedSize(scale)
        sizeHUD = prefs.fontSize
        sizeHUDTask?.cancel()
        sizeHUDTask = Task {
            try? await Task.sleep(nanoseconds: 1_200_000_000)
            if !Task.isCancelled { withAnimation { sizeHUD = nil } }
        }
        applyPrefs()
    }

    func surface(_ s: ReaderSurfaceViewController, didChangeBrightness level: CGFloat) {
        brightnessHUD = level
        hudTask?.cancel()
        hudTask = Task {
            try? await Task.sleep(nanoseconds: 900_000_000)
            if !Task.isCancelled { withAnimation { brightnessHUD = nil } }
        }
    }
}
