import UIKit
import PDFKit
import WebKit

/// Converts books and comics on the iPhone itself, no server involved. Picked from the format chip on a book's page:
/// the book is downloaded in its own format and turned into the one you chose before it lands on the shelf.
///
/// What can become what (anything not listed has no good on-device route):
///   EPUB → PDF, TXT          PDF → EPUB, CBZ, TXT          TXT → EPUB, PDF
///   FB2 → EPUB, PDF, TXT     CBZ / CBR / CB7 → CBZ, PDF
/// RAR (CBR) and 7-Zip (CB7) can only be read, never written, so comics always convert to CBZ.
enum Converter {
    static func targets(from format: String) -> [String] {
        switch format.lowercased() {
        case "epub": return ["pdf", "txt"]
        case "pdf": return ["epub", "cbz", "txt"]
        case "txt": return ["epub", "pdf"]
        case "fb2": return ["epub", "pdf", "txt"]
        case "cbz": return ["pdf"]
        case "cbr", "cb7": return ["cbz", "pdf"]
        default: return []
        }
    }

    enum Failure: LocalizedError {
        case unsupported(String, String), empty, failed(String)
        var errorDescription: String? {
            switch self {
            case .unsupported(let a, let b): return "Can't convert \(a.uppercased()) to \(b.uppercased())."
            case .empty: return "There was nothing to convert in this file."
            case .failed(let why): return "Conversion failed: \(why)"
            }
        }
    }

    /// Returns a new file next to the temporary folder; the original is left alone.
    @MainActor
    static func convert(_ file: URL, from: String, to: String, title: String, author: String) async throws -> URL {
        let src = from.lowercased(), dst = to.lowercased()
        let out = FileManager.default.temporaryDirectory.appendingPathComponent("convert-\(UUID().uuidString).\(dst)")
        switch (src, dst) {
        case ("epub", "txt"):
            try await Task.detached {
                let book = try EPUBBook(file)
                defer { book.discard() }
                try book.plainText().write(to: out, atomically: true, encoding: .utf8)
            }.value
        case ("epub", "pdf"):
            let book = try await Task.detached { try EPUBBook(file) }.value
            defer { book.discard() }
            try await PDFPrinter.print(files: book.spineFiles, readAccess: book.root, to: out)
        case ("pdf", "txt"):
            try await Task.detached { try PDFText.text(file).write(to: out, atomically: true, encoding: .utf8) }.value
        case ("pdf", "epub"):
            try await Task.detached { try PDFText.epub(file, title: title, author: author, to: out) }.value
        case ("pdf", "cbz"), ("cbr", "cbz"), ("cb7", "cbz"):
            try await Task.detached { try ComicConvert.cbz(file, to: out) }.value
        case ("cbz", "pdf"), ("cbr", "pdf"), ("cb7", "pdf"):
            try await Task.detached { try ComicConvert.pdf(file, to: out) }.value
        case ("txt", "epub"):
            try await Task.detached {
                let text = try TextFile.read(file)
                try EPUBWriter.write(title: title, author: author, chapters: TextFile.chapters(text), to: out)
            }.value
        case ("txt", "pdf"):
            let html = try await Task.detached { try TextFile.chapters(TextFile.read(file)).map(\.html).joined() }.value
            try await PDFPrinter.print(html: [html], to: out)
        case ("fb2", "epub"), ("fb2", "txt"), ("fb2", "pdf"):
            let fb = try await Task.detached { try FB2Book(file) }.value
            if dst == "epub" {
                try await Task.detached { try EPUBWriter.write(title: fb.title ?? title, author: fb.author ?? author, chapters: fb.chapters, images: fb.images, cover: fb.cover, to: out) }.value
            } else if dst == "txt" {
                let parts = fb.chapters.map { HTMLText.plain($0.html) }
                try parts.joined(separator: "\n\n\n").write(to: out, atomically: true, encoding: .utf8)
            } else {
                // Pictures go inline as data, since the printed HTML has no folder to point at.
                var html = fb.chapters.map(\.html)
                for img in fb.images {
                    let uri = "data:\(img.type);base64,\(img.data.base64EncodedString())"
                    html = html.map { $0.replacingOccurrences(of: "src=\"images/\(XML.escape(img.name))\"", with: "src=\"\(uri)\"") }
                }
                try await PDFPrinter.print(html: html, to: out)
            }
        default:
            throw Failure.unsupported(src, dst)
        }
        let size = (try? out.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0
        guard size > 0 else { throw Failure.empty }
        return out
    }
}

// MARK: - EPUB reading

/// An EPUB unpacked to a temporary folder: its reading order (spine) as files on disk.
struct EPUBBook {
    let root: URL
    let spineFiles: [URL]

