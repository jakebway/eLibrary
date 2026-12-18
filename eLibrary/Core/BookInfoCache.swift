import SwiftUI

/// Full book details (format, size, pages, summary), fetched ahead of time and kept on disk, so the detail sheet
/// opens already complete. Shelf and search rows quietly prefetch what's on screen; opening a sheet jumps the queue.
@MainActor
final class BookInfoCache {
    static let shared = BookInfoCache()

    private var full: [String: ZBook] = [:]
    private var similarOf: [String: [ZBook]] = [:]
    private var inflight: [String: Task<ZBook?, Never>] = [:]
    /// Ids, oldest first, so trimming keeps the books looked at most recently.
    private var order: [String] = []
    private var saveTask: Task<Void, Never>?
    private static let keep = 400

    private var file: URL { FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("book-details.json") }

    private init() {
        if let d = try? Data(contentsOf: file), let s = try? JSONDecoder().decode(Saved.self, from: d) {
            order = s.order.filter { s.books[$0] != nil }
            full = s.books
        }
    }

    private struct Saved: Codable { var order: [String]; var books: [String: ZBook] }

    private func remember(_ b: ZBook) {
        full[b.id] = b
        order.removeAll { $0 == b.id }
        order.append(b.id)
        if order.count > Self.keep {
            for id in order.prefix(order.count - Self.keep) { full[id] = nil }
            order.removeFirst(order.count - Self.keep)
        }
        saveTask?.cancel()
        saveTask = Task {
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            guard !Task.isCancelled else { return }
            let s = Saved(order: order, books: full), url = file
            Task.detached(priority: .utility) { if let d = try? JSONEncoder().encode(s) { try? d.write(to: url, options: .atomic) } }
        }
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
        if let r { remember(r); return Self.merge(b, r) }
        return b
    }

    func similar(for b: ZBook) async -> [ZBook] {
        if let s = similarOf[b.id] { return s }
        let s = (try? await ZAPI.shared.similar(b)) ?? []
        if !s.isEmpty { similarOf[b.id] = s }
        return s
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
