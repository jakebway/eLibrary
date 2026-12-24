import SwiftUI
import UniformTypeIdentifiers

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

    // Comics (all optional, so libraries saved before comics existed still load)
    var pageCount: Int?
    var comicPage: Int?
    var comicPanel: Int?            // -1 = whole page
    var verticalScroll: Bool?
    var snapPanels: Bool?           // nil = follow Settings
    var rightToLeft: Bool?          // nil = what the comic's own info says
    var optimized: Bool?            // shrunk by Space Saver (or checked and not worth it)
    var hiddenFromRecents: Bool?    // removed from Continue Reading by hand; opening it again brings it back
    var readAsComic: Bool?          // a PDF the user chose to read with the comic reader

    // Reading life (optional for the same reason)
    var bookmarks: [PageMark]?
    var highlights: [BookHighlight]?
    var readSeconds: Double?        // time spent reading this book
    var secondsLeft: Double?        // estimated from your reading speed, refreshed on every page

    static let comicFormats: Set<String> = ["cbz", "cbr", "cb7"]

    var finished: Bool { progress >= 0.985 }
    var started: Bool { progress > 0.005 && !finished }
    var isComic: Bool { Self.comicFormats.contains(format.lowercased()) || (readAsComic == true && format.lowercased() == "pdf") }
    var readable: Bool { isComic || SearchFilters.readable.contains(format.lowercased()) }
}

/// A saved place in a book, like a dog-eared page.
struct PageMark: Codable, Hashable, Identifiable {
    var id = UUID().uuidString
    var locator: String
    var page: Int
    var chapter: String
    var date = Date()
}

/// A passage you highlighted, with an optional note. Its place is the chapter and the character range in that
/// chapter's text, so it lands on the same words whatever the screen size or text settings.
struct BookHighlight: Codable, Hashable, Identifiable {
    var id = UUID().uuidString
    var href: String
    var start: Int
    var end: Int
    var text: String
    var note: String?
    var color: String = "yellow"
    /// How far through the chapter it starts (0...1), for page numbers and as a fallback.
    var progression: Double
    var date = Date()

    static let colors = ["yellow", "green", "blue", "pink"]
}

/// "2 h 5 min", "12 min", "under a minute".
enum ReadTime {
    static func text(_ seconds: Double) -> String {
        let m = Int((seconds / 60).rounded())
        if m < 1 { return "under a minute" }
        if m < 60 { return "\(m) min" }
        let h = m / 60, r = m % 60
        return r == 0 ? "\(h) h" : "\(h) h \(r) min"
    }
}

/// The books on this device: files in Documents/Books (visible in the Files app) plus an index with covers and progress.
@MainActor
final class LibraryStore: ObservableObject {
    @Published private(set) var books: [LocalBook] = []
    /// The shelf order (set by dragging covers or by the "arrange by" menu): book ids, first to last.
    @Published private(set) var manualOrder: [String] = UserDefaults.standard.stringArray(forKey: "libraryManualOrder") ?? []
    /// Your own groups of books (like Apple Books collections): a book can be in several, and nothing moves on disk.
    @Published private(set) var collections: [BookCollection] = {
        guard let d = UserDefaults.standard.data(forKey: "libraryCollections") else { return [] }
        return (try? JSONDecoder().decode([BookCollection].self, from: d)) ?? []
    }()
    @Published var importing = 0
    /// Books being converted right now (book id → target format), and the last conversion that failed.
    @Published private(set) var converting: [String: String] = [:]
    @Published var convertError: String?
    /// Name of the folder chosen for storage, or nil while using the default folder.
    @Published private(set) var storageName: String?
    @Published var storageNote: String?
    /// The book open in a reader right now (Space Saver never swaps a file that's being read).
    var openID: String?

