import Foundation
import UIKit
import ImageIO

// Opening comic files: CBZ (ZIP), CBR (RAR), CB7 (7-Zip) and PDFs read as comics.
// Ported from PanelSnap. Every page is a picture; `ComicSource` hands them out one at a time.

enum ComicFormat: String {
    case cbz, cbr, cb7, pdf, other

    static func from(fileExtension ext: String) -> ComicFormat {
        switch ext.lowercased() {
        case "cbz", "zip": return .cbz
        case "cbr", "rar": return .cbr
        case "cb7", "7z": return .cb7
        case "pdf": return .pdf
        default: return .other
        }
    }
}

/// A comic file we can read pages from.
protocol ComicSource: AnyObject {
    var pageCount: Int { get }
    /// The embedded ComicInfo.xml, if any.
    func metadataXML() -> Data?
    /// Raw bytes of one page image (archives only).
    func pageData(at index: Int) throws -> Data
    /// A decoded page, shrunk so its longest side is at most `maxPixel`.
    func pageImage(at index: Int, maxPixel: CGFloat) -> CGImage?
}

extension ComicSource {
    func pageImage(at index: Int, maxPixel: CGFloat) -> CGImage? {
        guard let data = try? pageData(at: index) else { return nil }
        return ImageDecoder.decode(data, maxPixel: maxPixel)
    }
}

enum ComicError: LocalizedError {
    case unreadable, noPages, unsupported(String)
    var errorDescription: String? {
        switch self {
        case .unreadable: return "This file couldn't be opened."
        case .noPages: return "No pages were found inside this file."
        case .unsupported(let what): return what
        }
    }
}

enum ImageDecoder {
    /// Height / width from the image's header, without decoding it.
    static func ratio(_ data: Data) -> CGFloat? {
        guard let src = CGImageSourceCreateWithData(data as CFData, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any],
              let w = props[kCGImagePropertyPixelWidth] as? CGFloat, let h = props[kCGImagePropertyPixelHeight] as? CGFloat, w > 0 else { return nil }
        return h / w
    }

    static func decode(_ data: Data, maxPixel: CGFloat) -> CGImage? {
        guard let src = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        var longest = maxPixel
        if let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any],
           let w = (props[kCGImagePropertyPixelWidth] as? NSNumber)?.doubleValue,
           let h = (props[kCGImagePropertyPixelHeight] as? NSNumber)?.doubleValue {
            longest = min(maxPixel, CGFloat(max(w, h)))
        }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: longest,
        ]
        return CGImageSourceCreateThumbnailAtIndex(src, 0, options as CFDictionary)
    }
}

/// Helpers shared by the archive-based sources.
enum ArchiveNames {
    static let imageExtensions: Set<String> = ["jpg", "jpeg", "png", "webp", "gif", "bmp", "tif", "tiff", "heic", "heif", "avif", "jp2"]

    static func isPage(_ path: String) -> Bool {
        let lower = path.lowercased()
        if lower.contains("__macosx/") { return false }
        let last = (lower as NSString).lastPathComponent
        if last.hasPrefix(".") { return false }
        return imageExtensions.contains((last as NSString).pathExtension)
    }

    static func isComicInfo(_ path: String) -> Bool { (path as NSString).lastPathComponent.lowercased() == "comicinfo.xml" }

    /// The right extension for a page image, from its first bytes.
    static func pageExtension(_ d: Data) -> String {
        let b = [UInt8](d.prefix(12))
        if b.starts(with: [0x89, 0x50]) { return "png" }
        if b.starts(with: [0x47, 0x49]) { return "gif" }
        if b.count >= 12, b[0] == 0x52, b[1] == 0x49, b[8] == 0x57, b[9] == 0x45 { return "webp" }
        if b.count >= 12, b[4] == 0x66, b[5] == 0x74, b[6] == 0x79, b[7] == 0x70 { return "heic" }
        return "jpg"
    }

    /// Natural ordering: page2 comes before page10.
    static func sortKey(_ a: String, _ b: String) -> Bool { a.localizedStandardCompare(b) == .orderedAscending }
}

