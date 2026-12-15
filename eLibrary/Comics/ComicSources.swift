import Foundation
import PDFKit
import UIKit

/// CBZ: a ZIP full of page images.
final class ZipComicSource: ComicSource {
    private let zip: MiniZip.Reader
    private let pages: [MiniZip.Entry]
    private let info: MiniZip.Entry?

    var pageCount: Int { pages.count }

    init(url: URL) throws {
        guard let z = try? MiniZip.Reader(url: url) else { throw ComicError.unreadable }
        let files = z.entries.filter(\.isFile)
        pages = files.filter { ArchiveNames.isPage($0.path) }.sorted { ArchiveNames.sortKey($0.path, $1.path) }
        info = files.first { ArchiveNames.isComicInfo($0.path) }
        if pages.isEmpty { throw ComicError.noPages }
        zip = z
    }

    func metadataXML() -> Data? { info.flatMap { try? zip.data(for: $0) } }

    func pageData(at index: Int) throws -> Data {
        guard index >= 0 && index < pages.count else { throw ComicError.noPages }
        return try zip.data(for: pages[index])
    }
}

/// PDFs read as comics. Pages are drawn on demand at the size asked for.
final class PDFComicSource: ComicSource {
    private let document: PDFKit.PDFDocument
    private let lock = NSLock()

    var pageCount: Int { document.pageCount }

    init(url: URL) throws {
        guard let doc = PDFKit.PDFDocument(url: url), doc.pageCount > 0 else { throw ComicError.unreadable }
        document = doc
    }

    func metadataXML() -> Data? { nil }
    func pageData(at index: Int) throws -> Data { throw ComicError.unsupported("PDF pages are drawn directly.") }

    func pageImage(at index: Int, maxPixel: CGFloat) -> CGImage? {
        lock.lock(); defer { lock.unlock() }
        guard let page = document.page(at: index) else { return nil }
        let box = page.bounds(for: .mediaBox)
        var w = box.width, h = box.height
        if page.rotation % 180 != 0 { swap(&w, &h) }
        if w < 1 || h < 1 { return nil }
        let s = maxPixel / max(w, h)
        return page.thumbnail(of: CGSize(width: (w * s).rounded(), height: (h * s).rounded()), for: .mediaBox).cgImage
    }
}
