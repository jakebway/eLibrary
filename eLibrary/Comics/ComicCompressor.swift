import Foundation
import UIKit
import ImageIO
import UniformTypeIdentifiers

/// "Space Saver": every comic is kept as a CBZ of HEIC pages sized for this screen (the unfolded one on a foldable).
/// Usually a third of the size or less, and pages open faster. A comic is never converted twice.
enum ComicCompressor {
    static let quality: CGFloat = 0.62
    static let markerName = "elibrary.json"

    /// Always on: every comic is stored sized for this device.
    static let enabled = true

    /// Longest side of a stored page, in pixels: this device's biggest screen (the unfolded one on the iPhone Duo,
    /// remembered while folded), so a page is exactly as sharp as this device can show it. A bigger screen keeps more
    /// detail, a smaller one less.
    @MainActor static var targetPixel: CGFloat {
        let b = UIScreen.main.nativeBounds
        let d = UserDefaults.standard
        let biggest = max(max(b.width, b.height), CGFloat(d.double(forKey: "largestScreenPixel")))
        d.set(Double(biggest), forKey: "largestScreenPixel")
        return min(4096, max(960, biggest))
    }

    struct Outcome {
        var url: URL
        var before: Int64
        var after: Int64
        var worthIt: Bool { after < before - before / 20 }      // at least 5% smaller
    }

    private static func ext(of data: Data) -> String {
        let b = [UInt8](data.prefix(12))
        if b.count >= 3, b[0] == 0xFF, b[1] == 0xD8 { return "jpg" }
        if b.count >= 4, b[0] == 0x89, b[1] == 0x50, b[2] == 0x4E, b[3] == 0x47 { return "png" }
        if b.count >= 3, b[0] == 0x47, b[1] == 0x49, b[2] == 0x46 { return "gif" }
        if b.count >= 12, b[0] == 0x52, b[1] == 0x49, b[8] == 0x57, b[9] == 0x45 { return "webp" }
        return "jpg"
    }

    private static func heic(_ image: CGImage) -> Data? {
        let data = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(data, UTType.heic.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(dest, image, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
        return CGImageDestinationFinalize(dest) ? data as Data : nil
    }

    /// True when the file is already in the library format (our marker, PanelSnap's, or HEIC pages).
    static func isOptimized(_ url: URL) -> Bool {
        guard ComicOpener.sniff(url) == .cbz, let z = try? MiniZip.Reader(url: url) else { return false }
        var checked = 0
        for e in z.entries where e.isFile {
            let name = e.path.lowercased()
            if name == markerName || name == "panelsnap.json" { return true }
            let ext = (name as NSString).pathExtension
            if ArchiveNames.imageExtensions.contains(ext) {
                if ext == "heic" || ext == "heif" { return true }
                checked += 1
                if checked >= 3 { return false }
            }
        }
        return false
    }

    static func fileSize(_ url: URL) -> Int64 { Int64((try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0) }

    /// Writes the smaller copy to a temporary file and reports the sizes. The caller decides whether to swap it in.
    static func compress(_ url: URL, maxPixel: CGFloat) throws -> Outcome {
        let source = try ComicOpener.open(url: url)
        guard source.pageCount > 0 else { throw ComicError.noPages }
        let tmp = ComicPaths.caches.appendingPathComponent("compress-" + UUID().uuidString + ".cbz")
        do {
            let zip = try MiniZip.Writer(url: tmp)
            try zip.add(markerName, data: Data("{\"format\":\"heic\",\"version\":1}".utf8))
            if let xml = source.metadataXML() { try zip.add("ComicInfo.xml", data: xml) }
            for i in 0..<source.pageCount {
                try Task.checkCancellation()
                try autoreleasepool {
                    let original = try? source.pageData(at: i)
                    var out: Data?
                    var name = "heic"
                    if let cg = source.pageImage(at: i, maxPixel: maxPixel), let h = heic(cg) { out = h }
                    // Never make a page bigger: if the original is already smaller, keep it as it is.
                    if let o = original, out == nil || o.count <= out!.count { out = o; name = ext(of: o) }
                    guard let data = out else { throw ComicError.unreadable }
                    try zip.add(String(format: "%05d.%@", i + 1, name), data: data)
                }
            }
            try zip.finish()
        } catch {
            try? FileManager.default.removeItem(at: tmp)
            throw error
        }
        let outcome = Outcome(url: tmp, before: fileSize(url), after: fileSize(tmp))
        if !outcome.worthIt { try? FileManager.default.removeItem(at: tmp) }
        return outcome
    }
}

/// Shrinks comics one at a time in the background, biggest first, and swaps the smaller file into the library.
@MainActor
final class ComicOptimizer: ObservableObject {
    static let shared = ComicOptimizer()
    @Published private(set) var working: String?          // id of the comic being shrunk
    private var queue: [String] = []
    private var running = false

    /// Queues every comic that hasn't been shrunk yet (called after a library scan).
    func catchUp(_ library: LibraryStore) {
        guard ComicCompressor.enabled else { return }
        let todo = library.books.filter { LocalBook.comicFormats.contains($0.format) && $0.optimized != true }
            .map { ($0.id, ComicCompressor.fileSize(library.fileURL(for: $0))) }
            .sorted { $0.1 > $1.1 }.map(\.0)
        for id in todo where !queue.contains(id) { queue.append(id) }
        run(library)
    }

    func enqueue(_ id: String, library: LibraryStore) {
        guard ComicCompressor.enabled, !queue.contains(id) else { return }
        queue.append(id)
        run(library)
    }

    private func run(_ library: LibraryStore) {
        guard !running else { return }
        running = true
        Task {
            while !queue.isEmpty {
                let id = queue.removeFirst()
                // Never swap the file under a comic that is open; it gets its turn next time.
                guard let book = library.books.first(where: { $0.id == id }), book.optimized != true, library.openID != id else { continue }
                working = id
                let url = library.fileURL(for: book)
                let px = ComicCompressor.targetPixel
                let result: (done: Bool, out: ComicCompressor.Outcome?) = await Task.detached(priority: .utility) { () -> (done: Bool, out: ComicCompressor.Outcome?) in
                    if ComicCompressor.isOptimized(url) { return (true, nil) }
                    guard let o = try? ComicCompressor.compress(url, maxPixel: px) else { return (false, nil) }
                    return (true, o.worthIt ? o : nil)
                }.value
                working = nil
                if library.openID == id { if let o = result.out { try? FileManager.default.removeItem(at: o.url) }; continue }
                // Not worth it, or unreadable: marked done either way so it isn't tried again on every launch.
                if let o = result.out { library.replaceComicFile(id, with: o.url) } else { library.markOptimized(id) }
            }
            running = false
        }
    }
}