    private let fm = FileManager.default
    private var booksDir: URL
    private let defaultBooksDir: URL
    private var scopedFolder: URL?
    private let supportDir: URL
    private let coversDir: URL
    private var indexURL: URL { supportDir.appendingPathComponent("library.json") }
    private let coverCache = NSCache<NSString, UIImage>()
    private var saveTask: Task<Void, Never>?
    /// The shelf is written here, off the main thread and in order.
    private let saveQueue = DispatchQueue(label: "elibrary.library-save", qos: .utility)
    /// Books whose file disappeared (deleted in Files, or their folder became unavailable), by file name. If the file comes
    /// back, so do its place, highlights, bookmarks and reading time.
    private var missing: [String: LocalBook] = [:]
    private var missingURL: URL { supportDir.appendingPathComponent("missing.json") }

    init() {
        let docs = fm.urls(for: .documentDirectory, in: .userDomainMask)[0]
        defaultBooksDir = docs.appendingPathComponent("Books", isDirectory: true)
        booksDir = defaultBooksDir
        supportDir = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("eLibrary", isDirectory: true)
        coversDir = supportDir.appendingPathComponent("Covers", isDirectory: true)
        for d in [defaultBooksDir, supportDir, coversDir] { try? fm.createDirectory(at: d, withIntermediateDirectories: true) }
        restoreChosenFolder()
        if let data = try? Data(contentsOf: missingURL), let m = try? JSONDecoder().decode([String: LocalBook].self, from: data) { missing = m }
        if let data = try? Data(contentsOf: indexURL) {
            if let list = try? JSONDecoder().decode([LocalBook].self, from: data) { books = list }
            else { try? data.write(to: supportDir.appendingPathComponent("library-unreadable.json")) }      // never saved over without a copy
        }
        let gone = books.filter {
            !fm.fileExists(atPath: booksDir.appendingPathComponent($0.fileName).path)
                && !fm.fileExists(atPath: booksDir.appendingPathComponent("." + $0.fileName + ".icloud").path)
        }
        if !gone.isEmpty {
            keepForLater(gone)
            let ids = Set(gone.map(\.id))
            books.removeAll { ids.contains($0.id) }
        }
    }

    func fileURL(for b: LocalBook) -> URL { booksDir.appendingPathComponent(b.fileName) }
    /// The downloaded copy of a Z-Library book (in `format`, when given: a converted copy is a different file).
    func localCopy(ofRemote id: String, format: String? = nil) -> LocalBook? {
        books.first { $0.remoteID == id && (format == nil || $0.format.lowercased() == format!.lowercased()) }
    }

    /// Remembers books that are leaving because their file is out of reach (only the ones with something to lose).
    private func keepForLater(_ list: [LocalBook]) {
        let worth = list.filter { $0.progress > 0 || $0.highlights != nil || $0.bookmarks != nil || $0.readSeconds != nil }
        guard !worth.isEmpty else { return }
        for b in worth { missing[b.fileName] = b }
        if missing.count > 300 {
            let extra = missing.values.sorted { ($0.lastOpened ?? $0.addedAt) < ($1.lastOpened ?? $1.addedAt) }.prefix(missing.count - 300)
            for b in extra { missing[b.fileName] = nil }
        }
        write(missing, to: missingURL)
    }

    /// `fresh` with everything remembered about the same file, if it was on the shelf before.
    private func welcomeBack(_ fresh: LocalBook) -> LocalBook {
        guard var b = missing[fresh.fileName], b.format == fresh.format else { return fresh }
        missing[fresh.fileName] = nil
        write(missing, to: missingURL)
        b.id = fresh.id; b.hasCover = fresh.hasCover; b.addedAt = fresh.addedAt
        b.remoteID = fresh.remoteID ?? b.remoteID
        b.pageCount = fresh.pageCount; b.optimized = fresh.optimized
        return b
    }

    // MARK: - Storage location

    private static let bookmarkKey = "storage.bookmark"

