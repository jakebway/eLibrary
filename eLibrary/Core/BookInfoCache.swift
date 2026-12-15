import SwiftUI

/// Full book details (format, size, pages, summary), fetched ahead of time and kept on disk, so the detail sheet
/// opens already complete. Shelf and search rows quietly prefetch what's on screen; opening a sheet jumps the queue.
@MainActor
final class BookInfoCache {
    static let shared = BookInfoCache()

    private var full: [String: ZBook] = [:]
    private var similarOf: [String: [ZBook]] = [:]
    private var inflight: [String: Task<ZBook?, Never>] = [:]
    private var failed: Set<String> = []
    private var queue: [ZBook] = []
    private var running = 0
    private let maxRunning = 3

    private var file: URL { FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("book-details.json") }

    private init() {
        if let d = try? Data(contentsOf: file), let s = try? JSONDecoder().decode([String: ZBook].self, from: d) { full = s }
    }

    private func save() {
        let snapshot = Dictionary(uniqueKeysWithValues: full.suffix(400).map { ($0.key, $0.value) })
        let url = file
        Task.detached(priority: .utility) { if let d = try? JSONEncoder().encode(snapshot) { try? d.write(to: url, options: .atomic) } }
    }

    /// The best version of this book we already have, instantly.
    func best(_ b: ZBook) -> ZBook { full[b.id].map { Self.merge(b, $0) } ?? b }
    func cachedSimilar(_ b: ZBook) -> [ZBook] { similarOf[b.id] ?? [] }

    /// Fetches the details now (or joins a fetch already running). Safe to call from several places.
    func details(for b: ZBook) async -> ZBook {
        if let f = full[b.id] { return Self.merge(b, f) }
        if let t = inflight[b.id] { return (await t.value).map { Self.merge(b, $0) } ?? b }
        let t = Task<ZBook?, Never> { try? await ZAPI.shared.details(b) }
        inflight[b.id] = t
        let r = await t.value
        inflight[b.id] = nil
        if let r { full[b.id] = r; save(); return Self.merge(b, r) }
        return b
    }

    func similar(for b: ZBook) async -> [ZBook] {
        if let s = similarOf[b.id] { return s }
        let s = (try? await ZAPI.shared.similar(b)) ?? []
        if !s.isEmpty { similarOf[b.id] = s }
        return s
    }

    /// Low-priority warm-up for books that are visible or likely to be tapped.
    func prefetch(_ books: [ZBook]) {
        for b in books where full[b.id] == nil && inflight[b.id] == nil && !failed.contains(b.id) && !queue.contains(where: { $0.id == b.id }) {
            queue.append(b)
        }
        pump()
    }

    private func pump() {
        while running < maxRunning, !queue.isEmpty {
            let b = queue.removeFirst()
            guard full[b.id] == nil else { continue }
            running += 1
            Task {
                let r = await details(for: b)
                if full[b.id] == nil { failed.insert(b.id) }
                _ = r
                running -= 1
                pump()
            }
        }
    }

    /// Details win for facts, but never lose a cover or summary the list already had.
    private static func merge(_ old: ZBook, _ new: ZBook) -> ZBook {
        var m = new
        if m.cover == nil { m.cover = old.cover }
        if m.summary == nil { m.summary = old.summary }
        if m.format == nil { m.format = old.format }
        return m
    }
}