    init(_ url: URL) throws {
        let zip = try MiniZip.Reader(url: url)
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("epub-\(UUID().uuidString)", isDirectory: true)
        for e in zip.entries where e.isFile {
            let clean = e.path.split(separator: "/").filter { $0 != ".." && $0 != "." }.joined(separator: "/")
            guard !clean.isEmpty else { continue }
            let dest = dir.appendingPathComponent(clean)
            try FileManager.default.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
            try zip.data(for: e).write(to: dest)
        }
        root = dir
        let container = (try? String(contentsOf: dir.appendingPathComponent("META-INF/container.xml"), encoding: .utf8)) ?? ""
        let opfPath = XML.attribute("full-path", in: container) ?? "content.opf"
        let opfURL = dir.appendingPathComponent(opfPath)
        let opf = (try? String(contentsOf: opfURL, encoding: .utf8)) ?? ""
        var manifest: [String: String] = [:]
        for tag in XML.tags("item", in: opf) {
            if let id = XML.attribute("id", in: tag), let href = XML.attribute("href", in: tag) { manifest[id] = href }
        }
        let base = opfURL.deletingLastPathComponent()
        spineFiles = XML.tags("itemref", in: opf).compactMap { XML.attribute("idref", in: $0) }.compactMap { manifest[$0] }
            .map { base.appendingPathComponent($0.removingPercentEncoding ?? $0) }
            .filter { FileManager.default.fileExists(atPath: $0.path) }
        if spineFiles.isEmpty { throw Converter.Failure.empty }
    }

    /// Deletes the unpacked files.
    func discard() { try? FileManager.default.removeItem(at: root) }

