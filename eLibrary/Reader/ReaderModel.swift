import SwiftUI
import PDFKit
import ReadiumShared
import ReadiumNavigator

struct TOCEntry: Identifiable { let id = UUID(); let title: String; let depth: Int; let link: ReadiumShared.Link }

/// Opens a book and drives the Readium navigator. The SwiftUI chrome observes this.
@MainActor
final class ReaderModel: NSObject, ObservableObject, EPUBNavigatorDelegate, PDFNavigatorDelegate {
    let book: LocalBook
    private let library: LibraryStore
    private let fonts: FontStore

    @Published var navigatorVC: UIViewController?
    @Published var chrome = true
    @Published var progress: Double
    @Published var chapter = ""
    @Published var toc: [TOCEntry] = []
    @Published var error: String?
    @Published var prefs = ReaderPrefs.load()
    @Published var isEPUB = false

    // Pages (Readium "positions": the same numbering on every device) and the scrubber
    @Published private(set) var totalPages = 0
    @Published private(set) var currentPage = 0
    @Published private(set) var scrubbing = false
    @Published private(set) var scrubPage = 1
    @Published private(set) var previewTitle = ""
    @Published private(set) var previewImage: UIImage?
    @Published private(set) var returnPage: Int?

    private var publication: Publication?
    private var epubNav: EPUBNavigatorViewController?
    private var nav: Navigator?
    private var adapter: DirectionalNavigationAdapter?
    private var settled = false
    private var lastLocator: Locator?
    private var returnLocator: Locator?
    private var returnTask: Task<Void, Never>?
    private var applyTask: Task<Void, Never>?
    private var positions: [Locator] = []
    private var readingIndex: [String: Int] = [:]
    private var chapterMarks: [(order: Int, title: String)] = []
    private var pdfChapterMarks: [(page: Int, title: String)] = []
    private var pdf: PDFKit.PDFDocument?
    private var thumbs = NSCache<NSNumber, UIImage>()
    private let haptic = UISelectionFeedbackGenerator()
    private var loadedFamilies: Set<String> = []
    private var suppressHide = false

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
            let pub = try await ReadiumEnv.shared.open(library.fileURL(for: book))
            publication = pub
            let start = lastLocator ?? book.locator.flatMap { try? Locator(jsonString: $0) }
            let vc: UIViewController & Navigator
            if book.format.lowercased() == "pdf" {
                vc = try PDFNavigatorViewController(publication: pub, initialLocation: start, config: .init(), delegate: self)
                pdf = PDFKit.PDFDocument(url: library.fileURL(for: book))
            } else {
                loadedFamilies = Set(fonts.installed.map(\.family))
                let cfg = EPUBNavigatorViewController.Configuration(
                    preferences: prefs.epub(),
                    contentInset: [.compact: (top: 48, bottom: 40), .regular: (top: 64, bottom: 44)],
                    fontFamilyDeclarations: fonts.declarations()
                )
                let e = try EPUBNavigatorViewController(publication: pub, initialLocation: start, config: cfg)
                e.delegate = self
                epubNav = e
                isEPUB = true
                vc = e
            }
            vc.view.backgroundColor = prefs.look.bg
            nav = vc
            wireInput(vc)
            navigatorVC = vc

