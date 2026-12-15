import Foundation
import CoreText
import ReadiumShared
import ReadiumNavigator

struct FontFaceRec: Codable, Hashable {
    var file: String          // file name inside the family's folder
    var weight: Int
    var weightMax: Int        // > weight for variable fonts
    var italic: Bool
}

struct InstalledFont: Codable, Identifiable, Hashable {
    var family: String
    var faces: [FontFaceRec]
    var id: String { family }
}

struct CatalogFont: Identifiable, Hashable, Codable {
    var family: String
    var category: String
    var id: String { family }
}

/// Finds free fonts on Google Fonts and installs them for the reader. Installed fonts are plain files in the app's own
/// folder, handed to the reader engine as extra font families, so nothing changes on the rest of the phone.
@MainActor
final class FontStore: ObservableObject {
    @Published private(set) var installed: [InstalledFont] = []
    @Published private(set) var catalog: [CatalogFont] = []
    @Published private(set) var loadingCatalog = false
    @Published private(set) var catalogError: String?
    @Published private(set) var busy: Set<String> = []
    @Published private(set) var errors: [String: String] = [:]

    /// Always available, even offline or if the catalogue can't be fetched.
    static let featured: [CatalogFont] = [
        ("Literata", "Serif"), ("Merriweather", "Serif"), ("Lora", "Serif"), ("Source Serif 4", "Serif"),
        ("Crimson Pro", "Serif"), ("EB Garamond", "Serif"), ("Libre Baskerville", "Serif"), ("Bitter", "Serif"),
        ("PT Serif", "Serif"), ("Noto Serif", "Serif"), ("Cormorant Garamond", "Serif"),
        ("Atkinson Hyperlegible", "Sans Serif"), ("Lexend", "Sans Serif"), ("Open Sans", "Sans Serif"),
        ("Source Sans 3", "Sans Serif"), ("Inter", "Sans Serif"), ("Nunito", "Sans Serif"), ("Fira Sans", "Sans Serif"),
        ("Roboto", "Sans Serif"), ("Roboto Mono", "Monospace"),
    ].map { CatalogFont(family: $0.0, category: $0.1) }

    private let fm = FileManager.default
    private let dir: URL
    private var indexURL: URL { dir.appendingPathComponent("installed.json") }
    private var catalogURL: URL { dir.appendingPathComponent("catalog.json") }

    init() {
        dir = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("eLibrary/Fonts", isDirectory: true)
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        if let d = try? Data(contentsOf: indexURL), let list = try? JSONDecoder().decode([InstalledFont].self, from: d) {
            installed = list.filter { f in f.faces.allSatisfy { fm.fileExists(atPath: fileURL(f, $0).path) } }
        }
        installed.forEach(register)
    }

    func isInstalled(_ family: String) -> Bool { installed.contains { $0.family == family } }

    // MARK: Catalogue

    func loadCatalog() async {
        if !catalog.isEmpty || loadingCatalog { return }
        if let d = try? Data(contentsOf: catalogURL), let list = try? JSONDecoder().decode([CatalogFont].self, from: d), !list.isEmpty {
            catalog = list
            let age = (try? fm.attributesOfItem(atPath: catalogURL.path)[.modificationDate] as? Date).flatMap { $0 }?.timeIntervalSinceNow ?? -1e9
            if age > -14 * 86400 { return }
        }
        loadingCatalog = true; catalogError = nil
        defer { loadingCatalog = false }
        do {
            var req = URLRequest(url: URL(string: "https://fonts.google.com/metadata/fonts")!, timeoutInterval: 25)
            req.setValue("Mozilla/5.0", forHTTPHeaderField: "User-Agent")
            let (data, _) = try await URLSession.shared.data(for: req)
            // The file starts with a junk prefix to defeat script inclusion; skip to the JSON.
            guard let start = data.firstIndex(of: UInt8(ascii: "{")),
                  let obj = try JSONSerialization.jsonObject(with: data[start...]) as? [String: Any],
                  let list = obj["familyMetadataList"] as? [[String: Any]] else { throw APIError.badResponse }
            let ranked = list.compactMap { e -> (CatalogFont, Int)? in
                guard let f = e["family"] as? String else { return nil }
                return (CatalogFont(family: f, category: (e["category"] as? String) ?? ""), J.int(e["popularity"]) ?? 99999)
            }.sorted { $0.1 < $1.1 }.map(\.0)
            guard !ranked.isEmpty else { throw APIError.badResponse }
            catalog = ranked
            if let d = try? JSONEncoder().encode(ranked) { try? d.write(to: catalogURL, options: .atomic) }
        } catch {
            if catalog.isEmpty { catalogError = "Couldn't load the full font list. You can still install the featured fonts." }
        }
    }

    /// Search results, or the featured list when there's no query.
    func results(for query: String) -> [CatalogFont] {
        let q = query.trimmingCharacters(in: .whitespaces).lowercased()
        if q.isEmpty { return Self.featured }
        let pool = catalog.isEmpty ? Self.featured : catalog
        return Array(pool.filter { $0.family.lowercased().contains(q) }.prefix(60))
    }

    // MARK: Install / remove