    /// Re-opens the folder the user chose last time (falls back to the default folder if it's gone).
    private func restoreChosenFolder() {
        guard let data = UserDefaults.standard.data(forKey: Self.bookmarkKey) else { return }
        var stale = false
        if let url = try? URL(resolvingBookmarkData: data, options: [], relativeTo: nil, bookmarkDataIsStale: &stale),
           url.startAccessingSecurityScopedResource() {
            scopedFolder = url; booksDir = url; storageName = url.lastPathComponent
            if stale, let fresh = try? url.bookmarkData() { UserDefaults.standard.set(fresh, forKey: Self.bookmarkKey) }
        } else {
            storageNote = "The folder you chose isn't available any more, so eLibrary is using its default folder."
            UserDefaults.standard.removeObject(forKey: Self.bookmarkKey)
        }
    }

    /// Stores books in a folder picked with the file picker. `moveBooks` carries the current books over.
    @discardableResult
    func useFolder(_ url: URL, moveBooks: Bool) async -> Bool {
        let opened = url.startAccessingSecurityScopedResource()
        let probe = url.appendingPathComponent(".elibrary-write-test")
        guard (try? Data().write(to: probe)) != nil, let bookmark = try? url.bookmarkData() else {
            if opened { url.stopAccessingSecurityScopedResource() }
            storageNote = "eLibrary can't save into that folder. Pick one that's on this iPhone or in iCloud Drive."
            return false
        }
        try? fm.removeItem(at: probe)
        await relocate(to: url, move: moveBooks)
        scopedFolder?.stopAccessingSecurityScopedResource()
        scopedFolder = url
        UserDefaults.standard.set(bookmark, forKey: Self.bookmarkKey)
        storageName = url.lastPathComponent
        storageNote = nil
        await rescan()
        return true
    }

    /// Goes back to eLibrary's own folder (On My iPhone → eLibrary → Books).
    func useDefaultStorage(moveBooks: Bool) async {
        await relocate(to: defaultBooksDir, move: moveBooks)
        scopedFolder?.stopAccessingSecurityScopedResource()
        scopedFolder = nil
        UserDefaults.standard.removeObject(forKey: Self.bookmarkKey)
        storageName = nil
        storageNote = nil
        await rescan()
    }

    /// Copies books into the new folder and then removes them from the old one, or just forgets them (`move` false).
    private func relocate(to newDir: URL, move: Bool) async {
        let old = booksDir
        if newDir.standardizedFileURL == old.standardizedFileURL { return }
        importing += 1; defer { importing -= 1 }
        if move {
            let jobs = books.map { ($0.id, old.appendingPathComponent($0.fileName), $0.fileName) }
            let moved: [String: String] = await Task.detached {
                let fm = FileManager.default
                var done: [String: String] = [:]
                for (id, src, name) in jobs {
                    guard fm.fileExists(atPath: src.path) else { continue }
                    let ext = (name as NSString).pathExtension, stem = (name as NSString).deletingPathExtension
                    var dest = newDir.appendingPathComponent(name), n = 1
                    while fm.fileExists(atPath: dest.path) { n += 1; dest = newDir.appendingPathComponent("\(stem) \(n).\(ext)") }
                    if (try? fm.copyItem(at: src, to: dest)) != nil { try? fm.removeItem(at: src); done[id] = dest.lastPathComponent }
                }
                return done
            }.value
            books = books.compactMap { var b = $0; guard let n = moved[b.id] else { return nil }; b.fileName = n; return b }
        } else {
            keepForLater(books)
            for b in books { try? fm.removeItem(at: coverURL(b.id)) }
            books = []
        }
        booksDir = newDir
        persist()
    }

    // MARK: - Importing

    /// What the Add from Files picker lets you choose: books, PDFs and comic archives.
    static var pickerTypes: [UTType] {
        [.epub, .pdf, .plainText, .zip]
            + ["com.jakebway.elibrary.cbz", "com.jakebway.elibrary.cbr", "com.jakebway.elibrary.cb7"].map { UTType(importedAs: $0) }
            + ["rar", "7z"].compactMap { UTType(filenameExtension: $0) }
    }

