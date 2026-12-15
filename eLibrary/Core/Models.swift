import Foundation

/// A book as Z-Library describes it (search results, lists, details).
struct ZBook: Identifiable, Hashable, Codable {
    var id: String
    var hash: String
    var title: String
    var author: String
    var year: String?
    var publisher: String?
    var language: String?
    var format: String?          // "epub", "pdf", ...
    var sizeText: String?
    var bytes: Int?
    var pages: String?
    var series: String?
    var isbn: String?
    var cover: URL?
    var summary: String?
    var rating: String?

    /// Builds a book from the API's loose JSON (numbers sometimes arrive as strings and vice versa).
    init?(json: [String: Any]) {
        guard let id = J.string(json["id"]), !id.isEmpty else { return nil }
        self.id = id
        hash = J.string(json["hash"]) ?? ""
        title = J.clean(J.string(json["title"])) ?? "Untitled"
        author = J.clean(J.string(json["author"])) ?? "Unknown author"
        year = J.nonZero(J.string(json["year"]))
        publisher = J.clean(J.string(json["publisher"]))
        language = J.clean(J.string(json["language"]))?.capitalized
        format = J.clean(J.string(json["extension"]))?.lowercased()
        sizeText = J.string(json["filesizeString"])
        bytes = J.int(json["filesize"])
        pages = J.nonZero(J.string(json["pages"]))
        series = J.clean(J.string(json["series"]))
        isbn = J.clean(J.string(json["identifier"]))
        if let c = J.string(json["cover"]), let u = URL(string: c), u.host != nil { cover = u }
        summary = J.clean(J.string(json["description"])).map(HTMLText.plain)
        rating = J.nonZero(J.string(json["interestScore"]))
    }

    var formatLabel: String { (format ?? "?").uppercased() }
    var subtitleLine: String {
        [format?.uppercased(), sizeText, year, language].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
    }
}

struct Page<T> {
    var items: [T]
    var hasMore: Bool
}

/// Small helpers for reading loosely-typed JSON.
enum J {
    static func string(_ v: Any?) -> String? {
        switch v {
        case let s as String: return s
        case let n as NSNumber: return n.stringValue
        default: return nil
        }
    }
    static func int(_ v: Any?) -> Int? {
        switch v {
        case let n as NSNumber: return n.intValue
        case let s as String: return Int(s)
        default: return nil
        }
    }
    static func clean(_ s: String?) -> String? {
        guard let t = s?.trimmingCharacters(in: .whitespacesAndNewlines), !t.isEmpty, t != "null" else { return nil }
        return t
    }
    static func nonZero(_ s: String?) -> String? {
        guard let t = clean(s), t != "0" else { return nil }
        return t
    }
    static func isSuccess(_ d: [String: Any]) -> Bool {
        if let b = d["success"] as? Bool { return b }
        return J.int(d["success"]) == 1
    }
    static func books(_ v: Any?) -> [ZBook] {
        (v as? [[String: Any]] ?? []).compactMap(ZBook.init(json:))
    }
}

enum HTMLText {
    /// Turns the API's HTML descriptions into readable plain text.
    static func plain(_ html: String) -> String {
        var s = html
        for (a, b) in [("<br>", "\n"), ("<br/>", "\n"), ("<br />", "\n"), ("</p>", "\n\n"), ("</li>", "\n")] {
            s = s.replacingOccurrences(of: a, with: b, options: .caseInsensitive)
        }
        s = s.replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression)
        for (a, b) in [("&amp;", "&"), ("&quot;", "\""), ("&#39;", "'"), ("&apos;", "'"), ("&lt;", "<"), ("&gt;", ">"), ("&nbsp;", " "), ("&mdash;", "—"), ("&ndash;", "–"), ("&hellip;", "…"), ("&rsquo;", "’"), ("&lsquo;", "‘"), ("&rdquo;", "”"), ("&ldquo;", "“")] {
            s = s.replacingOccurrences(of: a, with: b)
        }
        s = s.replacingOccurrences(of: "\n{3,}", with: "\n\n", options: .regularExpression)
        return s.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

/// Search filters, saved between launches.
struct SearchFilters: Codable, Equatable {
    var languages: [String] = []
    var formats: [String] = ["EPUB"]
    var order: String = "bestmatch"

    static let allFormats = ["EPUB", "PDF", "TXT", "MOBI", "AZW3", "FB2", "DJVU", "CBZ"]
    /// Formats the built-in reader opens. Others can still be downloaded and shared to another app.
    static let readable: Set<String> = ["epub", "pdf", "txt", "cbz"]

    static let orders: [(String, String)] = [
        ("bestmatch", "Best match"), ("popular", "Most popular"), ("date", "Recently added"),
        ("year", "Newest year"), ("titleA", "Title A–Z"), ("filesizeA", "Smallest file"),
    ]
    static let languages: [(String, String)] = [
        ("english", "English"), ("spanish", "Spanish"), ("french", "French"), ("german", "German"),
        ("italian", "Italian"), ("portuguese", "Portuguese"), ("brazilian", "Brazilian Portuguese"),
        ("russian", "Russian"), ("ukrainian", "Ukrainian"), ("polish", "Polish"), ("dutch", "Dutch"),
        ("swedish", "Swedish"), ("turkish", "Turkish"), ("arabic", "Arabic"), ("persian", "Persian"),
        ("hindi", "Hindi"), ("chinese", "Chinese"), ("japanese", "Japanese"), ("korean", "Korean"),
        ("vietnamese", "Vietnamese"), ("indonesian", "Indonesian"), ("greek", "Greek"), ("czech", "Czech"),
    ]
}
