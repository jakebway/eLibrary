import Combine
import Foundation
import ReadiumNavigator
import ReadiumShared
import UIKit

/// Drives a Readium navigator (EPUB, PDF, CBZ) and publishes plain values for the SwiftUI reader screen.
/// This file deliberately doesn't import SwiftUI: Readium has its own `Color` and `Theme` types.
@MainActor
final class ReaderEngine: NSObject, ObservableObject {
    @Published var progress: Double = 0
    @Published var chapter: String = ""
    @Published var pageText: String = ""
    @Published var toc: [TOCEntry] = []
    @Published var ready = false
    @Published var failure: String?
    @Published var isPDF = false

    var onCenterTap: (() -> Void)?
    let container = UIViewController()
    let bookId: String

    private let fileURL: URL
    private let savedLocator: String?
    private var publication: Publication?
    private var navigator: (UIViewController & VisualNavigator)?
    private var tocLinks: [Link] = []
    private var positionCount = 0
    private var adapter: DirectionalNavigationAdapter?
    private var tapToken: InputObservableToken?

    init(book: LocalBook) {
        bookId = book.id
        fileURL = book.fileURL
        savedLocator = book.locator
        progress = book.progress
        super.init()
        container.view.backgroundColor = .clear
    }

    func load(prefs: ReaderPrefs) async {
        guard publication == nil else { return }
        do {
            let pub = try await ReadiumService.shared.open(fileURL)
            publication = pub
            let start = savedLocator.flatMap { try? Locator(jsonString: $0) }
            let nav: UIViewController & VisualNavigator
            if pub.conforms(to: .pdf) {
                isPDF = true
                let pdf = try PDFNavigatorViewController(publication: pub, initialLocation: start,
                                                         config: .init(preferences: Self.pdfPrefs(prefs)), delegate: self)
                nav = pdf
            } else {
                let config = EPUBNavigatorViewController.Configuration(
                    preferences: Self.epubPrefs(prefs),
                    contentInset: [.compact: (top: 46, bottom: 44), .regular: (top: 60, bottom: 54)]
                )
                let epub = try EPUBNavigatorViewController(publication: pub, initialLocation: start, config: config)
                epub.delegate = self
                nav = epub
            }
            attach(nav)
            ready = true
            positionCount = ((try? await pub.positions().get()) ?? []).count
            if let links = try? await pub.tableOfContents().get() { buildTOC(links) }
            if let l = nav.currentLocation { update(with: l, save: false) }
        } catch {
            failure = (error as? LocalizedError)?.errorDescription ?? "This book couldn't be opened."
        }
    }

    private func attach(_ nav: UIViewController & VisualNavigator) {
        navigator = nav
        container.addChild(nav)
        nav.view.frame = container.view.bounds
        nav.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        nav.view.backgroundColor = .clear
        container.view.addSubview(nav.view)
        nav.didMove(toParent: container)

        // Edge taps (and swipes) turn pages; a tap in the middle shows or hides the controls.
        let a = DirectionalNavigationAdapter(
            pointerPolicy: .init(types: [.touch, .mouse], edges: .horizontal, ignoreWhileScrolling: true,
                                 minimumHorizontalEdgeSize: 60, horizontalEdgeThresholdPercent: 0.28),
            animatedTransition: true
        )
        a.bind(to: nav)
        adapter = a
        tapToken = nav.addObserver(.tap { [weak self] _ in
            self?.onCenterTap?()
            return true
        })
    }

    func close() {
        publication?.close()
    }

    // MARK: Preferences

    func apply(_ p: ReaderPrefs) {
        if let epub = navigator as? EPUBNavigatorViewController { epub.submitPreferences(Self.epubPrefs(p)) }
        if let pdf = navigator as? PDFNavigatorViewController { pdf.submitPreferences(Self.pdfPrefs(p)) }
    }

    static func epubPrefs(_ p: ReaderPrefs) -> EPUBPreferences {
        var e = EPUBPreferences()
        e.theme = p.look.isDark ? .dark : (p.look == .sepia ? .sepia : .light)
        e.backgroundColor = ReadiumNavigator.Color(rawValue: Int(p.look.bg))
        e.textColor = ReadiumNavigator.Color(rawValue: Int(p.look.fg))
        e.fontSize = p.fontSize
        e.scroll = p.scroll
        e.pageMargins = p.margins
        e.publisherStyles = p.publisherStyles
        if !p.publisherStyles {
            e.lineHeight = p.lineHeight
            e.textAlign = p.justify ? .justify : .start
            e.hyphens = p.justify
            if let f = p.font { e.fontFamily = FontFamily(rawValue: f) }
        }
        return e
    }

    static func pdfPrefs(_ p: ReaderPrefs) -> PDFPreferences {
        var d = PDFPreferences()
        d.backgroundColor = ReadiumNavigator.Color(rawValue: Int(p.look.bg))
        d.scroll = p.scroll
        d.fit = .width
        return d
    }

    // MARK: Navigation

    private func buildTOC(_ links: [Link]) {
        var flat: [(Link, Int)] = []
        func walk(_ l: [Link], _ level: Int) {
            for x in l { flat.append((x, level)); walk(x.children, level + 1) }
        }
        walk(links, 0)
        tocLinks = flat.map(\.0)
        toc = flat.enumerated().map { i, item in
            TOCEntry(id: i, title: item.0.title?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty ?? "Section \(i + 1)", level: min(item.1, 3))
        }
    }

    func go(to entry: TOCEntry) {
        guard let nav = navigator, tocLinks.indices.contains(entry.id) else { return }
        let link = tocLinks[entry.id]
        Task { _ = await nav.go(to: link, options: NavigatorGoOptions(animated: false)) }
    }

    func go(toProgress p: Double) {
        guard let nav = navigator, let pub = publication else { return }
        Task {
            if let loc = await pub.locate(progression: min(max(p, 0), 0.9999)) {
                _ = await nav.go(to: loc, options: NavigatorGoOptions(animated: false))
            }
        }
    }

    func turn(forward: Bool) {
        guard let nav = navigator else { return }
        Task { _ = forward ? await nav.goForward(options: NavigatorGoOptions(animated: true)) : await nav.goBackward(options: NavigatorGoOptions(animated: true)) }
    }

    private func update(with locator: Locator, save: Bool) {
        if let t = locator.locations.totalProgression { progress = t }
        if let title = locator.title, !title.isEmpty { chapter = title }
        if let pos = locator.locations.position, positionCount > 0 {
            pageText = "\(pos) of \(positionCount)"
        } else {
            pageText = "\(Int((progress * 100).rounded()))%"
        }
        guard save, let json = try? locator.jsonString() else { return }
        let p = progress
        Library.shared.update(bookId) { b in
            b.locator = json
            b.progress = p
            b.lastOpened = Date()
            if p >= 0.995 { b.finished = true }
        }
    }
}

extension ReaderEngine: EPUBNavigatorDelegate, PDFNavigatorDelegate {
    func navigator(_ navigator: Navigator, locationDidChange locator: Locator) {
        update(with: locator, save: true)
    }

    func navigator(_ navigator: Navigator, presentError error: NavigatorError) {
        failure = "This book can't be copied or shared."
    }
}

private extension String {
    var nilIfEmpty: String? { isEmpty ? nil : self }
}