    /// Adds files the user picked or opened from elsewhere (copies them in).
    func importFiles(_ urls: [URL]) async {
        for url in urls {
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            _ = await add(from: url, meta: nil, move: false)
        }
    }

    /// Converts a book on the shelf to another format and adds the result beside it (the original stays).
    func convert(_ b: LocalBook, to format: String) {
        guard converting[b.id] == nil else { return }
        converting[b.id] = format
        let src = fileURL(for: b)
        Task {
            defer { converting[b.id] = nil }
            do {
                let out = try await Converter.convert(src, from: b.format, to: format, title: b.title, author: b.author)
                let ext = format.lowercased()
                let dest = uniqueURL(base: Self.safeName(b.author.isEmpty ? b.title : "\(b.title) - \(b.author)"), ext: ext)
                try fm.moveItem(at: out, to: dest)
                guard let added = await register(dest, meta: nil) else { throw Converter.Failure.failed("Couldn't save the file.") }
                // Keep the name and cover the original had, and keep a comic in Comics when it becomes a PDF.
                update(added.id) { n in
                    n.title = b.title
                    if !b.author.isEmpty { n.author = b.author }
                    if b.isComic && ext == "pdf" { n.readAsComic = true }
                }
                if b.hasCover, !added.hasCover, (try? fm.copyItem(at: coverURL(b.id), to: coverURL(added.id))) != nil {
                    update(added.id) { $0.hasCover = true }
                }
            } catch {
                convertError = "Couldn't convert \u{201C}\(b.title)\u{201D} to \(format.uppercased()). " + ((error as? LocalizedError)?.errorDescription ?? error.localizedDescription)
            }
        }
    }

