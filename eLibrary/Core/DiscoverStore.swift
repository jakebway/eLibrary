import SwiftUI

/// Remembers what Discover showed last, on disk and in memory. Opening the tab or pulling down only adds what's new
/// to the top instead of reloading everything, and your last search is still there when you come back.
@MainActor
final class DiscoverStore: ObservableObject {
    static let shared = DiscoverStore()

    @Published var popular: [ZBook] = []
    @Published var forYou: [ZBook] = []
    @Published var refreshing = false
    @Published var newCount = 0
    /// Why the last refresh didn't bring anything new (shown under the shelves; the saved shelves stay visible).
    @Published var problem: String?

    // Search state survives switching tabs.
    @Published var query = ""
    @Published var results: [ZBook] = []
    @Published var searched = false
    @Published var page = 1
    @Published var hasMore = false

    // The first page of recent searches, so a repeated search still works while Z-Library is limiting requests.
    private var searchCache: [String: [ZBook]] = {
        let d = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("searches.json")
        return (try? Data(contentsOf: d)).flatMap { try? JSONDecoder().decode([String: [ZBook]].self, from: $0) } ?? [:]
    }()
    private var searchOrder: [String] = []

    private func searchKey(_ q: String, _ f: SearchFilters) -> String {
        q.lowercased() + "|" + f.languages.joined(separator: ",") + "|" + f.formats.joined(separator: ",") + "|" + f.order
    }
    func cachedSearch(_ q: String, _ f: SearchFilters) -> [ZBook]? { searchCache[searchKey(q, f)] }
    func cacheSearch(_ q: String, _ f: SearchFilters, _ books: [ZBook]) {
        let k = searchKey(q, f)
        searchOrder.removeAll { $0 == k }; searchOrder.append(k)
        searchCache[k] = books
        while searchOrder.count > 30, let old = searchOrder.first { searchOrder.removeFirst(); searchCache[old] = nil }
        let snapshot = searchCache
        let url = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("searches.json")
        Task.detached(priority: .utility) { if let d = try? JSONEncoder().encode(snapshot) { try? d.write(to: url, options: .atomic) } }
    }

    private var lastRefresh: Date?
    private let keep = 40
    private let staleAfter: TimeInterval = 20 * 60

    private struct Saved: Codable { var popular: [ZBook]; var forYou: [ZBook]; var date: Date? }
    private var file: URL {
        let d = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        return d.appendingPathComponent("discover.json")
    }

    private init() {
        if let data = try? Data(contentsOf: file), let s = try? JSONDecoder().decode(Saved.self, from: data) {
            popular = s.popular; forYou = s.forYou; lastRefresh = s.date
        }
    }

    private func save() {
        let s = Saved(popular: popular, forYou: forYou, date: lastRefresh)
        let url = file
        Task.detached(priority: .utility) { if let d = try? JSONEncoder().encode(s) { try? d.write(to: url, options: .atomic) } }
    }

    /// New books go on top, books already shown keep their place, and the list stays a sensible length.
    private static func merge(_ fresh: [ZBook], into old: [ZBook], keep: Int) -> ([ZBook], Int) {
        let known = Set(old.map(\.id))
        let added = fresh.filter { !known.contains($0.id) }
        return (Array((added + old).prefix(keep)), added.count)
    }

    /// `force` is true for pull to refresh. Otherwise it only refreshes when the saved shelves are stale.
    func refresh(signedIn: Bool, force: Bool) async {
        if !force, let t = lastRefresh, Date().timeIntervalSince(t) < staleAfter, !popular.isEmpty, signedIn == !forYou.isEmpty || !signedIn { return }
        guard !refreshing else { return }
        refreshing = true; defer { refreshing = false }
        var added = 0
        var ok = false
        var failure: Error?
        do {
            let p = try await ZAPI.shared.popular()
            let (m, n) = Self.merge(p, into: popular, keep: keep); popular = m; added += n; ok = true
        } catch { failure = error }
        if signedIn {
            if let r = try? await ZAPI.shared.recommended() {
                let (m, n) = Self.merge(r, into: forYou, keep: keep); forYou = m; added += n; ok = true
            }
        } else { forYou = [] }
        problem = ok ? nil : ((failure as? LocalizedError)?.errorDescription ?? "Couldn't reach Z-Library.")
        newCount = added
        if ok { lastRefresh = Date(); save() }
    }
}

/// Covers load once and are kept, in memory and on disk, so shelves don't flash or refetch when you come back.
///
/// `actor`, not a plain class: `preload(_:)` fires off several concurrent `load(_:)` calls via a task group, and each
/// one reads/writes the `inflight` dictionary. A plain class gave no synchronization for that, so concurrent Tasks
/// could tear the Dictionary's storage mid-mutation - the exact crash this caused ("unrecognized selector sent to
/// instance 0x8000000000000000" out of `Dictionary._Variant.setValue(_:forKey:)`, called from `CoverCache.load`,
/// triggered by `preload`'s task group). `NSCache` is documented thread-safe, so only `inflight` needed the actor.
actor CoverCache {
    static let shared = CoverCache()
    private let mem = NSCache<NSURL, UIImage>()
    private let session: URLSession = {
        let c = URLSessionConfiguration.default
        c.urlCache = URLCache(memoryCapacity: 40 << 20, diskCapacity: 400 << 20)
        c.requestCachePolicy = .returnCacheDataElseLoad
        return URLSession(configuration: c)
    }()

    func cached(_ url: URL) -> UIImage? { mem.object(forKey: url as NSURL) }

    private var inflight: [URL: Task<UIImage?, Never>] = [:]

    /// One download per cover, however many views (or the preloader) ask for it at once.
    func load(_ url: URL) async -> UIImage? {
        if let i = cached(url) { return i }
        if let t = inflight[url] { return await t.value }
        let session = self.session
        let t = Task<UIImage?, Never> {
            guard let (data, resp) = try? await session.data(from: url), (resp as? HTTPURLResponse)?.statusCode == 200,
                  let img = UIImage(data: data)?.preparingForDisplay() else { return nil }
            return img
        }
        inflight[url] = t
        let img = await t.value
        inflight[url] = nil
        if let img { mem.setObject(img, forKey: url as NSURL) }
        return img
    }

    /// Fetches covers ahead of time, a few at a time and in shelf order, so they are ready before you scroll to them.
    func preload(_ urls: [URL]) async {
        let todo = urls.filter { cached($0) == nil }
        await withTaskGroup(of: Void.self) { group in
            var it = todo.makeIterator()
            for _ in 0..<4 { if let u = it.next() { group.addTask { _ = await CoverCache.shared.load(u) } } }
            while await group.next() != nil {
                if Task.isCancelled { break }
                if let u = it.next() { group.addTask { _ = await CoverCache.shared.load(u) } }
            }
        }
    }
}

struct CachedImage<Placeholder: View>: View {
    let url: URL
    @ViewBuilder var placeholder: () -> Placeholder
    @State private var image: UIImage?

    var body: some View {
        Group {
            if let image { Image(uiImage: image).resizable().scaledToFit() } else { placeholder() }
        }
        .task(id: url) {
            if let c = await CoverCache.shared.cached(url) { image = c; return }
            image = await CoverCache.shared.load(url)
        }
    }
}