    func install(_ family: String) async {
        guard !busy.contains(family) else { return }
        busy.insert(family); errors[family] = nil
        defer { busy.remove(family) }
        do {
            let faces = Self.parse(try await fetchCSS(family))
            guard !faces.isEmpty else { throw APIError.message("No downloadable files for this font.") }
            let folder = dir.appendingPathComponent(Self.safe(family), isDirectory: true)
            try? fm.removeItem(at: folder)
            try fm.createDirectory(at: folder, withIntermediateDirectories: true)
            var saved: [URL: String] = [:]
            var recs: [FontFaceRec] = []
            for f in faces {
                let name: String
                if let known = saved[f.url] { name = known } else {
                    var req = URLRequest(url: f.url, timeoutInterval: 60)
                    req.setValue("curl/8.7.1", forHTTPHeaderField: "User-Agent")
                    let (data, resp) = try await URLSession.shared.data(for: req)
                    guard (resp as? HTTPURLResponse)?.statusCode == 200, data.count > 1000 else { throw APIError.badResponse }
                    name = "\(Self.safe(family))-\(f.weight)\(f.weightMax > f.weight ? "v" : "")\(f.italic ? "i" : "").ttf"
                    try data.write(to: folder.appendingPathComponent(name))
                    saved[f.url] = name
                }
                recs.append(FontFaceRec(file: name, weight: f.weight, weightMax: f.weightMax, italic: f.italic))
            }
            let font = InstalledFont(family: family, faces: recs)
            installed.removeAll { $0.family == family }
            installed.append(font)
            installed.sort { $0.family < $1.family }
            register(font)
            persist()
        } catch is CancellationError {
        } catch {
            errors[family] = (error as? LocalizedError)?.errorDescription ?? "Couldn't download this font. Check your connection and try again."
        }
    }

    func uninstall(_ family: String) {
        guard let f = installed.first(where: { $0.family == family }) else { return }
        for r in f.faces { CTFontManagerUnregisterFontsForURL(fileURL(f, r) as CFURL, .process, nil) }
        try? fm.removeItem(at: dir.appendingPathComponent(Self.safe(family), isDirectory: true))
        installed.removeAll { $0.family == family }
        persist()
    }

    private func fetchCSS(_ family: String) async throws -> String {
        let enc = family.replacingOccurrences(of: " ", with: "+")
        // Ask for regular, bold and italics; fall back to fewer styles for families that don't have them.
        let tries = ["\(enc):ital,wght@0,400;0,700;1,400;1,700", "\(enc):wght@400;700", "\(enc):wght@400", enc]
        for q in tries {
            guard let url = URL(string: "https://fonts.googleapis.com/css2?family=\(q)&display=swap") else { continue }
            var req = URLRequest(url: url, timeoutInterval: 25)
            // An old-style user agent makes Google answer with plain .ttf files, which is what the reader engine wants.
            req.setValue("curl/8.7.1", forHTTPHeaderField: "User-Agent")
            guard let (data, resp) = try? await URLSession.shared.data(for: req), (resp as? HTTPURLResponse)?.statusCode == 200,
                  let css = String(data: data, encoding: .utf8), css.contains("@font-face") else { continue }
            return css
        }
        throw APIError.message("Couldn't reach Google Fonts. Check your connection and try again.")
    }

    private struct ParsedFace { var url: URL; var weight: Int; var weightMax: Int; var italic: Bool }

    private static func parse(_ css: String) -> [ParsedFace] {
        css.components(separatedBy: "@font-face").dropFirst().compactMap { block in
            guard let u = match(block, #"url\(\s*['"]?([^)'"\s]+)['"]?\s*\)"#)?.first, let url = URL(string: u) else { return nil }
            let style = match(block, #"font-style:\s*(\w+)"#)?.first ?? "normal"
            let w = match(block, #"font-weight:\s*(\d+)(?:\s+(\d+))?"#)
            let lo = Int(w?.first ?? "400") ?? 400
            let hi = (w?.count ?? 0) > 1 ? (Int(w?[1] ?? "") ?? lo) : lo
            return ParsedFace(url: url, weight: lo, weightMax: max(lo, hi), italic: style == "italic")
        }
    }

    private static func match(_ s: String, _ pattern: String) -> [String]? {
        guard let re = try? NSRegularExpression(pattern: pattern), let m = re.firstMatch(in: s, range: NSRange(s.startIndex..., in: s)) else { return nil }
        return (1..<m.numberOfRanges).compactMap { i in Range(m.range(at: i), in: s).map { String(s[$0]) } }
    }

    // MARK: Files and reader hand-off

    private static func safe(_ s: String) -> String { s.replacingOccurrences(of: "[^A-Za-z0-9]+", with: "", options: .regularExpression) }

    private func fileURL(_ f: InstalledFont, _ r: FontFaceRec) -> URL {
        dir.appendingPathComponent(Self.safe(f.family), isDirectory: true).appendingPathComponent(r.file)
    }

    /// Makes the font available to SwiftUI previews inside the app.
    private func register(_ f: InstalledFont) {
        for r in f.faces { CTFontManagerRegisterFontsForURL(fileURL(f, r) as CFURL, .process, nil) }
    }

    private func persist() {
        if let d = try? JSONEncoder().encode(installed) { try? d.write(to: indexURL, options: .atomic) }
    }

    /// The installed fonts, in the form the EPUB reader needs them.
    func declarations() -> [AnyHTMLFontFamilyDeclaration] {
        installed.compactMap { f in
            let faces: [CSSFontFace] = f.faces.compactMap { r in
                guard let file = FileURL(url: fileURL(f, r)) else { return nil }
                let weight: CSSFontWeight
                if r.weightMax > r.weight { weight = .variable(r.weight ... r.weightMax) }
                else if let std = CSSStandardFontWeight(rawValue: r.weight) { weight = .standard(std) }
                else { weight = .variable(r.weight ... r.weight) }
                return CSSFontFace(file: file, style: r.italic ? .italic : .normal, weight: weight)
            }
            guard !faces.isEmpty else { return nil }
            return CSSFontFamilyDeclaration(fontFamily: FontFamily(rawValue: f.family), fontFaces: faces).eraseToAnyHTMLFontFamilyDeclaration()
        }
    }
}
