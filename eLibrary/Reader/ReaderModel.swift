import SwiftUI
import ReadiumShared
import ReadiumNavigator

struct TOCEntry: Identifiable { let id = UUID(); let title: String; let depth: Int; let link: ReadiumShared.Link }

/// Opens a book and drives the Readium navigator. The SwiftUI chrome observes this.
@MainActor
final class ReaderModel: NSObject, ObservableObject, EPUBNavigatorDelegate, PDFNavigatorDelegate {
    let book: LocalBook
    private let library: LibraryStore

    @Published var navigatorVC: UIViewController?
    @Published var chrome = true
    @Published var progress: Double
    @Published var chapter = ""
    @Published var toc: [TOCEntry] = []
    @Published var error: String?
    @Published var prefs = ReaderPrefs.load()
    @Published var isEPUB = false

    private var publication: Publication?
    private var epubNav: EPUBNavigatorViewController?
    private var nav: Navigator?
    private var adapter: DirectionalNavigationAdapter?
    private var settled = false

    init(book: LocalBook, library: LibraryStore) {
        self.book = book
        self.library = library
        progress = book.progress
        super.init()
    }

    func load() async {
        do {
            let pub = try await ReadiumEnv.shared.open(library.fileURL(for: book))
            publication = pub
            let start = book.locator.flatMap { try? Locator(jsonString: $0) }
            let vc: UIViewController & Navigator
            if book.format.lowercased() == "pdf" {
                vc = try PDFNavigatorViewController(publication: pub, initialLocation: start, config: .init(), delegate: self)
            } else {
                let cfg = EPUBNavigatorViewController.Configuration(
                    preferences: prefs.epub(),
                    contentInset: [.compact: (top: 48, bottom: 40), .regular: (top: 64, bottom: 44)]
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
            toc = await Self.flatten((try? await pub.tableOfContents().get()) ?? [], depth: 0)
        } catch {
            self.error = (error as? LocalizedError)?.errorDescription ?? "Couldn't open this book. The file may be damaged or protected."
        }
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

    func toggleChrome() { withAnimation(.snappy(duration: 0.25)) { chrome.toggle() } }

    func go(to entry: TOCEntry) {
        guard let nav else { return }
        withAnimation(.snappy) { chrome = false }
        Task { _ = await nav.go(to: entry.link, options: NavigatorGoOptions(animated: false)) }
    }

    func applyPrefs() {
        prefs.save()
        navigatorVC?.view.backgroundColor = prefs.look.bg
        epubNav?.submitPreferences(prefs.epub())
    }

    // MARK: Navigator delegates

    func navigator(_ navigator: Navigator, locationDidChange locator: Locator) {
        let p = locator.locations.totalProgression ?? progress
        progress = p
        if let t = locator.title, !t.isEmpty { chapter = t }
        library.saveProgress(book.id, progress: p, locator: try? locator.jsonString())
        if settled, chrome { withAnimation(.snappy(duration: 0.25)) { chrome = false } }
        settled = true
    }

    func navigator(_ navigator: Navigator, presentError error: NavigatorError) {
        self.error = "This book couldn't be displayed."
    }
}