    func plainText() -> String {
        spineFiles.compactMap { try? String(contentsOf: $0, encoding: .utf8) }
            .map { html -> String in
                let body = html.range(of: "<body", options: .caseInsensitive).map { String(html[$0.lowerBound...]) } ?? html
                return HTMLText.plain(body)
            }
            .filter { !$0.isEmpty }.joined(separator: "\n\n\n")
    }
}

// MARK: - EPUB writing

struct Chapter {
    var title: String?
    var body: String        // XHTML
    /// The heading and the text together.
    var html: String { (title.map { "<h2>\(XML.escape($0))</h2>\n" } ?? "") + body }
}

enum EPUBWriter {
    static func write(title: String, author: String, chapters: [Chapter], images: [(name: String, type: String, data: Data)] = [],
                      cover: String? = nil, to out: URL) throws {
        guard !chapters.isEmpty else { throw Converter.Failure.empty }
        let zip = try MiniZip.Writer(url: out)
        try zip.add("mimetype", data: Data("application/epub+zip".utf8))      // must be first and uncompressed
        try zip.add("META-INF/container.xml", data: Data("""
        <?xml version="1.0" encoding="UTF-8"?>
        <container version="1.0" xmlns="urn:oasis:names:tc:opendocument:xmlns:container">
        <rootfiles><rootfile full-path="OEBPS/content.opf" media-type="application/oebps-package+xml"/></rootfiles></container>
        """.utf8))
        let css = "body{font-family:serif;line-height:1.5;margin:0 4%}h1,h2{text-align:center;margin:1.5em 0 1em}p{margin:0;text-indent:1.4em}p.first,h1+p,h2+p{text-indent:0}img{max-width:100%}"
        try zip.add("OEBPS/style.css", data: Data(css.utf8))
        var items = "", spine = "", nav = ""
        for (i, ch) in chapters.enumerated() {
            let name = String(format: "ch%04d.xhtml", i + 1)
            let page = """
            <?xml version="1.0" encoding="UTF-8"?>
            <!DOCTYPE html>
            <html xmlns="http://www.w3.org/1999/xhtml" xmlns:epub="http://www.idpf.org/2007/ops"><head><meta charset="UTF-8"/><title>\(XML.escape(ch.title ?? title))</title>
            <link rel="stylesheet" type="text/css" href="style.css"/></head><body>
            \(ch.html)
            </body></html>
            """
            try zip.add("OEBPS/\(name)", data: Data(page.utf8))
            items += "<item id=\"c\(i)\" href=\"\(name)\" media-type=\"application/xhtml+xml\"/>\n"
            spine += "<itemref idref=\"c\(i)\"/>\n"
            nav += "<li><a href=\"\(name)\">\(XML.escape(ch.title ?? "Part \(i + 1)"))</a></li>\n"
        }
        for (i, img) in images.enumerated() {
            try zip.add("OEBPS/images/\(img.name)", data: img.data)
            let props = img.name == cover ? " properties=\"cover-image\"" : ""
            items += "<item id=\"i\(i)\" href=\"images/\(XML.escape(img.name))\" media-type=\"\(img.type)\"\(props)/>\n"
        }
        try zip.add("OEBPS/nav.xhtml", data: Data("""
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE html>
        <html xmlns="http://www.w3.org/1999/xhtml" xmlns:epub="http://www.idpf.org/2007/ops"><head><title>Contents</title></head>
        <body><nav epub:type="toc"><ol>\(nav)</ol></nav></body></html>
        """.utf8))
        let id = UUID().uuidString
        try zip.add("OEBPS/content.opf", data: Data("""
        <?xml version="1.0" encoding="UTF-8"?>
        <package xmlns="http://www.idpf.org/2007/opf" version="3.0" unique-identifier="uid">
        <metadata xmlns:dc="http://purl.org/dc/elements/1.1/">
        <dc:identifier id="uid">urn:uuid:\(id)</dc:identifier><dc:title>\(XML.escape(title))</dc:title>
        <dc:creator>\(XML.escape(author))</dc:creator><dc:language>en</dc:language>
        <meta property="dcterms:modified">2026-01-01T00:00:00Z</meta></metadata>
        <manifest><item id="nav" href="nav.xhtml" media-type="application/xhtml+xml" properties="nav"/>
        <item id="css" href="style.css" media-type="text/css"/>
        \(items)</manifest>
        <spine>\(spine)</spine></package>
        """.utf8))
        try zip.finish()
    }
}

// MARK: - PDF text

enum PDFText {
    static func text(_ url: URL) throws -> String {
        guard let doc = PDFKit.PDFDocument(url: url) else { throw ComicError.unreadable }
        return (0..<doc.pageCount).compactMap { doc.page(at: $0)?.string }.joined(separator: "\n\n")
    }

