import Foundation

/// Reads the books out of a Z-Library website search page, so a search can be answered from the site when the app
/// search is being limited. Each result carries the book's id and hash, which is all the app API needs for the
/// details, the formats and the download.
enum WebsiteResults {
    nonisolated static func parse(_ html: String, origin: URL) -> [ZBook] {
        var out: [ZBook] = []
        var seen = Set<String>()
        func add(_ d: [String: Any]) {
            guard let id = d["id"] as? String, !id.isEmpty, seen.insert(id).inserted, let b = ZBook(json: d) else { return }
            out.append(b)
        }

        // Current layout: <z-bookcard id=".." href="/book/id/hash/..." extension=".." ...> <img data-src> <div slot="title">
        for m in matches(#"<z-bookcard\b([^>]*)>(.*?)</z-bookcard>"#, in: html) {
            let attrs = attributes(m[1]), inner = m[2]
            var id = attrs["id"] ?? ""
            var hash = ""
            if let href = attrs["href"], let u = URL(string: href, relativeTo: origin), let ref = ZAPI.bookRef(from: u) {
                id = ref.id; hash = ref.hash
            }
            guard !id.isEmpty else { continue }
            var d: [String: Any] = ["id": id, "hash": hash]
            d["title"] = slot("title", in: inner) ?? attrs["title"] ?? "Untitled"
            d["author"] = slot("author", in: inner) ?? attrs["author"] ?? "Unknown author"
            d["year"] = attrs["year"]
            d["publisher"] = attrs["publisher"].map(text)
            d["language"] = attrs["language"]
            d["extension"] = attrs["extension"]
            d["filesizeString"] = attrs["filesize"]
            d["identifier"] = attrs["isbn"]
            if let r = attrs["rating"], let v = Double(r), v > 0 { d["interestScore"] = r }
            d["cover"] = cover(in: inner, origin: origin)
            add(d)
        }
        if !out.isEmpty { return out }

        // Older layout, and a safety net: any link to a book page, with its text as the title.
        for m in matches(#"<a\b[^>]*href="(/book/(\d+)/([A-Za-z0-9]+)[^"]*)"[^>]*>(.*?)</a>"#, in: html) {
            let title = text(m[4])
            guard !title.isEmpty, !seen.contains(m[2]) else { continue }
            add(["id": m[2], "hash": m[3], "title": title])
        }
        return out
    }

    // MARK: Pieces

    private nonisolated static func matches(_ pattern: String, in s: String) -> [[String]] {
        guard let re = try? NSRegularExpression(pattern: pattern, options: [.dotMatchesLineSeparators, .caseInsensitive]) else { return [] }
        let ns = s as NSString
        return re.matches(in: s, range: NSRange(location: 0, length: ns.length)).map { m in
            (0..<m.numberOfRanges).map { i in m.range(at: i).location == NSNotFound ? "" : ns.substring(with: m.range(at: i)) }
        }
    }

    private nonisolated static func attributes(_ s: String) -> [String: String] {
        var d: [String: String] = [:]
        for m in matches(#"([A-Za-z_:][\w:.-]*)\s*=\s*(?:"([^"]*)"|'([^']*)')"#, in: s) {
            d[m[1].lowercased()] = decode(m[2].isEmpty ? m[3] : m[2])
        }
        return d
    }

    private nonisolated static func slot(_ name: String, in s: String) -> String? {
        for m in matches(#"<[a-z0-9-]+\b[^>]*\bslot="\#(name)"[^>]*>(.*?)</[a-z0-9-]+>"#, in: s) {
            let t = text(m[1])
            if !t.isEmpty { return t }
        }
        return nil
    }

    private nonisolated static func cover(in s: String, origin: URL) -> String? {
        for m in matches(#"<img\b([^>]*)>"#, in: s) {
            let a = attributes(m[1])
            for key in ["data-src", "data-lazy-src", "src"] {
                guard let v = a[key], !v.isEmpty, !v.hasPrefix("data:"), let u = URL(string: v, relativeTo: origin)?.absoluteURL,
                      u.scheme?.hasPrefix("http") == true else { continue }
                return u.absoluteString
            }
        }
        return nil
    }

    private nonisolated static func text(_ html: String) -> String {
        decode(HTMLText.plain(html)).replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// &amp; and the like (and numeric ones such as &#8217;).
    private nonisolated static func decode(_ s: String) -> String {
        var out = s.replacingOccurrences(of: "&amp;", with: "&")
        guard out.contains("&#"), let re = try? NSRegularExpression(pattern: "&#(x?)([0-9A-Fa-f]+);") else { return out }
        let ns = out as NSString
        for m in re.matches(in: out, range: NSRange(location: 0, length: ns.length)).reversed() {
            let hex = ns.substring(with: m.range(at: 1)) == "x"
            if let n = UInt32(ns.substring(with: m.range(at: 2)), radix: hex ? 16 : 10), let u = Unicode.Scalar(n) {
                out = (out as NSString).replacingCharacters(in: m.range, with: String(Character(u)))
            }
        }
        return out
    }
}
