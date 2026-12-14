import SwiftUI

struct LocalBook: Identifiable, Codable, Hashable {
    var id: String = UUID().uuidString
    var title: String
    var author: String
    var fileName: String
    var format: String
    var addedAt = Date()
    var lastOpened: Date?
    var progress: Double = 0
    var locator: String?
    var remoteID: String?
    var hasCover = false

    var finished: Bool { progress >= 0.985 }
    var started: Bool { progress > 0.005 && !finished }
    var readable: Bool { SearchFilters.readable.contains(format.lowercased()) }
}

/// The books on this device: files in Documents/Books (visible in the Files app) plus an index with covers and progress.
@MainActor
final class LibraryStore: ObservableObject {
    @Published private(set) var books: [LocalBook] = []
    @Published var importing = 0

    private let fm = FileManager.default
    private let booksDir: URL
    private let supportDir: URL
    private let coversDir: URL
    private var indexURL: URL { supportDir.appendingPathComponent("library.json") }
    private let coverCache = NSCache<NSString, UIImage>()
    private var saveTask: Task<Void, Never>?

    init() {
        let docs = fm.urls(for: .documentDirectory, in: .userDomainMask)[0]
        booksDir = docs.appendingPathComponent("Books", isDirectory: true)
        supportDir = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("eLibrary", isDirectory: true)
        coversDir = supportDir.appendingPathComponent("Covers", isDirectory: true)
        for d in [booksDir, supportDir, coversDir] { try? fm.createDirectory(at: d, withIntermediateDirectories: true) }
        if let data = try? Data(contentsOf: indexURL), let list = try? JSONDecoder().decode([LocalBook].self, from: data) { books = list }
        books.removeAll { !fm.fileExists(atPath: booksDir.appendingPathComponent($0.fileName).path) }
        Task { await rescan() }
    }

    func fileURL(for b: LocalBook) -> URL { booksDir.appendingPathComponent(b.fileName) }
    func localCopy(ofRemote id: String) -> LocalBook? { books.first { $0.remoteID == id } }

    // MARK: - Importing

    /// Adds files the user picked or opened from elsewhere (copies them in).
    func importFiles(_ urls: [URL]) async {
        for url in urls {
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            _ = await add(from: url, meta: nil, move: false)
        }
    }

    /// Adds a finished download (moves the file in) with what Z-Library knows about it.
    @discardableResult
    func add(from url: URL, meta: ZBook?, move: Bool) async -> LocalBook? {
        importing += 1; defer { importing -= 1 }
        let ext = (meta?.format ?? url.pathExtension).lowercased()
        let baseName: String = {
            if let m = meta { return Self.safeName("\(m.title) - \(m.author)") }
            return Self.safeName(url.deletingPathExtension().lastPathComponent)
        }()
        let dest = uniqueURL(base: baseName, ext: ext)
        do {
            if move { try fm.moveItem(at: url, to: dest) } else { try fm.copyItem(at: url, to: dest) }
        } catch { return nil }
        return await register(dest, meta: meta)
    }

    private func register(_ file: URL, meta: ZBook?) async -> LocalBook? {
        let ext = file.pathExtension.lowercased()
        var info = BookInfo()
        if SearchFilters.readable.contains(ext) { info = await ReadiumEnv.shared.inspect(file) }
        var book = LocalBook(
            title: meta?.title ?? info.title ?? file.deletingPathExtension().lastPathComponent,
            author: meta?.author ?? info.author ?? "",
            fileName: file.lastPathComponent, format: ext, remoteID: meta?.id)
        if book.author == "Unknown author" { book.author = info.author ?? "" }
        var image: UIImage?
        if let cover = meta?.cover, let (data, _) = try? await URLSession.shared.data(from: cover), let img = UIImage(data: data), img.size.width > 40 { image = img }
        if image == nil { image = info.cover }
        if let image, let jpg = image.jpegData(compressionQuality: 0.85) {
            try? jpg.write(to: coverURL(book.id)); book.hasCover = true
        }
        books.insert(book, at: 0)
        persist()
        return book
    }

    /// Picks up books dropped into the Books folder with the Files app.
    func rescan() async {
        let known = Set(books.map(\.fileName))
        let files = (try? fm.contentsOfDirectory(at: booksDir, includingPropertiesForKeys: nil)) ?? []
        for f in files where !known.contains(f.lastPathComponent) && !f.lastPathComponent.hasPrefix(".") {
            _ = await register(f, meta: nil)
        }
    }

    // MARK: - Changes

    func markOpened(_ id: String) { update(id) { $0.lastOpened = Date() } }

    func saveProgress(_ id: String, progress: Double, locator: String?) {
        update(id) { $0.progress = progress; $0.locator = locator }
    }

    func setFinished(_ id: String, _ done: Bool) {
        update(id) { $0.progress = done ? 1 : 0; if !done { $0.locator = nil } }
    }

    func delete(_ b: LocalBook) {
        try? fm.removeItem(at: fileURL(for: b))
        try? fm.removeItem(at: coverURL(b.id))
        coverCache.removeObject(forKey: b.id as NSString)
        books.removeAll { $0.id == b.id }
        persist()
    }

    func move(from: IndexSet, to: Int) { books.move(fromOffsets: from, toOffset: to); persist() }

    private func update(_ id: String, _ change: (inout LocalBook) -> Void) {
        guard let i = books.firstIndex(where: { $0.id == id }) else { return }
        change(&books[i])
        persist(debounced: true)
    }

    // MARK: - Covers

    private func coverURL(_ id: String) -> URL { coversDir.appendingPathComponent(id + ".jpg") }

    func cover(for b: LocalBook) -> UIImage? {
        guard b.hasCover else { return nil }
        if let c = coverCache.object(forKey: b.id as NSString) { return c }
        guard let img = UIImage(contentsOfFile: coverURL(b.id).path) else { return nil }
        coverCache.setObject(img, forKey: b.id as NSString)
        return img
    }

    // MARK: - Saving

    private func persist(debounced: Bool = false) {
        saveTask?.cancel()
        let snapshot = books, url = indexURL
        saveTask = Task {
            if debounced { try? await Task.sleep(nanoseconds: 800_000_000) }
            if Task.isCancelled { return }
            if let data = try? JSONEncoder().encode(snapshot) { try? data.write(to: url, options: .atomic) }
        }
    }

    private func uniqueURL(base: String, ext: String) -> URL {
        var n = 1
        var url = booksDir.appendingPathComponent("\(base).\(ext)")
        while fm.fileExists(atPath: url.path) {
            n += 1
            url = booksDir.appendingPathComponent("\(base) \(n).\(ext)")
        }
        return url
    }

    static func safeName(_ s: String) -> String {
        let bad = CharacterSet(charactersIn: "/\\:*?\"<>|\n\r\t")
        var t = s.components(separatedBy: bad).joined(separator: " ")
        t = t.replacingOccurrences(of: " {2,}", with: " ", options: .regularExpression).trimmingCharacters(in: .whitespaces)
        if t.count > 90 { t = String(t.prefix(90)).trimmingCharacters(in: .whitespaces) }
        return t.isEmpty ? "Book" : t
    }
}