    /// Text PDFs become flowing chapters (by the PDF's own outline, else every 12 pages). Scanned PDFs, which have no
    /// text, become an EPUB of page pictures instead, so nothing is lost.
    static func epub(_ url: URL, title: String, author: String, to out: URL) throws {
        guard let doc = PDFKit.PDFDocument(url: url), doc.pageCount > 0 else { throw ComicError.unreadable }
        let pages = (0..<doc.pageCount).map { doc.page(at: $0)?.string ?? "" }
        let chars = pages.reduce(0) { $0 + $1.count }
        if chars / max(doc.pageCount, 1) < 80 {
            let src = try PDFComicSource(url: url)
            var imgs: [(name: String, type: String, data: Data)] = []
            var chapters: [Chapter] = []
            for i in 0..<src.pageCount {
                try autoreleasepool {
                    guard let cg = src.pageImage(at: i, maxPixel: 1800), let jpg = UIImage(cgImage: cg).jpegData(compressionQuality: 0.8) else { return }
                    let name = String(format: "p%04d.jpg", i + 1)
                    imgs.append((name, "image/jpeg", jpg))
                    chapters.append(Chapter(title: nil, body: "<div><img src=\"images/\(name)\" alt=\"\"/></div>"))
                    if i > 2000 { throw Converter.Failure.failed("too many pages") }
                }
            }
            try EPUBWriter.write(title: title, author: author, chapters: chapters, images: imgs, cover: imgs.first?.name, to: out)
            return
        }
        // Chapter starts from the outline, if there is one.
        var starts: [(page: Int, title: String)] = []
        if let root = doc.outlineRoot {
            for i in 0..<root.numberOfChildren {
                if let c = root.child(at: i), let p = c.destination?.page { starts.append((doc.index(for: p), c.label ?? "Chapter \(i + 1)")) }
            }
        }
        starts = starts.sorted { $0.page < $1.page }
        if starts.count < 2 { starts = stride(from: 0, to: doc.pageCount, by: 12).map { ($0, "Pages \($0 + 1)–\(min($0 + 12, doc.pageCount))") } }
        if starts.first?.page != 0 { starts.insert((0, title), at: 0) }
        var chapters: [Chapter] = []
        for (k, s) in starts.enumerated() {
            let end = k + 1 < starts.count ? starts[k + 1].page : doc.pageCount
            guard s.page < end else { continue }
            let body = paragraphs(pages[s.page..<end].joined(separator: "\n")).map { "<p>\(XML.escape($0))</p>" }.joined(separator: "\n")
            if !body.isEmpty { chapters.append(Chapter(title: s.title, body: body)) }
        }
        try EPUBWriter.write(title: title, author: author, chapters: chapters, to: out)
    }

    /// PDF text comes as broken lines. Lines are joined back into paragraphs; a paragraph ends at a blank line or at a
    /// short line that finishes a sentence. Hyphenated line ends are mended.
    static func paragraphs(_ text: String) -> [String] {
        var out: [String] = [], cur = ""
        let lines = text.components(separatedBy: .newlines).map { $0.trimmingCharacters(in: .whitespaces) }
        let typical = lines.map(\.count).sorted().dropFirst(lines.count / 2).first ?? 60
        for line in lines {
            if line.isEmpty { if !cur.isEmpty { out.append(cur); cur = "" }; continue }
            if line.allSatisfy(\.isNumber) { continue }                       // page numbers
            if cur.hasSuffix("-"), let f = line.first, f.isLowercase { cur.removeLast(); cur += line }
            else { cur += cur.isEmpty ? line : " " + line }
            if let last = line.last, ".!?\"”’:".contains(last), line.count < Int(Double(typical) * 0.8) { out.append(cur); cur = "" }
        }
        if !cur.isEmpty { out.append(cur) }
        return out
    }
}

// MARK: - Comics

enum ComicConvert {
    static func cbz(_ url: URL, to out: URL) throws {
        let src = try ComicOpener.open(url: url)
        let zip = try MiniZip.Writer(url: out)
        if let xml = src.metadataXML() { try zip.add("ComicInfo.xml", data: xml) }
        let isPDF = src is PDFComicSource
        for i in 0..<src.pageCount {
            try autoreleasepool {
                if !isPDF, let d = try? src.pageData(at: i) {
                    try zip.add(String(format: "%05d.%@", i + 1, ArchiveNames.pageExtension(d)), data: d)
                } else if let cg = src.pageImage(at: i, maxPixel: 2400), let jpg = UIImage(cgImage: cg).jpegData(compressionQuality: 0.85) {
                    try zip.add(String(format: "%05d.jpg", i + 1), data: jpg)
                }
            }
        }
        try zip.finish()
    }

