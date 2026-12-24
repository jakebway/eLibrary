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
    /// False while an EPUB's chapters are still being measured: book-wide page numbers are estimates until then, so
    /// the reader shows the page within the chapter instead (always exact).
    @Published private(set) var pagesExact = true
    @Published private(set) var chapterPage = 0
    @Published private(set) var chapterPages = 0
    /// UI tests only (-pageDebug).
    @Published private(set) var pageDebug = ""

    // Bookmarks, look-up and time left
    @Published private(set) var bookmarks: [PageMark] = []
    @Published private(set) var highlights: [BookHighlight] = []
    /// The highlight whose note and colour are being edited.
    @Published var editingHighlight: BookHighlight?
    /// The editor was opened by Note (so it starts in the note field).
    private(set) var editingHighlightWantsNote = false
    @Published var lookup: LookupWord?
    /// What the progress readout shows: 0 = page, 1 = time left in the chapter, 2 = time left in the book. Tap to change.
    @Published var progressMode = UserDefaults.standard.integer(forKey: "readerProgressMode") {
        didSet { UserDefaults.standard.set(progressMode, forKey: "readerProgressMode") }
    }
    /// Seconds you take per page (a Readium position), learned from your own page turns and shared by every book.
    private var secondsPerPage: Double = {
        let v = UserDefaults.standard.double(forKey: "readerSecondsPerPage")
        return v > 0 ? v : 40
    }()
    private var lastTurn: (date: Date, page: Int)?

    private var surface: ReaderSurfaceViewController?
    private var publication: Publication?
    private var source: PageSource?
    private var positions: [Locator] = []
    /// Readium's own fixed-size positions. Only used until the page engine has laid chapters out (and for scrolling mode).
    private var basePositions: [Locator] = []
    private var epubSource: EPUBSource?
    private var tableSig = ""
    private var tableTask: Task<Void, Never>?
    /// For each chapter: the index of its first page in `positions`, and how many pages it has.
    private var sectionFirst: [Int] = []
    private var sectionCounts: [Int] = []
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
        bookmarks = book.bookmarks ?? []
        highlights = book.highlights ?? []
        super.init()
    }

    // MARK: Opening

    func load() async {
        do {
            var url = library.fileURL(for: book)
            // Plain text has no reader of its own: it is turned into an EPUB once (kept in Caches) and read as one.
            if book.format.lowercased() == "txt" { url = try await Self.epubCopy(ofText: url, book: book) }
            let pub = try await ReadiumEnv.shared.open(url)
            positions = (try? await pub.positions().get()) ?? []
            basePositions = positions
            let index = PositionIndex(publication: pub, positions: positions)
            self.index = index
            let fresh = ProcessInfo.processInfo.arguments.contains("-freshReaderPrefs")   // UI tests always open at the start
            let start = fresh ? nil : (lastLocator ?? book.locator.flatMap { try? Locator(jsonString: $0) })

            switch book.format.lowercased() {
            case "pdf":
                guard let doc = PDFKit.PDFDocument(url: url) else { throw ReadiumError.unsupported }
                pdf = doc
                source = FlatSource(pdf: doc, index: index)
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
            placeBookmarks()
            if let l = start { updatePage(for: l) }
        } catch {
            self.error = (error as? LocalizedError)?.errorDescription ?? "Couldn't open this book. The file may be damaged or protected."
        }
    }

    private static func epubCopy(ofText url: URL, book: LocalBook) async throws -> URL {
        let dir = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("text-books", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let out = dir.appendingPathComponent(book.id + ".epub")
        let srcDate = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast
        let outDate = (try? out.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast
        if FileManager.default.fileExists(atPath: out.path), outDate >= srcDate { return out }
        let made = try await Converter.convert(url, from: "txt", to: "epub", title: book.title, author: book.author)
        try? FileManager.default.removeItem(at: out)
        try FileManager.default.moveItem(at: made, to: out)
        return out
    }

    private var wantsScroll: Bool { isEPUB && prefs.pageTurn == .scroll }

    /// Creates the page view or the scrolling view, depending on the page-turn setting, at `start`.
    private func makeSurface(start: Locator?) {
        guard let pub = publication, let index else { return }
        let vc: ReaderSurfaceViewController
        if wantsScroll {
            if epubSource != nil { epubSource = nil; positions = basePositions; totalPages = positions.count; tableSig = "" }
            pagesExact = true
            vc = ScrollReaderViewController(publication: pub, index: index, fonts: fonts.files(), prefs: prefs, start: start)
        } else {
            let src: PageSource = source ?? EPUBSource(publication: pub, index: index, fonts: fonts.files())
            epubSource = src as? EPUBSource
            epubSource?.cacheID = book.id
            epubSource?.onMeasured = { [weak self] in self?.pagesMeasured() }
            vc = PagedReaderViewController(source: src, prefs: prefs, start: start)
        }
        vc.delegate = self
        vc.setHighlights(highlights)
        surface = vc
        navigatorVC = vc
    }

    /// Chapters are measured one after another in the background; the page numbers are redone a few times a second at most.
    private func pagesMeasured() {
        guard tableTask == nil else { return }
        tableTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 300_000_000)
            guard let self else { return }
            tableTask = nil
            refreshPageTable()
            if let l = lastLocator { updatePage(for: l) }
        }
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
        if epubSource == nil, let p = l.locations.position, p >= 1 { return totalPages > 0 ? min(p, totalPages) : p }
        guard !positions.isEmpty else { return 0 }
        let prog = l.locations.progression ?? 0
        var best: Int?
        // With our own page table the chapter's pages are known: look only there.
        var range = positions.indices
        if epubSource != nil, !tableSig.isEmpty, let s = index?.section(ofHref: l.href.string), s < sectionFirst.count {
            range = sectionFirst[s]..<(sectionFirst[s] + sectionCounts[s])
        }
        for i in range where range.count < positions.count || positions[i].href == l.href {
            let p = positions[i]
            if (p.locations.progression ?? 0) <= prog + (epubSource == nil ? 0.0001 : 0.000001) { best = i }
        }
        if let best { return best + 1 }
        let total = l.locations.totalProgression ?? progress
        return max(1, min(positions.count, Int((total * Double(positions.count)).rounded(.down)) + 1))
    }

    /// Numbers an EPUB's pages by the pages you actually turn, so one swipe is always one page. Chapters not laid out yet
    /// are estimated from their length and corrected as they are reached.
    private func refreshPageTable() {
        guard isEPUB, let e = epubSource, let index else { return }
        let snap = e.layoutSnapshot()
        let sig = snap.counts.sorted { $0.key < $1.key }
            .map { "\($0.key):\($0.value):\(Int((snap.starts[$0.key]?.reduce(0, +) ?? 0) * 1000))" }.joined(separator: ",")
        guard sig != tableSig, !snap.counts.isEmpty else { return }
        tableSig = sig
        var weight = [Int: Int]()
        for p in basePositions { if let s = index.section(ofHref: p.href.string) { weight[s, default: 0] += 1 } }
        let known = snap.counts.keys
        let knownPages = known.reduce(0) { $0 + (snap.counts[$1] ?? 0) }
        let knownWeight = known.reduce(0) { $0 + max(1, weight[$1] ?? 1) }
        let k = knownWeight > 0 ? Double(knownPages) / Double(knownWeight) : 1
        let sections = index.readingOrder.count
        let counts = (0..<sections).map { snap.counts[$0] ?? max(1, Int((Double(max(1, weight[$0] ?? 1)) * k).rounded())) }
        let total = max(1, counts.reduce(0, +))
        sectionCounts = counts
        var first = 0
        sectionFirst = counts.map { c in defer { first += c }; return first }
        pagesExact = snap.counts.count >= sections
        var list: [Locator] = []
        list.reserveCapacity(total)
        for s in 0..<sections {
            let link = index.readingOrder[s]
            let st = snap.starts[s]
            for p in 0..<counts[s] {
                let pr = (st != nil && p < st!.count) ? st![p] : Double(p) / Double(counts[s])
                list.append(Locator(href: link.url(), mediaType: link.mediaType ?? .xhtml, title: link.title,
                                    locations: .init(progression: pr, totalProgression: Double(list.count) / Double(total), position: list.count + 1)))
            }
        }
        positions = list
        totalPages = list.count
        placeBookmarks()
        if ProcessInfo.processInfo.arguments.contains("-pageDebug") {
            pageDebug = "counts=" + counts.map(String.init).joined(separator: ",") + " log=" + e.debugLog.joined(separator: " ")
        }
    }

    /// The page within its chapter, for the footer while book-wide numbers are still estimates.
    private func updateChapterPage(_ page: Int) {
        guard epubSource != nil, page >= 1, page <= positions.count, let s = index?.section(ofHref: positions[page - 1].href.string),
              s < sectionFirst.count else { chapterPage = 0; chapterPages = 0; return }
        chapterPage = page - sectionFirst[s]
        chapterPages = sectionCounts[s]
    }

    private func updatePage(for l: Locator) {
        let p = page(for: l)
        if p != currentPage { currentPage = p }
        updateChapterPage(p)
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
        rememberPlace()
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

    /// Before a long jump: keep where you were, so "Back to page N" can return there.
    private func rememberPlace() {
        if returnLocator == nil || returnPage == nil { returnLocator = lastLocator; returnPage = currentPage > 0 ? currentPage : nil }
        scheduleReturnExpiry()
        suppressHide = true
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
        refreshPageTable()
        if let e = epubSource, let s = index?.section(ofHref: locator.href.string) { e.measureAll(from: s) }
        updatePage(for: locator)
        if let t = locator.title, !t.isEmpty { chapter = t }
        if currentPage > 0 { let c = chapterTitle(forPage: currentPage); if !c.isEmpty { chapter = c } }
        // The last page is the end of the book. (Its own share, say 39/40, would leave a short book "98% read" for ever.)
        let atEnd = pagesExact && totalPages > 1 && currentPage == totalPages
        progress = atEnd ? 1 : locator.locations.totalProgression ?? progress
        let read = learnSpeed()
        library.saveProgress(book.id, progress: progress, locator: try? locator.jsonString(), seconds: read?.seconds ?? 0, left: read?.left)
        if settled, chrome, !scrubbing, !suppressHide { withAnimation(.snappy(duration: 0.25)) { chrome = false } }
        suppressHide = false
        settled = true
    }

    func surfaceDidTapCenter(_ s: ReaderSurfaceViewController) { toggleChrome() }

    func surface(_ s: ReaderSurfaceViewController, lookUp word: String) { lookup = LookupWord(text: word) }

    /// Following a footnote or contents link: remember where you were so "Back to page N" can return.
    func surfaceWillFollowLink(_ s: ReaderSurfaceViewController) {
        rememberPlace()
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

    func surface(_ s: ReaderSurfaceViewController, didPinchBy scale: CGFloat) -> Bool {
        guard isEPUB else { return false }
        prefs.fontSize = pinchedSize(scale)
        sizeHUD = prefs.fontSize
        sizeHUDTask?.cancel()
        sizeHUDTask = Task {
            try? await Task.sleep(nanoseconds: 1_200_000_000)
            if !Task.isCancelled { withAnimation { sizeHUD = nil } }
        }
        applyPrefs()
        return true
    }

    func surface(_ s: ReaderSurfaceViewController, didChangeBrightness level: CGFloat) {
        brightnessHUD = level
        hudTask?.cancel()
        hudTask = Task {
            try? await Task.sleep(nanoseconds: 900_000_000)
            if !Task.isCancelled { withAnimation { brightnessHUD = nil } }
        }
    }

    // MARK: Time left and reading time

    /// Every turn adds the time since the last one to the book (capped, so a book left open overnight doesn't count),
    /// and a steady forward turn teaches the app how fast you read, like Kindle's "time left".
    private func learnSpeed() -> (seconds: Double, left: Double?)? {
        let now = Date()
        defer { lastTurn = (now, currentPage) }
        guard let last = lastTurn, !scrubbing else { return nil }
        let dt = now.timeIntervalSince(last.date)
        let pages = currentPage - last.page
        if pages >= 1, pages <= 3, dt > 3, dt < 600 {
            secondsPerPage = secondsPerPage * 0.9 + (dt / Double(pages)) * 0.1
            UserDefaults.standard.set(secondsPerPage, forKey: "readerSecondsPerPage")
        }
        return (min(dt, 180), totalPages > 0 ? secondsLeftInBook : nil)
    }

    /// Leaving the book or the app: count the time on the page you're on, which no turn has counted yet.
    func pause() {
        guard let last = lastTurn else { return }
        let dt = Date().timeIntervalSince(last.date)
        if dt > 1 { library.addReading(book.id, seconds: min(dt, 180)) }
        lastTurn = (Date(), currentPage)
        library.flush()
    }

    private var secondsLeftInBook: Double { Double(max(0, totalPages - max(currentPage, 1))) * secondsPerPage }

    /// The first page of the next chapter, or the end of the book.
    private var chapterEnd: Int {
        let page = max(currentPage, 1)
        guard page <= positions.count else { return totalPages }
        if !isEPUB { return (pdfChapterMarks.first(where: { $0.page > page })?.page).map { $0 - 1 } ?? totalPages }
        let order = index?.section(ofHref: positions[page - 1].href.string) ?? 0
        guard let next = chapterMarks.first(where: { $0.order > order }) else { return totalPages }
        if epubSource != nil, !tableSig.isEmpty, next.order < sectionFirst.count { return sectionFirst[next.order] }
        return positions.firstIndex(where: { (index?.section(ofHref: $0.href.string) ?? 0) >= next.order }) ?? totalPages
    }

    var timeLeftInChapter: String { ReadTime.text(Double(max(0, chapterEnd - max(currentPage, 1))) * secondsPerPage) + " left in chapter" }
    var timeLeftInBook: String { ReadTime.text(secondsLeftInBook) + " left in book" }

    func cycleProgressMode() { withAnimation(.snappy) { progressMode = (progressMode + 1) % 3 } }

    // MARK: Bookmarks

    /// The page each bookmark is on now. A bookmark is a place in the text: its page number changes with the text size and the
    /// screen, so the number it was made with is only a fallback.
    private var bookmarkPages: [String: Int] = [:]

    private func placeBookmarks() {
        bookmarkPages = Dictionary(bookmarks.compactMap { b in (try? Locator(jsonString: b.locator)).map { (b.id, page(for: $0)) } },
                                   uniquingKeysWith: { a, _ in a })
    }

    func page(of b: PageMark) -> Int { bookmarkPages[b.id] ?? b.page }

    var isBookmarked: Bool { currentPage > 0 && bookmarks.contains { page(of: $0) == currentPage } }

    func toggleBookmark() {
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        if isBookmarked {
            bookmarks.removeAll { page(of: $0) == currentPage }
        } else if let l = lastLocator, let json = try? l.jsonString() {
            let mark = PageMark(locator: json, page: currentPage, chapter: chapter)
            bookmarks.append(mark)
            bookmarkPages[mark.id] = currentPage
            bookmarks.sort { page(of: $0) < page(of: $1) }
        }
        library.setBookmarks(book.id, bookmarks)
    }

    func removeBookmark(_ b: PageMark) {
        bookmarks.removeAll { $0.id == b.id }
        library.setBookmarks(book.id, bookmarks)
    }

    func go(to b: PageMark) {
        guard let l = try? Locator(jsonString: b.locator) else { return }
        jump(to: l)
    }

    /// A search result: the exact match's page, with the match marked on it.
    func jump(to hit: SearchHit) {
        rememberPlace()
        if pdf != nil { Task { await surface?.go(to: hit.locator) }; return }
        Task { await surface?.go(toSearch: hit.query, near: hit.locator) }
    }

    /// A jump that offers "Back to page N", for bookmarks and search results.
    func jump(to l: Locator) {
        rememberPlace()
        Task { await surface?.go(to: l) }
    }

    // MARK: Highlights and notes

    /// The colour new highlights get: the last one you picked.
    private var highlightColor: String {
        get { UserDefaults.standard.string(forKey: "highlightColor") ?? "yellow" }
        set { UserDefaults.standard.set(newValue, forKey: "highlightColor") }
    }

    func surface(_ s: ReaderSurfaceViewController, highlight sel: TextSelection, note: Bool) {
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        // Picking text that overlaps a highlight replaces it, so highlights never pile up on the same words.
        highlights.removeAll { $0.href == sel.href && $0.start < sel.end && sel.start < $0.end }
        let h = BookHighlight(href: sel.href, start: sel.start, end: sel.end, text: sel.text, color: highlightColor, progression: sel.progression)
        highlights.append(h)
        sortHighlights()
        saveHighlights()
        if note { editingHighlightWantsNote = true; editingHighlight = h }
    }

    func surface(_ s: ReaderSurfaceViewController, didTapHighlight id: String) {
        editingHighlightWantsNote = false
        editingHighlight = highlights.first { $0.id == id }
    }

    func update(_ h: BookHighlight) {
        guard let i = highlights.firstIndex(where: { $0.id == h.id }) else { return }
        highlights[i] = h
        highlightColor = h.color
        saveHighlights()
    }

    func deleteHighlight(_ id: String) {
        highlights.removeAll { $0.id == id }
        if editingHighlight?.id == id { editingHighlight = nil }
        saveHighlights()
    }

    private func sortHighlights() {
        let order = { (h: BookHighlight) in self.index?.section(ofHref: h.href) ?? 0 }
        highlights.sort { (order($0), $0.start) < (order($1), $1.start) }
    }

    private func saveHighlights() {
        library.setHighlights(book.id, highlights)
        surface?.setHighlights(highlights)
    }

    /// Page number and chapter for the Notes list.
    func place(of h: BookHighlight) -> (page: Int, chapter: String) {
        guard let s = index?.section(ofHref: h.href), let l = index?.locator(section: s, progression: h.progression) else { return (0, "") }
        let p = page(for: l)
        return (p, chapterTitle(forPage: p))
    }

    func go(to h: BookHighlight) {
        rememberPlace()
        let fallback = index?.section(ofHref: h.href).flatMap { index?.locator(section: $0, progression: h.progression) }
        Task { await surface?.go(toHighlight: h, fallback: fallback) }
    }

    /// Everything you highlighted, as text to share or paste elsewhere.
    var notesExport: String {
        var out = "\(book.title)\(book.author.isEmpty ? "" : " — " + book.author)\n\n"
        for h in highlights {
            let where_ = place(of: h)
            out += "\u{201C}\(h.text)\u{201D}\n"
            if let n = h.note, !n.isEmpty { out += "Note: \(n)\n" }
            out += (where_.chapter.isEmpty ? "" : where_.chapter + ", ") + "page \(where_.page)\n\n"
        }
        return out
    }

    // MARK: Search in the book

    var canSearch: Bool { isEPUB || pdf != nil }

    /// Finds every match (up to 300), with a little text either side, the page and the chapter.
    func search(_ query: String) async -> [SearchHit] {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard q.count >= 2 else { return [] }
        var hits: [SearchHit] = []
        if let pdf {
            for sel in pdf.findString(q, withOptions: [.caseInsensitive, .diacriticInsensitive]).prefix(300) {
                guard let page = sel.pages.first else { continue }
                let i = pdf.index(for: page)
                let line = sel.copy() as? PDFSelection
                line?.extendForLineBoundaries()
                let text = (line?.string ?? sel.string ?? q).replacingOccurrences(of: "\n", with: " ")
                let l = i < positions.count ? positions[i] : nil
                guard let l else { continue }
                hits.append(SearchHit(locator: l, page: i + 1, chapter: chapterTitle(forPage: i + 1), snippet: Self.snippet(text, q), query: q))
            }
            return hits
        }
        guard let pub = publication, let index else { return [] }
        for (section, link) in index.readingOrder.enumerated() {
            if Task.isCancelled || hits.count >= 300 { break }
            guard let res = pub.get(link), let data = try? await res.read().get() else { continue }
            let room = 300 - hits.count
            let found = await Task.detached(priority: .userInitiated) { Self.matches(in: data, q, limit: room) }.value
            for (prog, text) in found {
                guard let l = index.locator(section: section, progression: prog) else { continue }
                let page = self.page(for: l)
                hits.append(SearchHit(locator: l, page: page, chapter: chapterTitle(forPage: page), snippet: Self.snippet(text, q), query: q))
            }
        }
        return hits
    }

    /// Where `q` appears in one chapter (0...1 of the way through it) and the text around each match.
    nonisolated private static func matches(in data: Data, _ q: String, limit: Int) -> [(Double, String)] {
        let text = plainText(String(decoding: data, as: UTF8.self))
        let total = Double(max(text.utf16.count, 1))
        var out: [(Double, String)] = []
        var from = text.startIndex
        while out.count < limit, let r = text.range(of: q, options: [.caseInsensitive, .diacriticInsensitive], range: from..<text.endIndex) {
            from = r.upperBound
            let lo = text.index(r.lowerBound, offsetBy: -40, limitedBy: text.startIndex) ?? text.startIndex
            let hi = text.index(r.upperBound, offsetBy: 60, limitedBy: text.endIndex) ?? text.endIndex
            out.append((Double(r.lowerBound.utf16Offset(in: text)) / total, String(text[lo..<hi])))
        }
        return out
    }

    /// Chapter HTML to the words you read: no head, scripts, styles or tags, entities decoded, spaces squashed.
    nonisolated private static func plainText(_ html: String) -> String {
        var t = html
        for pattern in ["(?is)<head.*?</head>", "(?is)<script.*?</script>", "(?is)<style.*?</style>", "<[^>]+>"] {
            t = t.replacingOccurrences(of: pattern, with: " ", options: .regularExpression)
        }
        for (k, v) in ["&nbsp;": " ", "&amp;": "&", "&lt;": "<", "&gt;": ">", "&quot;": "\"", "&#39;": "'", "&apos;": "'", "&rsquo;": "’", "&lsquo;": "‘", "&ldquo;": "“", "&rdquo;": "”", "&mdash;": "—", "&ndash;": "–", "&hellip;": "…"] {
            t = t.replacingOccurrences(of: k, with: v)
        }
        return t.replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
    }

    /// The snippet with the match in bold.
    private static func snippet(_ text: String, _ q: String) -> AttributedString {
        let clean = text.trimmingCharacters(in: .whitespacesAndNewlines)
        var a = AttributedString("…" + clean + "…")
        if let r = a.range(of: q, options: [.caseInsensitive, .diacriticInsensitive]) {
            a[r].font = .subheadline.weight(.bold)
            a[r].foregroundColor = Theme.accent
        }
        return a
    }
}

struct LookupWord: Identifiable { let id = UUID(); let text: String }

struct SearchHit: Identifiable {
    let id = UUID()
    let locator: Locator
    let page: Int
    let chapter: String
    let snippet: AttributedString
    let query: String
}