/// Figures out what a file really is by peeking at its first bytes (so a mislabelled .cbz still opens).
enum ComicOpener {
    static func sniff(_ url: URL) -> ComicFormat? {
        guard let h = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? h.close() }
        let b = [UInt8]((try? h.read(upToCount: 8)) ?? Data())
        if b.starts(with: [0x50, 0x4B]) { return .cbz }
        if b.starts(with: [0x52, 0x61, 0x72, 0x21]) { return .cbr }
        if b.starts(with: [0x37, 0x7A, 0xBC, 0xAF]) { return .cb7 }
        if b.starts(with: [0x25, 0x50, 0x44, 0x46]) { return .pdf }
        return nil
    }

    static func open(url: URL) throws -> ComicSource {
        switch sniff(url) ?? ComicFormat.from(fileExtension: url.pathExtension) {
        case .cbz: return try ZipComicSource(url: url)
        case .cbr:
            #if canImport(Unrar)
            return try RarComicSource(url: url)
            #else
            throw ComicError.unsupported("This build can't open CBR files. Convert it to CBZ.")
            #endif
        case .cb7:
            #if canImport(SevenZip)
            return try SevenZipComicSource(url: url)
            #else
            throw ComicError.unsupported("This build can't open CB7 files. Convert it to CBZ.")
            #endif
        case .pdf: return try PDFComicSource(url: url)
        case .other: throw ComicError.unsupported("eLibrary can't read this kind of file.")
        }
    }
}

enum ComicPaths {
    private static func ensure(_ url: URL) -> URL {
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }
    static var caches: URL {
        ensure(FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("Comics", isDirectory: true))
    }
    static var panels: URL {
        ensure(FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("eLibrary/Panels", isDirectory: true))
    }
}

enum Console {
    static func log(_ s: String) { print("[eLibrary] " + s) }
}

// MARK: - What a comic is called

/// Series, issue, writer… from the file name and the comic's own ComicInfo.xml (the latter wins).
struct ComicIdentity {
    var series: String?
    var issue: String?
    var title: String?
    var volume: String?
    var year: Int?
    var publisher: String?
    var writers: [String] = []
    var isManga = false
    var rtl = false

    var displayTitle: String {
        var s = series ?? title ?? "Untitled"
        if let n = issue, !n.isEmpty { s += " #" + n }
        return s
    }

    /// What goes under the title on the shelf: the writer, else publisher and year.
    var byline: String {
        if let w = writers.first { return w }
        return [publisher, year.map(String.init)].compactMap { $0 }.joined(separator: " · ")
    }

    static func make(fileName: String, source: ComicSource?) -> ComicIdentity {
        var id = FilenameParser.parse(fileName)
        guard let xml = source?.metadataXML(), let info = ComicInfoParser.parse(xml) else { return id }
        if let v = info.series, !v.isEmpty { id.series = v }
        if let v = info.issue, !v.isEmpty { id.issue = v }
        if let v = info.title, !v.isEmpty { id.title = v }
        if let v = info.volume, !v.isEmpty { id.volume = v }
        if let v = info.year { id.year = v }
        id.publisher = info.publisher ?? id.publisher
        id.writers = info.writers
        id.isManga = info.isManga
        id.rtl = info.rtl
        return id
    }
}

/// Reads the ComicInfo.xml that most comic tools (ComicTagger, Mylar, Kavita…) embed in CBZ/CBR files.
final class ComicInfoParser: NSObject, XMLParserDelegate {
    private var values: [String: String] = [:]
    private var buffer = ""

    static func parse(_ data: Data) -> ComicIdentity? {
        let p = ComicInfoParser()
        let xml = XMLParser(data: data)
        xml.delegate = p
        _ = xml.parse()
        return p.values.isEmpty ? nil : p.make()
    }

    func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?,
                qualifiedName qName: String?, attributes attributeDict: [String: String] = [:]) { buffer = "" }
    func parser(_ parser: XMLParser, foundCharacters string: String) { buffer += string }
    func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?) {
        let text = buffer.trimmingCharacters(in: .whitespacesAndNewlines)
        if !text.isEmpty, !["ComicInfo", "Pages", "Page"].contains(elementName) { values[elementName.lowercased()] = text }
        buffer = ""
    }

    private func make() -> ComicIdentity {
        var id = ComicIdentity()
        id.series = values["series"]
        id.issue = values["number"]
        id.title = values["title"]
        id.volume = values["volume"]
        id.year = values["year"].flatMap { Int($0) }
        id.publisher = values["publisher"]
        id.writers = (values["writer"] ?? "").split(whereSeparator: { $0 == "," || $0 == ";" })
            .map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        if let m = values["manga"]?.lowercased() {
            id.isManga = m.hasPrefix("yes")
            id.rtl = m.contains("righttoleft")
        }
        return id
    }
}