    static func pdf(_ url: URL, to out: URL) throws {
        let src = try ComicOpener.open(url: url)
        let ctx = UIGraphicsPDFRenderer(bounds: CGRect(x: 0, y: 0, width: 612, height: 918))
        try ctx.writePDF(to: out) { c in
            for i in 0..<src.pageCount {
                autoreleasepool {
                    guard let cg = src.pageImage(at: i, maxPixel: 2400) else { return }
                    let w: CGFloat = 612, h = w * CGFloat(cg.height) / CGFloat(max(cg.width, 1))
                    let rect = CGRect(x: 0, y: 0, width: w, height: h)
                    c.beginPage(withBounds: rect, pageInfo: [:])
                    UIImage(cgImage: cg).draw(in: rect)
                }
            }
        }
    }
}

// MARK: - Plain text

enum TextFile {
    static func read(_ url: URL) throws -> String {
        let data = try Data(contentsOf: url)
        if let s = String(data: data, encoding: .utf8) { return s }
        // UTF-16 only when it says so: nearly any file "decodes" as UTF-16, into nonsense.
        if data.starts(with: [0xFF, 0xFE]) || data.starts(with: [0xFE, 0xFF]), let s = String(data: data, encoding: .utf16) { return s }
        // An older encoding: let the system work out which from the text itself.
        var guess: NSString?
        let enc = NSString.stringEncoding(for: data, encodingOptions: [.allowLossyKey: false], convertedString: &guess, usedLossyConversion: nil)
        if enc != 0, let guess { return guess as String }
        if let s = String(data: data, encoding: .windowsCP1252) ?? String(data: data, encoding: .isoLatin1) { return s }
        throw Converter.Failure.empty
    }

    /// Splits on lines that look like chapter headings ("Chapter 3", "CHAPTER III", "Part Two"), else into ~40 KB parts.
    static func chapters(_ text: String) -> [Chapter] {
        let paras = text.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n\n")
            .map { $0.replacingOccurrences(of: "\n", with: " ").trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        let heading = try? NSRegularExpression(pattern: "^(chapter|part|book|prologue|epilogue)\\b.{0,60}$", options: .caseInsensitive)
        var out: [Chapter] = [], title: String?, body = "", size = 0
        func flush() { if !body.isEmpty { out.append(Chapter(title: title, body: body)) }; body = ""; size = 0; title = nil }
        for p in paras {
            if p.count < 70, heading?.firstMatch(in: p, range: NSRange(p.startIndex..., in: p)) != nil { flush(); title = p; continue }
            body += "<p>\(XML.escape(p))</p>\n"; size += p.count
            if size > 40_000 { flush() }
        }
        flush()
        return out
    }
}

// MARK: - FB2

/// FictionBook 2: XML with sections, paragraphs and base64 pictures.
final class FB2Book: NSObject, XMLParserDelegate {
    private(set) var title: String?
    private(set) var author: String?
    private(set) var chapters: [Chapter] = []
    private(set) var images: [(name: String, type: String, data: Data)] = []
    private(set) var cover: String?

    private var path: [String] = []
    private var text = ""
    private var html = ""
    private var sectionTitle: String?
    private var inTitle = false
    private var titleText = ""
    private var binary: (id: String, type: String)?
    private var first = "", last = ""
    private var bodyCount = 0

    init(_ url: URL) throws {
        super.init()
        let p = XMLParser(data: try Data(contentsOf: url))
        p.delegate = self
        p.shouldProcessNamespaces = false
        _ = p.parse()
        flushSection()
        if chapters.isEmpty { throw Converter.Failure.empty }
        let a = [first, last].filter { !$0.isEmpty }.joined(separator: " ")
        author = a.isEmpty ? nil : a
    }