            let links = (try? await pub.tableOfContents().get()) ?? []
            toc = Self.flatten(links, depth: 0)
            positions = (try? await pub.positions().get()) ?? []
            totalPages = positions.count
            indexChapters(pub)
            if let l = lastLocator ?? start { updatePage(for: l) }
        } catch {
            self.error = (error as? LocalizedError)?.errorDescription ?? "Couldn't open this book. The file may be damaged or protected."
        }
    }

    /// After installing a font while reading: rebuild the page view (same place) so the new font can be used.
    func reloadIfFontsChanged() async {
        guard isEPUB, Set(fonts.installed.map(\.family)) != loadedFamilies else { return }
        navigatorVC = nil; epubNav = nil; nav = nil; adapter = nil; settled = false
        await load()
    }

    private func wireInput(_ vc: UIViewController & Navigator) {
        guard let visual = vc as? VisualNavigator else { return }
        let a = DirectionalNavigationAdapter(pointerPolicy: .init(types: [.mouse, .touch], horizontalEdgeThresholdPercent: 0.28), animatedTransition: true)
        a.bind(to: visual)
        adapter = a
        visual.addObserver(.activate { [weak self] _ in
            self?.toggleChrome()
            return true
        })
    }

    private static func flatten(_ links: [ReadiumShared.Link], depth: Int) -> [TOCEntry] {
        links.flatMap { l -> [TOCEntry] in
            let own = (l.title?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.isEmpty ? nil : $0 }
                .map { [TOCEntry(title: $0, depth: depth, link: l)] } ?? []
            return own + flatten(l.children, depth: depth + 1)
        }
    }

    // MARK: Chapters

    private static func base(_ href: String) -> String { String(href.split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false).first ?? "") }

    private func indexChapters(_ pub: Publication) {
        readingIndex = [:]
        for (i, l) in pub.readingOrder.enumerated() { readingIndex[Self.base(l.href)] = i }
        chapterMarks = []; pdfChapterMarks = []
        for e in toc {
            if !isEPUB, let r = e.link.href.range(of: "page=") {
                let digits = e.link.href[r.upperBound...].prefix { $0.isNumber }
                if let n = Int(digits) { pdfChapterMarks.append((n, e.title)) }
            } else if let o = readingIndex[Self.base(e.link.href)] {
                chapterMarks.append((o, e.title))
            }
        }
        chapterMarks.sort { $0.order < $1.order }
        pdfChapterMarks.sort { $0.page < $1.page }
    }

    private func chapterTitle(forPage page: Int) -> String {
        guard page >= 1, page <= positions.count else { return "" }
        if !isEPUB { return pdfChapterMarks.last(where: { $0.page <= page })?.title ?? "" }
        let order = readingIndex[Self.base(positions[page - 1].href.string)] ?? 0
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
        guard totalPages > 0, target != currentPage, target >= 1, target <= positions.count, let nav else { return }
        if returnLocator == nil || returnPage == nil { returnLocator = lastLocator; returnPage = currentPage > 0 ? currentPage : nil }
        scheduleReturnExpiry()
        suppressHide = true
        Task { _ = await nav.go(to: positions[target - 1], options: NavigatorGoOptions(animated: false)) }
    }

    /// "Back to page N" after a long jump, like Kindle.
    func goBack() {
        guard let l = returnLocator, let nav else { return }
        returnLocator = nil; returnPage = nil
        Task { _ = await nav.go(to: l, options: NavigatorGoOptions(animated: false)) }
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
        guard let nav else { return }
        withAnimation(.snappy) { chrome = false }
        Task { _ = await nav.go(to: entry.link, options: NavigatorGoOptions(animated: false)) }
    }

    /// Applies the current settings. Calls are merged so dragging a slider stays smooth.
    func applyPrefs() {
        prefs.save()
        navigatorVC?.view.backgroundColor = prefs.look.bg
        applyTask?.cancel()
        applyTask = Task {
            try? await Task.sleep(nanoseconds: 120_000_000)
            if !Task.isCancelled { epubNav?.submitPreferences(prefs.epub()) }
        }
    }

    // MARK: Navigator delegates

    func navigator(_ navigator: Navigator, locationDidChange locator: Locator) {
        lastLocator = locator
        let p = locator.locations.totalProgression ?? progress
        progress = p
        updatePage(for: locator)
        if let t = locator.title, !t.isEmpty { chapter = t }
        else if currentPage > 0 { let c = chapterTitle(forPage: currentPage); if !c.isEmpty { chapter = c } }
        library.saveProgress(book.id, progress: p, locator: try? locator.jsonString())
        if settled, chrome, !scrubbing, !suppressHide { withAnimation(.snappy(duration: 0.25)) { chrome = false } }
        suppressHide = false
        settled = true
    }

    func navigator(_ navigator: Navigator, presentError error: NavigatorError) {
        self.error = "This book couldn't be displayed."
    }
}