/// Turns file names like "Batman 012 (2016) (Digital).cbz" into series / issue / year.
enum FilenameParser {
    static func parse(_ fileName: String) -> ComicIdentity {
        var name = fileName
        if let dot = name.lastIndex(of: "."), name.distance(from: dot, to: name.endIndex) <= 6 { name = String(name[..<dot]) }
        name = name.replacingOccurrences(of: "_", with: " ")
        var identity = ComicIdentity()
        if let m = firstMatch("\\((19\\d{2}|20\\d{2})\\)", in: name) { identity.year = Int(m) }

        var cleaned = replace("\\([^)]*\\)", in: name, with: " ")
        cleaned = replace("\\[[^\\]]*\\]", in: cleaned, with: " ").trimmingCharacters(in: .whitespacesAndNewlines)

        if let vol = firstMatch("(?i)\\bv(?:ol(?:ume)?)?\\.?\\s*(\\d{1,3})\\b", in: cleaned) {
            identity.volume = vol
            cleaned = replace("(?i)\\bv(?:ol(?:ume)?)?\\.?\\s*\\d{1,3}\\b", in: cleaned, with: " ")
        }

        var issue: String?
        var seriesPart = cleaned
        if let m = firstMatchRange("(?i)(?:#|\\bno\\.?\\s*|\\bissue\\s*)(\\d{1,4}(?:\\.\\d)?)", in: cleaned) {
            issue = m.number
            seriesPart = String(cleaned[..<m.start])
        } else if let m = firstMatchRange("(?:^|[\\s-])(\\d{1,4}(?:\\.\\d)?)\\s*$", in: cleaned) {
            // A trailing 4-digit number that looks like a year ("Batman 2016") is the year, not issue #2016.
            if let n = Int(m.number), m.number.count == 4, (1900...2099).contains(n) {
                if identity.year == nil { identity.year = n }
            } else {
                issue = m.number
            }
            seriesPart = String(cleaned[..<m.start])
        }
        if let i = issue { identity.issue = Int(i).map(String.init) ?? i }

        seriesPart = replace("[\\s\\-:–—]+$", in: seriesPart, with: "")
        seriesPart = replace("\\s{2,}", in: seriesPart, with: " ").trimmingCharacters(in: .whitespacesAndNewlines)
        identity.series = seriesPart.isEmpty ? nil : seriesPart
        if identity.series == nil {
            let t = cleaned.trimmingCharacters(in: .whitespacesAndNewlines)
            identity.series = t.isEmpty ? nil : t
        }
        return identity
    }

    private struct Found { var number: String; var start: String.Index }

    private static func firstMatch(_ pattern: String, in text: String) -> String? {
        guard let re = try? NSRegularExpression(pattern: pattern) else { return nil }
        let ns = text as NSString
        guard let m = re.firstMatch(in: text, range: NSRange(location: 0, length: ns.length)) else { return nil }
        let r = m.range(at: m.numberOfRanges > 1 ? 1 : 0)
        return r.location == NSNotFound ? nil : ns.substring(with: r)
    }

    private static func firstMatchRange(_ pattern: String, in text: String) -> Found? {
        guard let re = try? NSRegularExpression(pattern: pattern) else { return nil }
        let ns = text as NSString
        guard let m = re.firstMatch(in: text, range: NSRange(location: 0, length: ns.length)) else { return nil }
        let whole = m.range(at: 0), num = m.range(at: 1)
        if whole.location == NSNotFound || num.location == NSNotFound { return nil }
        guard let start = Range(whole, in: text)?.lowerBound else { return nil }
        return Found(number: ns.substring(with: num), start: start)
    }

    private static func replace(_ pattern: String, in text: String, with template: String) -> String {
        guard let re = try? NSRegularExpression(pattern: pattern) else { return text }
        return re.stringByReplacingMatches(in: text, range: NSRange(location: 0, length: (text as NSString).length), withTemplate: template)
    }
}

/// What the library needs to know when a comic arrives: its name, a cover and how many pages it has.
struct ComicArrival {
    var title: String
    var author: String
    var cover: UIImage?
    var pageCount: Int
    var rtl: Bool

    static func read(_ url: URL) -> ComicArrival? {
        guard let source = try? ComicOpener.open(url: url), source.pageCount > 0 else { return nil }
        let id = ComicIdentity.make(fileName: url.lastPathComponent, source: source)
        let cover = source.pageImage(at: 0, maxPixel: 700).map { UIImage(cgImage: $0) }
        return ComicArrival(title: id.displayTitle, author: id.byline, cover: cover, pageCount: source.pageCount, rtl: id.rtl)
    }
}