    private func local(_ n: String) -> String { n.split(separator: ":").last.map(String.init) ?? n }

    private func flushSection() {
        let body = html.trimmingCharacters(in: .whitespacesAndNewlines)
        if !body.isEmpty { chapters.append(Chapter(title: sectionTitle, body: body)) }
        html = ""; sectionTitle = nil
    }

    func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?, qualifiedName: String?, attributes: [String: String] = [:]) {
        let n = local(name)
        path.append(n)
        text = ""
        switch n {
        case "body": bodyCount += 1
        case "section" where path.filter({ $0 == "section" }).count == 1: flushSection()
        case "title" where path.contains("section"): inTitle = true; titleText = ""
        case "p", "v", "subtitle": if !inTitle { html += n == "subtitle" ? "<h3>" : "<p>" }
        case "emphasis": html += "<em>"
        case "strong": html += "<strong>"
        case "empty-line": html += "<br/>"
        case "image":
            let href = attributes.first { $0.key.hasSuffix("href") }?.value.replacingOccurrences(of: "#", with: "")
            if let h = href {
                if path.contains("coverpage") { cover = h } else if path.contains("body") { html += "<div><img src=\"images/\(XML.escape(h))\" alt=\"\"/></div>" }
            }
        case "binary": binary = (attributes["id"] ?? "", attributes["content-type"] ?? "image/jpeg")
        default: break
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        text += string
        guard path.contains("body"), binary == nil else { return }
        if inTitle { titleText += string } else if ["p", "v", "subtitle", "emphasis", "strong", "a"].contains(path.last ?? "") { html += XML.escape(string) }
    }

    func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?) {
        let n = local(name)
        switch n {
        case "book-title" where path.contains("title-info"): title = text.trimmingCharacters(in: .whitespacesAndNewlines)
        case "first-name" where path.contains("title-info") && first.isEmpty: first = text.trimmingCharacters(in: .whitespacesAndNewlines)
        case "last-name" where path.contains("title-info") && last.isEmpty: last = text.trimmingCharacters(in: .whitespacesAndNewlines)
        case "title" where inTitle:
            inTitle = false
            let t = titleText.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }.joined(separator: " — ")
            if sectionTitle == nil, !t.isEmpty { sectionTitle = t } else if !t.isEmpty { html += "<h3>\(XML.escape(t))</h3>" }
        case "p", "v": if !inTitle { html += "</p>\n" }
        case "subtitle": if !inTitle { html += "</h3>\n" }
        case "emphasis": html += "</em>"
        case "strong": html += "</strong>"
        case "binary":
            if let b = binary, let d = Data(base64Encoded: text, options: .ignoreUnknownCharacters) { images.append((b.id, b.type, d)) }
            binary = nil
        default: break
        }
        if n == "section", path.filter({ $0 == "section" }).count == 1 { flushSection() }
        path.removeLast()
        text = ""
    }
}

// MARK: - Printing HTML to PDF (WebKit)

/// Lays HTML out in an off-screen web view and prints it into one PDF, A5-sized pages with margins.
@MainActor
enum PDFPrinter {
    static let paper = CGRect(x: 0, y: 0, width: 420, height: 595)
    static let printable = paper.insetBy(dx: 36, dy: 40)

    static func print(files: [URL], readAccess: URL, to out: URL) async throws {
        try await render(count: files.count, to: out) { web, i in web.loadFileURL(files[i], allowingReadAccessTo: readAccess) }
    }

    static func print(html: [String], to out: URL) async throws {
        let wrapped = html.map { "<html><head><meta charset='utf-8'><style>body{font-family:Georgia,serif;font-size:12pt;line-height:1.45}p{margin:0;text-indent:1.3em}h2{text-align:center}</style></head><body>\($0)</body></html>" }
        try await render(count: wrapped.count, to: out) { web, i in web.loadHTMLString(wrapped[i], baseURL: nil) }
    }

