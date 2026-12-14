import Foundation
import SwiftUI
import UIKit
import ReadiumShared

/// A book on this phone.
struct LocalBook: Identifiable, Codable, Hashable {
    var id: String = UUID().uuidString
    var fileName: String
    var title: String
    var author: String
    var format: String
    var zlibId: String?
    var zlibHash: String?
    var coverRemote: URL?
    var hasCover: Bool = false
    var added: Date = Date()
    var lastOpened: Date?
    var progress: Double = 0
    var locator: String?
    var finished: Bool = false

    var fileURL: URL { Library.booksDir.appendingPathComponent(fileName) }
    var coverURL: URL { Library.coversDir.appendingPathComponent(id + ".jpg") }
    var isReadable: Bool { SearchFilters.readable.contains(format) }
    var percentText: String { finished ? "Finished" : progress > 0 ? "\(Int((progress * 100).rounded()))%" : "New" }
}

/// The on-device library: book files live in Documents/Books (visible in the Files app), the list in Application Support.
@MainActor
final class Library: ObservableObject {
    static let shared = Library()

    @Published private(set) var books: [LocalBook] = []

    static let booksDir: URL = {
        let u = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("Books", isDirectory: true)
        try? FileManager.default.createDirectory(at: u, withIntermediateDirectories: true)
        return u
    }()
    static let supportDir: URL = {
        let u = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        try? FileManager.default.createDirectory(at: u, withIntermediateDirectories: true)
        return u
    }()
    static let coversDir: URL = {
        let u = supportDir.appendingPathComponent("Covers", isDirectory: true)
        try? FileManager.default.createDirectory(at: u, withIntermediateDirectories: true)
        return u
    }()
    private static let indexURL = supportDir.appendingPathComponent("library.json")

    private init() {
        if let d = try? Data(contentsOf: Self.indexURL), let list = try? JSONDecoder().decode([LocalBook].self, from: d) {
            books = list
        }
        rescan()
    }

    var continueReading: [LocalBook] {
        books.filter { $0.lastOpened != nil && !$0.finished && $0.isReadable }
            .sorted { ($0.lastOpened ?? .distantPast) > ($1.lastOpened ?? .distantPast) }
    }

    func book(zlibId: String) -> LocalBook? { books.first { $0.zlibId == zlibId } }
    func book(id: String) -> LocalBook? { books.first { $0.id == id } }

    private func save() {
        if let d = try? JSONEncoder().encode(books) { try? d.write(to: Self.indexURL, options: .atomic) }
    }

    func update(_ id: String, _ change: (inout LocalBook) -> Void) {
        guard let i = books.firstIndex(where: { $0.id == id }) else { return }
        change(&books[i])
        save()
    }

    func remove(_ b: LocalBook) {
        try? FileManager.default.removeItem(at: b.fileURL)
        try? FileManager.default.removeItem(at: b.coverURL)
        books.removeAll { $0.id == b.id }
        save()
    }

    /// Picks up files dropped into the app's Books folder with the Files app, and forgets ones deleted there.
    func rescan() {
        let fm = FileManager.default
        let names = (try? fm.contentsOfDirectory(atPath: Self.booksDir.path)) ?? []
        let present = Set(names)
        let before = books.count
        books.removeAll { !present.contains($0.fileName) }
        let known = Set(books.map(\.fileName))
        var added: [LocalBook] = []
        for n in names where !known.contains(n) && !n.hasPrefix(".") && !n.hasSuffix(".part") {
            added.append(makeEntry(fileName: n))
        }
        if !added.isEmpty || books.count != before {
            books += added
            save()
            for b in added { Task { await enrich(b.id) } }
        }
    }

    private func makeEntry(fileName: String) -> LocalBook {
        let base = (fileName as NSString).deletingPathExtension
        let parts = base.components(separatedBy: " - ")
        return LocalBook(fileName: fileName,
                         title: parts.first ?? base,
                         author: parts.count > 1 ? parts[1...].joined(separator: " - ") : "",
                         format: (fileName as NSString).pathExtension.lowercased())
    }

    /// Copies picked files into the library.
    @discardableResult
    func importFiles(_ urls: [URL]) -> Int {
        var n = 0
        for src in urls {
            let scoped = src.startAccessingSecurityScopedResource()
            defer { if scoped { src.stopAccessingSecurityScopedResource() } }
            let dest = uniqueURL(for: src.lastPathComponent)
            do {
                try FileManager.default.copyItem(at: src, to: dest)
                let entry = makeEntry(fileName: dest.lastPathComponent)
                books.append(entry)
                n += 1
                Task { await enrich(entry.id) }
            } catch { continue }
        }
        save()
        return n
    }

    func uniqueURL(for name: String) -> URL {
        let safe = name.replacingOccurrences(of: "/", with: "-").replacingOccurrences(of: ":", with: "-")
        var url = Self.booksDir.appendingPathComponent(safe)
        let base = (safe as NSString).deletingPathExtension, ext = (safe as NSString).pathExtension
        var i = 2
        while FileManager.default.fileExists(atPath: url.path) {
            url = Self.booksDir.appendingPathComponent("\(base) (\(i))" + (ext.isEmpty ? "" : ".\(ext)"))
            i += 1
        }
        return url
    }

    /// Adds a freshly downloaded Z-Library book.
    func addDownloaded(file: URL, from z: ZBook) -> LocalBook {
        var entry = LocalBook(fileName: file.lastPathComponent, title: z.title, author: z.author,
                              format: (file.pathExtension.isEmpty ? (z.format ?? "") : file.pathExtension).lowercased())
        entry.zlibId = z.id
        entry.zlibHash = z.hash
        entry.coverRemote = z.cover
        books.removeAll { $0.zlibId == z.id && $0.fileName == entry.fileName }
        books.append(entry)
        save()
        let id = entry.id
        Task { await enrich(id) }
        return entry
    }

    /// Fills in the cover and, for imported files, the real title and author from the book itself.
    func enrich(_ id: String) async {
        guard let b = book(id: id) else { return }
        var cover: UIImage?
        var title: String?, author: String?
        if let remote = b.coverRemote, let (data, _) = try? await URLSession.shared.data(from: remote) {
            cover = UIImage(data: data)
        }
        if b.isReadable && b.format != "txt", let pub = try? await ReadiumService.shared.open(b.fileURL) {
            if cover == nil { cover = try? await pub.cover().get() }
            title = pub.metadata.title
            author = pub.metadata.authors.map(\.name).joined(separator: ", ")
            pub.close()
        }
        let small = cover.flatMap { Self.thumbnail($0) }
        update(id) { e in
            if let small, (try? small.write(to: e.coverURL)) != nil { e.hasCover = true }
            if e.zlibId == nil {
                if let t = title, !t.isEmpty { e.title = t }
                if let a = author, !a.isEmpty { e.author = a }
            }
        }
    }

    private static func thumbnail(_ img: UIImage) -> Data? {
        let w: CGFloat = 400
        let scale = min(1, w / max(img.size.width, 1))
        let size = CGSize(width: img.size.width * scale, height: img.size.height * scale)
        let r = UIGraphicsImageRenderer(size: size, format: { let f = UIGraphicsImageRendererFormat(); f.scale = 1; return f }())
        return r.image { _ in img.draw(in: CGRect(origin: .zero, size: size)) }.jpegData(compressionQuality: 0.82)
    }
}