    /// Adds a finished download (moves the file in) with what Z-Library knows about it.
    @discardableResult
    func add(from url: URL, meta: ZBook?, move: Bool) async -> LocalBook? {
        importing += 1; defer { importing -= 1 }
        let ext = Self.normalized((meta?.format ?? url.pathExtension).lowercased(), file: url)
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

    /// Archives that arrive as .zip/.rar/.7z are comics; the bytes decide when the name doesn't say.
    static func normalized(_ ext: String, file: URL) -> String {
        switch ext {
        case "zip": return "cbz"
        case "rar": return "cbr"
        case "7z": return "cb7"
        case "cbz", "cbr", "cb7", "epub", "pdf", "txt", "mobi", "azw3", "fb2", "djvu": return ext
        default:
            switch ComicOpener.sniff(file) {
            case .cbz: return "cbz"
            case .cbr: return "cbr"
            case .cb7: return "cb7"
            case .pdf: return "pdf"
            default: return ext
            }
        }
    }

    private func register(_ file: URL, meta: ZBook?) async -> LocalBook? {
        let ext = file.pathExtension.lowercased()
        if LocalBook.comicFormats.contains(ext), meta == nil { return await registerComic(file) }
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
        book = welcomeBack(book)
        books.insert(book, at: 0)
        persist()
        return book
    }

    /// A comic: its name and writer come from the file name and its ComicInfo.xml, the cover is its first page.
    private func registerComic(_ file: URL, optimized: Bool = false) async -> LocalBook? {
        let info = await Task.detached(priority: .userInitiated) { ComicArrival.read(file) }.value
        var book = LocalBook(title: info?.title ?? file.deletingPathExtension().lastPathComponent, author: info?.author ?? "",
                             fileName: file.lastPathComponent, format: file.pathExtension.lowercased())
        book.pageCount = info?.pageCount
        if info?.rtl == true { book.rightToLeft = true }
        if optimized { book.optimized = true }
        if let jpg = info?.cover?.jpegData(compressionQuality: 0.85) {
            try? jpg.write(to: coverURL(book.id)); book.hasCover = true
        }
        book = welcomeBack(book)
        books.insert(book, at: 0)
        persist()
        if !optimized { ComicOptimizer.shared.enqueue(book.id, library: self) }
        return book
    }

    /// A file finished downloading in the browser. Comics go through Space Saver first, then onto the shelf.
    /// Returns the book and how many bytes Space Saver saved.
    func addDownload(_ url: URL) async -> (book: LocalBook?, saved: Int64) {
        let ext = Self.normalized(url.pathExtension.lowercased(), file: url)
        guard LocalBook.comicFormats.contains(ext) else { return (await add(from: url, meta: nil, move: true), 0) }
        importing += 1; defer { importing -= 1 }
        var file = url
        if file.pathExtension.lowercased() != ext {
            let renamed = file.deletingPathExtension().appendingPathExtension(ext)
            if (try? fm.moveItem(at: file, to: renamed)) != nil { file = renamed }
        }
        var saved: Int64 = 0
        var shrunk = false
        if ComicCompressor.enabled {
            let px = ComicCompressor.targetPixel
            let source = file
            if let o = await Task.detached(priority: .userInitiated, operation: { try? ComicCompressor.compress(source, maxPixel: px) }).value {
                if o.worthIt {
                    saved = o.before - o.after
                    let stem = file.deletingPathExtension().lastPathComponent
                    try? fm.removeItem(at: file)
                    file = o.url.deletingLastPathComponent().appendingPathComponent(stem + ".cbz")
                    try? fm.removeItem(at: file)
                    try? fm.moveItem(at: o.url, to: file)
                }
                shrunk = true
            }
        }
        let dest = uniqueURL(base: Self.safeName(file.deletingPathExtension().lastPathComponent), ext: file.pathExtension.lowercased())
        guard (try? fm.moveItem(at: file, to: dest)) != nil else { return (nil, 0) }
        return (await registerComic(dest, optimized: shrunk), saved)
    }

    private var scanning: Task<Void, Never>?

    /// Picks up books dropped into the Books folder with the Files app, and lets go of ones deleted there.
    /// Only one scan runs at a time (launch, foreground and the store itself all ask), so a file is never added twice.
    func rescan() async {
        if let running = scanning { await running.value; return }
        let t = Task { await scanNow() }
        scanning = t
        await t.value
        scanning = nil
    }

    private func scanNow() async {
        guard let files = try? fm.contentsOfDirectory(at: booksDir, includingPropertiesForKeys: nil) else { return }
        let names = Set(files.map(\.lastPathComponent))
        // A book whose file is gone (deleted in the Files app) leaves the shelf. A file iCloud has offloaded shows up
        // as ".name.icloud" and still counts as there.
        let gone = books.filter { !names.contains($0.fileName) && !names.contains("." + $0.fileName + ".icloud") }
        let leaving = gone.filter { $0.id != openID }
        keepForLater(leaving)
        for b in leaving { remove(b) }
        let bookTypes: Set<String> = ["epub", "pdf", "mobi", "azw3", "fb2", "txt", "cbz", "cbr", "cb7", "djvu"]
        for f in files where !f.lastPathComponent.hasPrefix(".") && bookTypes.contains(f.pathExtension.lowercased()) {
            guard !books.contains(where: { $0.fileName == f.lastPathComponent }) else { continue }
            _ = await register(f, meta: nil)
        }
        ComicOptimizer.shared.catchUp(self)
    }

    /// Takes a book off the shelf, with its cover, panels and collection places. Its file is not touched.
    private func remove(_ b: LocalBook) {
        try? fm.removeItem(at: PanelCache.fileURL(for: b.id))
        try? fm.removeItem(at: coverURL(b.id))
        coverCache.removeObject(forKey: b.id as NSString)
        books.removeAll { $0.id == b.id }
        for i in collections.indices { collections[i].bookIDs.removeAll { $0 == b.id } }
        saveCollections()
        persist()
    }

    /// Writes the shelf right now (the app is going to the background), instead of waiting for the usual pause.
    func flush() {
        saveTask?.cancel()
        write(books, to: indexURL)
        saveQueue.sync {}
    }

    // MARK: - Changes

    func markOpened(_ id: String) { update(id) { $0.lastOpened = Date(); $0.hiddenFromRecents = nil } }
    func hideFromRecents(_ id: String) { update(id) { $0.hiddenFromRecents = true } }

    func setBookmarks(_ id: String, _ marks: [PageMark]) { update(id) { $0.bookmarks = marks.isEmpty ? nil : marks } }
    func setHighlights(_ id: String, _ list: [BookHighlight]) { update(id) { $0.highlights = list.isEmpty ? nil : list } }

    /// Adds reading time.
    func addReading(_ id: String, seconds: Double) { update(id) { $0.readSeconds = ($0.readSeconds ?? 0) + seconds } }

    /// Start a custom order from what is on screen now (books not in it yet keep their place at the end).
    func seedManualOrder(_ ids: [String]) {
        guard manualOrder.isEmpty || Set(ids).subtracting(manualOrder).count > 0 else { return }
        let known = Set(ids)
        manualOrder = ids + manualOrder.filter { !known.contains($0) }
        UserDefaults.standard.set(manualOrder, forKey: "libraryManualOrder")
    }

    /// Replace the shelf's order (used by the "arrange by" menu).
    func setOrder(_ ids: [String]) {
        manualOrder = ids
        UserDefaults.standard.set(manualOrder, forKey: "libraryManualOrder")
    }

    /// Put `id` where `target` is; the books in between slide over.
    func moveInOrder(_ id: String, to target: String) {
        guard id != target, let from = manualOrder.firstIndex(of: id), let to = manualOrder.firstIndex(of: target) else { return }
        manualOrder.move(fromOffsets: IndexSet(integer: from), toOffset: to > from ? to + 1 : to)
        UserDefaults.standard.set(manualOrder, forKey: "libraryManualOrder")
    }

    /// A page was turned: the new place, the time spent on the last one, and the latest "time left" estimate, as one change.
    func saveProgress(_ id: String, progress: Double, locator: String?, seconds: Double = 0, left: Double? = nil) {
        update(id) { b in
            b.progress = progress
            b.locator = locator
            if seconds > 0 { b.readSeconds = (b.readSeconds ?? 0) + seconds }
            if let left { b.secondsLeft = left }
        }
    }

    func setFinished(_ id: String, _ done: Bool) {
        update(id) { $0.progress = done ? 1 : 0; if !done { $0.locator = nil } }
    }

    // MARK: Comics

    func saveComicProgress(_ id: String, page: Int, panel: Int, pageCount: Int, finished: Bool) {
        update(id) {
            $0.comicPage = page
            $0.comicPanel = panel
            $0.pageCount = pageCount
            // Kept just under "finished" until the last page is really done, so the shelf never ticks it off early.
            $0.progress = finished ? 1 : min(0.98, Double(page + 1) / Double(max(pageCount, 1)))
        }
    }

    func setComicReading(_ id: String, vertical: Bool? = nil, snap: Bool? = nil, rtl: Bool? = nil) {
        update(id) {
            if let vertical { $0.verticalScroll = vertical }
            if let snap { $0.snapPanels = snap }
            if let rtl { $0.rightToLeft = rtl }
        }
    }

    func setReadAsComic(_ id: String, _ on: Bool) { update(id) { $0.readAsComic = on } }

    func markOptimized(_ id: String) { update(id) { $0.optimized = true } }

    /// Space Saver finished: the smaller CBZ takes the old file's place (a CBR or CB7 becomes a CBZ).
    func replaceComicFile(_ id: String, with tmp: URL) {
        guard let b = books.first(where: { $0.id == id }) else { try? fm.removeItem(at: tmp); return }
        let old = fileURL(for: b)
        let stem = (b.fileName as NSString).deletingPathExtension
        var dest = booksDir.appendingPathComponent(stem + ".cbz")
        if dest.standardizedFileURL != old.standardizedFileURL, fm.fileExists(atPath: dest.path) { dest = uniqueURL(base: stem, ext: "cbz") }
        do {
            if dest.standardizedFileURL == old.standardizedFileURL {
                _ = try fm.replaceItemAt(old, withItemAt: tmp)
            } else {
                try fm.moveItem(at: tmp, to: dest)
                try? fm.removeItem(at: old)
            }
        } catch {
            try? fm.removeItem(at: tmp)
            return
        }
        update(id) { $0.fileName = dest.lastPathComponent; $0.format = "cbz"; $0.optimized = true }
    }

    func delete(_ b: LocalBook) {
        try? fm.removeItem(at: fileURL(for: b))
        remove(b)
    }

    // MARK: Collections

    private func saveCollections() {
        UserDefaults.standard.set(try? JSONEncoder().encode(collections), forKey: "libraryCollections")
    }

    @discardableResult
    func createCollection(_ name: String, with bookID: String? = nil) -> String? {
        let n = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !n.isEmpty else { return nil }
        if let existing = collections.first(where: { $0.name.caseInsensitiveCompare(n) == .orderedSame }) {
            if let bookID { addToCollection(bookID, existing.id) }
            return existing.id
        }
        let c = BookCollection(name: n, bookIDs: bookID.map { [$0] } ?? [])
        collections.append(c)
        saveCollections()
        return c.id
    }

    func renameCollection(_ id: String, to name: String) {
        let n = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !n.isEmpty, let i = collections.firstIndex(where: { $0.id == id }) else { return }
        collections[i].name = n
        saveCollections()
    }

    func deleteCollection(_ id: String) {
        collections.removeAll { $0.id == id }
        saveCollections()
    }

    func addToCollection(_ bookID: String, _ id: String) {
        guard let i = collections.firstIndex(where: { $0.id == id }), !collections[i].bookIDs.contains(bookID) else { return }
        collections[i].bookIDs.append(bookID)
        saveCollections()
    }

    func removeFromCollection(_ bookID: String, _ id: String) {
        guard let i = collections.firstIndex(where: { $0.id == id }) else { return }
        collections[i].bookIDs.removeAll { $0 == bookID }
        saveCollections()
    }

    func toggleInCollection(_ bookID: String, _ id: String) {
        if collections.first(where: { $0.id == id })?.bookIDs.contains(bookID) == true { removeFromCollection(bookID, id) }
        else { addToCollection(bookID, id) }
    }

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
        // Decoded at the size covers are shown: some books carry covers thousands of pixels tall, which made scrolling stutter.
        guard let data = try? Data(contentsOf: coverURL(b.id)), let img = ImageDecoder.decode(data, maxPixel: 900).map({ UIImage(cgImage: $0) }) else { return nil }
        coverCache.setObject(img, forKey: b.id as NSString)
        return img
    }

    // MARK: - Saving

    private func persist(debounced: Bool = false) {
        saveTask?.cancel()
        guard debounced else { write(books, to: indexURL); return }
        saveTask = Task {
            try? await Task.sleep(nanoseconds: 800_000_000)
            if !Task.isCancelled { write(books, to: indexURL) }
        }
    }

    private func write<T: Encodable>(_ value: T, to url: URL) {
        saveQueue.async { if let data = try? JSONEncoder().encode(value) { try? data.write(to: url, options: .atomic) } }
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


/// A named group of books you made yourself.
struct BookCollection: Codable, Identifiable, Hashable {
    var id = UUID().uuidString
    var name: String
    var bookIDs: [String] = []
}