    private static func render(count: Int, to out: URL, load: (WKWebView, Int) -> Void) async throws {
        guard count > 0 else { throw Converter.Failure.empty }
        let web = WKWebView(frame: CGRect(origin: .zero, size: printable.size))
        let waiter = LoadWaiter()
        web.navigationDelegate = waiter
        // The print formatter only lays out a web view that is in a window, so it sits invisibly behind everything.
        let host = UIApplication.shared.connectedScenes.compactMap { ($0 as? UIWindowScene)?.windows.first }.first
        web.alpha = 0.01
        web.isUserInteractionEnabled = false
        host?.insertSubview(web, at: 0)
        defer { web.removeFromSuperview() }

        // Each part is printed to its own small PDF (no waiting while drawing), then the pages are joined.
        let book = PDFKit.PDFDocument()
        for i in 0..<count {
            load(web, i)
            await waiter.wait()
            try? await Task.sleep(nanoseconds: 250_000_000)       // let fonts and images settle
            let r = UIPrintPageRenderer()
            r.addPrintFormatter(web.viewPrintFormatter(), startingAtPageAt: 0)
            r.setValue(NSValue(cgRect: paper), forKey: "paperRect")
            r.setValue(NSValue(cgRect: printable), forKey: "printableRect")
            let n = r.numberOfPages
            guard n > 0 else { continue }
            r.prepare(forDrawingPages: NSRange(location: 0, length: n))
            let part = UIGraphicsPDFRenderer(bounds: paper).pdfData { ctx in
                for p in 0..<n { ctx.beginPage(); r.drawPage(at: p, in: ctx.pdfContextBounds) }
            }
            if let doc = PDFKit.PDFDocument(data: part) {
                for p in 0..<doc.pageCount { if let page = doc.page(at: p) { book.insert(page, at: book.pageCount) } }
            }
        }
        guard book.pageCount > 0, book.write(to: out) else { throw Converter.Failure.empty }
    }

    private final class LoadWaiter: NSObject, WKNavigationDelegate {
        private var cont: CheckedContinuation<Void, Never>?
        private var turn = 0
        func wait() async {
            turn += 1
            let mine = turn
            await withCheckedContinuation { c in
                cont = c
                // Never hang on a broken page. (Only this page: a timer left from an earlier one used to cut a later one short.)
                DispatchQueue.main.asyncAfter(deadline: .now() + 15) { [weak self] in if self?.turn == mine { self?.done() } }
            }
        }
        private func done() { cont?.resume(); cont = nil }
        func webView(_ w: WKWebView, didFinish n: WKNavigation!) { done() }
        func webView(_ w: WKWebView, didFail n: WKNavigation!, withError e: Error) { done() }
        func webView(_ w: WKWebView, didFailProvisionalNavigation n: WKNavigation!, withError e: Error) { done() }
    }
}

// MARK: - Tiny XML helpers

enum XML {
    static func escape(_ s: String) -> String {
        s.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;").replacingOccurrences(of: "\"", with: "&quot;")
    }

    /// Every `<name …>` tag in `xml`, prefixed or not (e.g. `opf:item`).
    static func tags(_ name: String, in xml: String) -> [String] {
        guard let re = try? NSRegularExpression(pattern: "<(?:\\w+:)?\(name)\\b[^>]*>", options: .caseInsensitive) else { return [] }
        let ns = xml as NSString
        return re.matches(in: xml, range: NSRange(location: 0, length: ns.length)).map { ns.substring(with: $0.range) }
    }

    static func attribute(_ name: String, in tag: String) -> String? {
        guard let re = try? NSRegularExpression(pattern: "\\b\(NSRegularExpression.escapedPattern(for: name))\\s*=\\s*[\"']([^\"']*)[\"']") else { return nil }
        let ns = tag as NSString
        guard let m = re.firstMatch(in: tag, range: NSRange(location: 0, length: ns.length)) else { return nil }
        return ns.substring(with: m.range(at: 1))
    }
}
