import Foundation

enum APIError: LocalizedError {
    case noServer, blocked, badResponse, limit, busy
    case auth(String)
    case message(String)

    var errorDescription: String? {
        switch self {
        case .noServer: return "Couldn't reach any Z-Library server. Check your connection and try again."
        case .blocked: return "This server is showing a browser check. Try \"Find fastest server\" in Settings."
        case .busy: return "Z-Library is limiting requests right now. That's on their side, not your settings. Try again in a few minutes."
        case .badResponse: return "The server sent something unexpected. Please try again."
        case .limit: return "Daily download limit reached. Try again tomorrow or check your account."
        case .auth(let m): return m
        case .message(let m): return m
        }
    }
}

/// Follows same-server redirects the way the zlibrary plugin does, and stops at a move to another server (so it can be
/// noticed and pinned).
///
/// Some servers sit behind a firewall that answers with a redirect plus `Set-Cookie` and expects that cookie back on
/// the next hop. With cookies off (the app sends its sign-in cookie by hand) the next hop looked exactly like the first,
/// got the same redirect, and so on until iOS gave up with "too many HTTP redirects". The cookie a redirect sets is now
/// carried to the following hop on the same server, for that one request only, and a chain is capped at 5 hops.
private final class RedirectGuard: NSObject, URLSessionTaskDelegate {
    private let lock = NSLock()
    private var hops: [Int: Int] = [:]

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        let from = response.url?.host ?? task.originalRequest?.url?.host
        guard let to = request.url?.host, from == to, request.url?.scheme == "https" else { completionHandler(nil); return }
        lock.lock()
        let n = (hops[task.taskIdentifier] ?? 0) + 1
        hops[task.taskIdentifier] = n
        lock.unlock()
        guard n <= 5 else { completionHandler(nil); return }
        var next = request
        var jar: [(String, String)] = []
        let existing = task.currentRequest?.value(forHTTPHeaderField: "Cookie") ?? request.value(forHTTPHeaderField: "Cookie") ?? ""
        for part in existing.split(separator: ";") {
            let kv = part.split(separator: "=", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
            if kv.count == 2, !kv[0].isEmpty { jar.append((kv[0], kv[1])) }
        }
        if let url = response.url {
            var fields: [String: String] = [:]
            for (k, v) in response.allHeaderFields { if let k = k as? String, let v = v as? String { fields[k] = v } }
            for c in HTTPCookie.cookies(withResponseHeaderFields: fields, for: url) {
                jar.removeAll { $0.0 == c.name }
                jar.append((c.name, c.value))
            }
        }
        if !jar.isEmpty { next.setValue(jar.map { "\($0.0)=\($0.1)" }.joined(separator: "; "), forHTTPHeaderField: "Cookie") }
        // Keep the app's own headers on every hop.
        for h in ["User-Agent", "Accept", "source"] {
            if let v = task.currentRequest?.value(forHTTPHeaderField: h) { next.setValue(v, forHTTPHeaderField: h) }
        }
        completionHandler(next)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        lock.lock(); hops[task.taskIdentifier] = nil; lock.unlock()
    }
}

struct ServerResult: Identifiable, Equatable {
    let host: String
    let ms: Int?          // nil = unreachable, blocked or not answering as Z-Library
    var id: String { host }
}

/// Talks to Z-Library's app API (the same one the KOReader plugin uses). Unofficial: it can change at any time.
@MainActor
final class ZAPI {
    static let shared = ZAPI()

    struct Resp { let data: Data; let status: Int; let url: URL; let headers: [AnyHashable: Any] }

    /// The plugin's own list (Config.SEED_URLS, "extracted from the Android app"), in its order. z-lib.fo, the first,
    /// is the server used until discovery has found another.
    static let seeds = [
        "z-lib.fo", "library-oceania.sk", "library-latin.sk", "z-lib.fm", "library-asia.sk", "lib-africa.sk",
        "z-library.do", "z-lib.gd", "1lib.sk", "z-lib.gl", "z-library.rs", "z-lib.do", "z-lib.gs",
    ]
    let pageSize = 30
    static let userAgent = "eLibrary/1.0 (iPhone; +https://github.com/jakebway/elibrary)"
    /// Since 2026-11-23 the app API refuses a search unless the request has a non-empty `source` header. Like the plugin
    /// (which sends "zlibrary.koplugin"), eLibrary names itself rather than posing as one of Z-Library's own apps.
    static let appSource = "eLibrary"

    /// The headers every request to a Z-Library server carries: who we are, and for the app API, the `source` header.
    nonisolated static func applyHeaders(_ req: inout URLRequest) {
        req.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        if req.value(forHTTPHeaderField: "Accept") == nil {
            req.setValue("application/json, text/javascript, */*; q=0.01", forHTTPHeaderField: "Accept")
        }
        if req.url?.path.hasPrefix("/eapi/") == true { req.setValue(appSource, forHTTPHeaderField: "source") }
    }

    var userID: String?
    var userKey: String?
    var onBaseChange: ((URL) -> Void)?

    private let session: URLSession
    private let redirectGuard = RedirectGuard()

    private init() {
        let cfg = URLSessionConfiguration.default
        cfg.httpShouldSetCookies = false
        cfg.httpCookieStorage = nil
        cfg.timeoutIntervalForRequest = 12
        cfg.waitsForConnectivity = false
        session = URLSession(configuration: cfg, delegate: redirectGuard, delegateQueue: nil)
    }

    // MARK: - Servers (a port of the zlibrary plugin's config_mirrors.lua + discovery.lua)
    //
    // * The saved server is used as is. Nothing is tested at launch; a fresh install starts on the first seed.
    // * A request that times out, can't find the server, or meets a browser check wall runs discovery and repeats once.
    //   Discovery probes /eapi/info/ok three servers at a time, in the plugin's order (its own list shuffled, then the
    //   downloaded list shuffled, the current server and blocked ones left out) and the first that answers wins.
    // * Anything else (429, 5xx, a refusal) is an error for that request only. The server stays.
    // * A server that moves (a redirect to another host) is followed for 10 minutes, like the plugin's real-url cache.
    // * A server that showed a browser check is skipped for 14 days.
    // * The downloaded list is refreshed from the plugin's CDN when it is more than 48 hours old.
    // * Settings' button probes every server and picks at random from the fastest five.

    private static let hostKey = "zlib.host"

    /// The server address the user typed in Settings, if any. When set it is the only server used.
    static var customOrigin: URL? {
        guard let s = UserDefaults.standard.string(forKey: "zlib.custom"), !s.isEmpty else { return nil }
        return normalize(s)
    }

    /// The configured server: your own address, else the saved one, else the first seed.
    var configured: URL {
        if let c = Self.customOrigin { return c }
        let h = UserDefaults.standard.string(forKey: Self.hostKey) ?? Self.seeds[0]
        return URL(string: "https://\(h)") ?? URL(string: "https://\(Self.seeds[0])")!
    }

    /// Where a server moved to (a redirect to another host), used for 10 minutes. The plugin's "api_real_url".
    private var movedTo: (url: URL, until: Date)?

    /// The server requests go to right now.
    var base: URL? {
        if Self.customOrigin == nil, let m = movedTo, m.until > Date() { return m.url }
        return configured
    }

    /// Accepts "z-lib.fo", "https://z-lib.fo/" or "http://host:8080/anything" and returns just scheme://host[:port].
    static func normalize(_ input: String) -> URL? {
        var t = input.trimmingCharacters(in: .whitespacesAndNewlines)
        if t.isEmpty { return nil }
        if !t.contains("://") { t = "https://" + t }
        guard let u = URL(string: t), let host = u.host, host.contains("."), let scheme = u.scheme?.lowercased(),
              scheme == "https" || scheme == "http" else { return nil }
        var c = URLComponents()
        c.scheme = scheme; c.host = host.lowercased(); c.port = u.port
        return c.url
    }

    /// Switches to a custom server, or back to automatic when `input` is empty. False if it isn't a valid address.
    @discardableResult
    func setCustomServer(_ input: String) -> Bool {
        let t = input.trimmingCharacters(in: .whitespacesAndNewlines)
        if t.isEmpty {
            UserDefaults.standard.removeObject(forKey: "zlib.custom")
        } else {
            guard let u = Self.normalize(t) else { return false }
            UserDefaults.standard.set(u.absoluteString, forKey: "zlib.custom")
        }
        movedTo = nil
        if let b = base { onBaseChange?(b) }
        return true
    }

    /// Use this server from now on (and leave a custom address, if one was set).
    func pin(host: String) {
        UserDefaults.standard.removeObject(forKey: "zlib.custom")
        UserDefaults.standard.set(host, forKey: Self.hostKey)
        movedTo = nil
        if let b = base { onBaseChange?(b) }
    }

    // Blocked mirrors (Config.markMirrorBlocked / isMirrorBlocked): 14 days.
    private static let blockedKey = "zlib.blocked"
    private static let blockedFor: TimeInterval = 14 * 24 * 3600

    /// Servers wrongly marked blocked by an earlier build's website search are forgiven once.
    private static let clearedOnce: Void = {
        if !UserDefaults.standard.bool(forKey: "zlib.blocked.cleared1") {
            UserDefaults.standard.removeObject(forKey: "zlib.blocked")
            UserDefaults.standard.set(true, forKey: "zlib.blocked.cleared1")
        }
    }()

    func markBlocked(_ host: String?) {
        _ = Self.clearedOnce
        guard let host = host?.lowercased() else { return }
        let now = Date().timeIntervalSince1970
        var d = (UserDefaults.standard.dictionary(forKey: Self.blockedKey) as? [String: Double] ?? [:])
            .filter { now - $0.value < Self.blockedFor }
        d[host] = now
        UserDefaults.standard.set(d, forKey: Self.blockedKey)
    }

    private func isBlocked(_ host: String) -> Bool {
        _ = Self.clearedOnce
        let d = UserDefaults.standard.dictionary(forKey: Self.blockedKey) as? [String: Double] ?? [:]
        guard let t = d[host.lowercased()] else { return false }
        return Date().timeIntervalSince1970 - t < Self.blockedFor
    }

    // The downloaded server list (the plugin's "_domains_cache"), refreshed when older than 48 hours.
    private static let domainsKey = "zlib.domains", domainsAtKey = "zlib.domainsAt"

    private var dynamicDomains: [String] {
        if let saved = UserDefaults.standard.stringArray(forKey: Self.domainsKey), !saved.isEmpty { return saved }
        // Until the first download: the copy of the plugin's assets/domains.json that ships with the app.
        guard let url = Bundle.main.url(forResource: "domains", withExtension: "json"),
              let data = try? Data(contentsOf: url) else { return [] }
        return Self.domains(from: data) ?? []
    }

    private static func domains(from data: Data) -> [String]? {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let list = obj["domains"] as? [[String: Any]] else { return nil }
        let hosts = list.compactMap { $0["domain"] as? String }.filter { !$0.hasSuffix(".onion") }
        return hosts.isEmpty ? nil : hosts
    }

    /// Api.fetchDynamicDomains: the plugin's CDNs first (they stay reachable when Z-Library isn't), then the
    /// operator's own list from the current server. Up to three tries, each on the next source.
    private func refreshDomainsIfStale() async {
        if let t = UserDefaults.standard.object(forKey: Self.domainsAtKey) as? Date, Date().timeIntervalSince(t) < 48 * 3600 { return }
        var sources = [
            "https://fastly.jsdelivr.net/gh/ZlibraryKO/zlibrary.koplugin@main/assets/domains.json",
            "https://cdn.jsdelivr.net/gh/ZlibraryKO/zlibrary.koplugin@main/assets/domains.json",
            "https://raw.githubusercontent.com/ZlibraryKO/zlibrary.koplugin/main/assets/domains.json",
        ]
        if let b = base { sources.append(b.absoluteString + "/eapi/info/domains/singlelogin") }
        for src in sources.prefix(3) + sources.suffix(1) {
            guard let url = URL(string: src) else { continue }
            var req = URLRequest(url: url, timeoutInterval: 10)
            Self.applyHeaders(&req)
            guard let (data, resp) = try? await URLSession.shared.data(for: req), (resp as? HTTPURLResponse)?.statusCode == 200,
                  let hosts = Self.domains(from: data) else { continue }
            UserDefaults.standard.set(hosts, forKey: Self.domainsKey)
            UserDefaults.standard.set(Date(), forKey: Self.domainsAtKey)
            return
        }
    }

    /// Config.getSeedUrls: the plugin's list shuffled, then the downloaded list shuffled; the current server and
    /// duplicates left out; blocked servers only if nothing else is left.
    // MARK: Server scores
    //
    // Each server keeps a running score from every check and real request: a smoothed response time, and a penalty
    // for recent failures that fades over a few hours. Failover tries the best-scored servers first instead of a random
    // shuffle, so after the first run it usually lands on a fast, working server in one try.

    private struct Stat: Codable { var ms: Double; var fails: Double; var at: Date }
    private static let statsKey = "zlib.stats"
    private lazy var stats: [String: Stat] = {
        guard let d = UserDefaults.standard.data(forKey: Self.statsKey),
              let v = try? JSONDecoder().decode([String: Stat].self, from: d) else { return [:] }
        return v
    }()
    private var statsDirty = false

    private func saveStatsSoon() {
        guard !statsDirty else { return }
        statsDirty = true
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            statsDirty = false
            if let d = try? JSONEncoder().encode(stats) { UserDefaults.standard.set(d, forKey: Self.statsKey) }
        }
    }

    /// A failure counts less the longer ago it was (half-life two hours).
    private func decayed(_ st: Stat) -> Double { st.fails * pow(0.5, Date().timeIntervalSince(st.at) / 7200) }

    func record(_ host: String, ms: Int?) {
        let h = host.lowercased()
        var st = stats[h] ?? Stat(ms: Double(ms ?? 3000), fails: 0, at: Date())
        let f = decayed(st)
        if let ms {
            st.ms = st.ms * 0.6 + Double(ms) * 0.4
            st.fails = f * 0.5
        } else {
            st.fails = f + 1
        }
        st.at = Date()
        stats[h] = st
        saveStatsSoon()
    }

    /// Lower is better: smoothed time, doubled for each recent failure.
    private func score(_ host: String) -> Double? {
        guard let st = stats[host.lowercased()] else { return nil }
        return st.ms * pow(2, decayed(st))
    }

    /// Known-good servers, best first (for the website search and failover).
    func preferredHosts(limit: Int) -> [String] {
        stats.keys.filter { !isBlocked($0) && (decayed(stats[$0]!) < 1) }
            .sorted { (score($0) ?? .infinity) < (score($1) ?? .infinity) }
            .prefix(limit).map { $0 }
    }

    func seedHosts(includingCurrent: Bool = false) -> [String] {
        var seen = Set<String>()
        if !includingCurrent, let h = configured.host { seen.insert(h) }
        var out: [String] = [], blocked: [String] = []
        for group in [Self.seeds, dynamicDomains] {
            var ok: [String] = [], bad: [String] = []
            for raw in group {
                let h = raw.lowercased().trimmingCharacters(in: .whitespaces)
                guard !h.isEmpty, !seen.contains(h) else { continue }
                seen.insert(h)
                if isBlocked(h) { bad.append(h) } else { ok.append(h) }
            }
            out += ok.shuffled(); blocked += bad.shuffled()
        }
        // Servers with a history go first, best score first; new ones keep the plugin's shuffle after them.
        let known = out.filter { score($0) != nil }.sorted { score($0)! < score($1)! }
        out = known + out.filter { score($0) == nil }
        return out.isEmpty ? blocked : out
    }

    /// Every server discovery knows about, for the Settings list and the website check.
    func allServers() -> [String] { seedHosts(includingCurrent: true) }

    private var discovering: Task<String?, Never>?

    /// Discovery.run, non-interactive: the first server (three probed at a time) whose health check answers becomes the
    /// server. Called when a request times out, can't find the server, or meets a browser check.
    @discardableResult
    func failOver() async throws -> String {
        if Self.customOrigin != nil { throw APIError.noServer }
        if let running = discovering {
            if let h = await running.value { return h }
            throw APIError.noServer
        }
        let task = Task<String?, Never> { [self] in
            await refreshDomainsIfStale()
            let hosts = seedHosts()
            return await Self.race(hosts)
        }
        discovering = task
        let found = await task.value
        discovering = nil
        guard let found else { throw APIError.noServer }
        pin(host: found)
        return found
    }

    /// Starts the best candidate, then another every 0.6 s while none has answered (at most three in flight, a new one
    /// whenever one fails). The first to answer wins and the rest are cancelled: fast when the best server is fine,
    /// and never more than a few requests at once.
    private static func race(_ hosts: [String]) async -> String? {
        await withTaskGroup(of: String?.self) { group -> String? in
            var next = 0, inFlight = 0
            func addNext() -> Bool {
                guard next < hosts.count else { return false }
                let h = hosts[next]; next += 1; inFlight += 1
                group.addTask { await healthCheck(h).ms != nil ? h : nil }
                return true
            }
            _ = addNext()
            group.addTask { try? await Task.sleep(nanoseconds: 600_000_000); return "" }      // stagger tick
            for await r in group {
                if r == "" {
                    if inFlight < 3, addNext() { group.addTask { try? await Task.sleep(nanoseconds: 600_000_000); return "" } }
                    continue
                }
                inFlight -= 1
                if let r { group.cancelAll(); return r }
                _ = addNext()
                if inFlight == 0 && next >= hosts.count { group.cancelAll(); return nil }
            }
            return nil
        }
    }

    /// Discovery.run, interactive (Settings): probes every server, three at a time, reporting as results come in, then
    /// picks at random from the fastest five (_pickFastestRandom), so repeated runs don't all land on one server.
    func discoverAll(onUpdate: @escaping ([ServerResult], Int) -> Void) async -> (results: [ServerResult], chosen: String?) {
        await refreshDomainsIfStale()
        let hosts = seedHosts(includingCurrent: false)
        var results: [ServerResult] = []
        var next = 0
        await withTaskGroup(of: ServerResult.self) { group in
            func addNext() { if next < hosts.count { let h = hosts[next]; next += 1; group.addTask { await Self.healthCheck(h) } } }
            for _ in 0..<3 { addNext() }
            for await r in group {
                results.append(r)
                onUpdate(Self.ranked(results), hosts.count)
                if Task.isCancelled { group.cancelAll() } else { addNext() }
            }
        }
        let ranked = Self.ranked(results)
        // The best scored (history plus this run), picking at random only among servers within 25% of the best, so
        // load still spreads a little like the plugin's "random of the fastest five" without choosing a slow one.
        let live = ranked.filter { $0.ms != nil }.map(\.host).sorted { (score($0) ?? .infinity) < (score($1) ?? .infinity) }
        let best = live.first.flatMap { score($0) } ?? 0
        let chosen = live.filter { (score($0) ?? .infinity) <= best * 1.25 }.randomElement() ?? live.first
        if let chosen { pin(host: chosen) }
        return (ranked, chosen)
    }

    nonisolated static func ranked(_ r: [ServerResult]) -> [ServerResult] {
        r.sorted { a, b in
            switch (a.ms, b.ms) {
            case let (x?, y?): return x < y
            case (_?, nil): return true
            case (nil, _?): return false
            default: return a.host < b.host
            }
        }
    }

    /// Checks go through a session set up like the app's own (same redirect and cookie handling, no stored cookies).
    private static let probeSession: URLSession = {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.httpShouldSetCookies = false
        cfg.httpCookieStorage = nil
        cfg.urlCache = nil
        cfg.timeoutIntervalForRequest = 10
        cfg.waitsForConnectivity = false
        return URLSession(configuration: cfg, delegate: RedirectGuard(), delegateQueue: nil)
    }()

    /// Api.healthCheck: GET /eapi/info/ok; working when it answers 200 with {"success":1}. A redirect to another host is
    /// checked there instead. A browser check marks the server blocked. Returns the time it took.
    nonisolated static func healthCheck(_ host: String, hops: Int = 0) async -> ServerResult {
        let r = await probe(host, hops: hops)
        if hops == 0, !Task.isCancelled { await MainActor.run { ZAPI.shared.record(host, ms: r.ms) } }
        return r
    }

    private nonisolated static func probe(_ host: String, hops: Int) async -> ServerResult {
        guard let url = URL(string: "https://\(host)/eapi/info/ok") else { return ServerResult(host: host, ms: nil) }
        var req = URLRequest(url: url, timeoutInterval: 10)
        req.cachePolicy = .reloadIgnoringLocalCacheData
        applyHeaders(&req)
        let t0 = Date()
        guard let (data, resp) = try? await probeSession.data(for: req), let http = resp as? HTTPURLResponse else {
            return ServerResult(host: host, ms: nil)
        }
        let ms = Int(Date().timeIntervalSince(t0) * 1000)
        if (301...308).contains(http.statusCode), hops < 3, let loc = http.value(forHTTPHeaderField: "Location"),
           let target = URL(string: loc, relativeTo: url)?.absoluteURL, target.scheme == "https",
           let th = target.host, th != host {
            let r = await healthCheck(th, hops: hops + 1)
            return ServerResult(host: host, ms: r.ms)
        }
        if looksLikeChallenge(data) {
            await MainActor.run { ZAPI.shared.markBlocked(host) }
            return ServerResult(host: host, ms: nil)
        }
        guard http.statusCode == 200, let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              J.isSuccess(obj) else { return ServerResult(host: host, ms: nil) }
        return ServerResult(host: host, ms: ms)
    }

    nonisolated static func looksLikeChallenge(_ data: Data) -> Bool {
        let head = String(decoding: data.prefix(4096), as: UTF8.self)
        let t = head.drop(while: { $0.isWhitespace })
        if t.first == "{" || t.first == "[" || !head.contains("<") { return false }
        return ["Verifying your browser", "DiamWall", "/cdn-cgi/mitigation/", "__cf_chl", "Just a moment", "Checking your browser"].contains { head.contains($0) }
    }

    // MARK: - Requests

    static func formEncode(_ pairs: [(String, String)]) -> Data {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        let s = pairs.map { k, v in
            let ek = k.addingPercentEncoding(withAllowedCharacters: allowed) ?? k
            let ev = v.addingPercentEncoding(withAllowedCharacters: allowed) ?? v
            return "\(ek)=\(ev)"
        }.joined(separator: "&")
        return Data(s.utf8)
    }

    var cookie: String? {
        guard let id = userID, let key = userKey, !id.isEmpty, !key.isEmpty else { return nil }
        return "remix_userid=\(id); remix_userkey=\(key)"
    }

    /// One request to the current server. Like the plugin: a timeout, an unknown server or a browser check runs
    /// discovery and repeats the request once; a redirect to another host is followed and remembered for 10 minutes;
    /// every other answer is returned (or reported) as it is, on the same server.
    func send(_ path: String, method: String = "GET", form: [(String, String)]? = nil,
              authed: Bool = true, accept: String? = nil, retried: Bool = false) async throws -> Resp {
        guard let base, let url = URL(string: path, relativeTo: base)?.absoluteURL else { throw APIError.noServer }
        var req = URLRequest(url: url)
        req.httpMethod = method
        req.timeoutInterval = 12
        if let accept { req.setValue(accept, forHTTPHeaderField: "Accept") }
        Self.applyHeaders(&req)
        if authed, let c = cookie { req.setValue(c, forHTTPHeaderField: "Cookie") }
        if let form {
            req.httpBody = Self.formEncode(form)
            req.setValue("application/x-www-form-urlencoded; charset=UTF-8", forHTTPHeaderField: "Content-Type")
            // The website's sign-in form wants to look like it came from the site; the app API (search included) is
            // sent plainly, exactly as the plugin sends it.
            if !path.hasPrefix("/eapi/") {
                req.setValue("XMLHttpRequest", forHTTPHeaderField: "X-Requested-With")
                req.setValue(base.absoluteString, forHTTPHeaderField: "Origin")
                req.setValue(base.absoluteString + "/", forHTTPHeaderField: "Referer")
            }
        }
        let data: Data, http: HTTPURLResponse
        let t0 = Date()
        do {
            let (d, r) = try await session.data(for: req)
            guard let h = r as? HTTPURLResponse else { throw APIError.badResponse }
            data = d; http = h
        } catch is CancellationError {
            throw CancellationError()
        } catch let e as URLError where e.code == .cancelled {
            throw CancellationError()
        } catch let e as URLError {
            // The plugin offers "Auto-discover base URL" for a timeout or a server that can't be found; a connection
            // that can't be made at all counts the same here.
            let discoverable: Set<URLError.Code> = [.timedOut, .cannotFindHost, .dnsLookupFailed, .cannotConnectToHost,
                                                    .networkConnectionLost, .secureConnectionFailed, .httpTooManyRedirects]
            if movedTo?.url.host == base.host { movedTo = nil }           // Config.clearCacheRealUrlIfPinned
            if discoverable.contains(e.code), let h = base.host { record(h, ms: nil) }
            guard !retried, Self.customOrigin == nil, discoverable.contains(e.code) else { throw e }
            try await failOver()
            return try await send(path, method: method, form: form, authed: authed, accept: accept, retried: true)
        }
        if Self.looksLikeChallenge(data) {
            markBlocked(base.host)
            if movedTo?.url.host == base.host { movedTo = nil }
            guard !retried, Self.customOrigin == nil else { throw APIError.blocked }
            try await failOver()
            return try await send(path, method: method, form: form, authed: authed, accept: accept, retried: true)
        }
        if (301...308).contains(http.statusCode), let loc = http.value(forHTTPHeaderField: "Location"),
           let target = URL(string: loc, relativeTo: url)?.absoluteURL {
            // A move to another host: follow it for 10 minutes (never down to plain http), and repeat once.
            if target.scheme == "https", let host = target.host, host != base.host, !retried,
               let moved = URL(string: "https://\(host)\(target.port.map { ":\($0)" } ?? "")") {
                movedTo = (moved, Date().addingTimeInterval(600))
                onBaseChange?(moved)
                return try await send(path, method: method, form: form, authed: authed, accept: accept, retried: true)
            }
            // Back to the same server with no end (the redirect cap stopped it): treat it like a dead server.
            if target.host == base.host, !retried, Self.customOrigin == nil {
                try await failOver()
                return try await send(path, method: method, form: form, authed: authed, accept: accept, retried: true)
            }
        }
        if http.statusCode == 429 { throw APIError.busy }
        // A real answer counts toward the server's score (only small calls, so a big page doesn't look like a slow server).
        if http.statusCode < 500, data.count < 200_000, let h = base.host { record(h, ms: Int(Date().timeIntervalSince(t0) * 1000)) }
        else if http.statusCode >= 500, let h = base.host { record(h, ms: nil) }
        return Resp(data: data, status: http.statusCode, url: url, headers: http.allHeaderFields)
    }

    private func object(_ r: Resp) throws -> [String: Any] {
        guard let d = try? JSONSerialization.jsonObject(with: r.data) as? [String: Any] else { throw APIError.badResponse }
        return d
    }

    /// Throws the server's own message when the call was refused.
    private func checked(_ d: [String: Any]) throws -> [String: Any] {
        if J.isSuccess(d) { return d }
        let msg = (d["error"] as? String) ?? (d["message"] as? String)
            ?? ((d["error"] as? [String: Any])?["message"] as? String)
        if msg == "Access denied" { throw APIError.auth("Sign in to search and download.") }
        if let msg { throw APIError.message(msg) }
        throw APIError.badResponse
    }

    // MARK: - The website

    /// The current server's own website search for `query`. When Z-Library limits search in apps (as it has since
    /// 2026-12-17, and switched it off 2026-11-23 to 11-26) its website search keeps working, and the zlibrary plugin's
    /// own advice is to search there with the same account.
    func websiteSearchURL(_ query: String) -> URL? {
        guard let host = UserDefaults.standard.string(forKey: "zlib.webhost") ?? base?.host
                ?? UserDefaults.standard.string(forKey: "zlib.host") else { return nil }
        var allowed = CharacterSet.urlPathAllowed
        allowed.remove(charactersIn: "/?#")
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines).addingPercentEncoding(withAllowedCharacters: allowed) ?? ""
        return URL(string: "https://\(host)/s/\(q)")
    }

    /// True for any Z-Library server, so the browser knows when it is on the website.
    func isZLibraryHost(_ host: String?) -> Bool {
        guard let h = host?.lowercased() else { return false }
        return allServers().contains { h == $0 || h.hasSuffix("." + $0) } || h == base?.host
    }

    /// A book page on the website: /book/<id>/<hash>/<title>.html
    nonisolated static func bookRef(from url: URL) -> (id: String, hash: String)? {
        let parts = url.path.split(separator: "/").map(String.init)
        guard parts.count >= 3, parts[0] == "book", !parts[1].isEmpty, parts[1].allSatisfy(\.isNumber),
              !parts[2].isEmpty, parts[2].allSatisfy({ $0.isLetter || $0.isNumber }) else { return nil }
        return (parts[1], parts[2])
    }

    /// The full book for a website page, from the app API (book details and downloads aren't limited).
    func book(id: String, hash: String) async throws -> ZBook {
        guard let stub = ZBook(json: ["id": id, "hash": hash]) else { throw APIError.badResponse }
        return try await details(stub)
    }

    /// The sign-in cookies for the website, the same ones the app uses, so the in-app browser is signed in to your account.
    func websiteCookies(for host: String) -> [HTTPCookie] {
        guard let id = userID, let key = userKey, !id.isEmpty, !key.isEmpty else { return [] }
        return [("remix_userid", id), ("remix_userkey", key)].compactMap { name, value in
            HTTPCookie(properties: [.domain: host, .path: "/", .name: name, .value: value, .secure: "TRUE",
                                    .expires: Date().addingTimeInterval(30 * 86400)])
        }
    }

    // MARK: - Diagnostics

    /// What the current server really answers for a few calls, with no failover or retries, so a problem can be read
    /// off exactly: the HTTP status, the time, and what kind of reply it was.
    func diagnose() async -> [String] {
        let origin = base ?? UserDefaults.standard.string(forKey: "zlib.host").flatMap { URL(string: "https://\($0)") }
        guard let origin else { return ["No server selected yet."] }
        var lines = ["Server: \(origin.host ?? "?")"]
        let calls: [(String, String, String, [(String, String)]?)] = [
            ("Health", "/eapi/info/ok", "GET", nil),
            ("Popular", "/eapi/book/most-popular", "GET", nil),
            ("Search", "/eapi/book/search", "POST", [("message", "test"), ("page", "1"), ("limit", "5")]),
        ]
        for (label, path, method, form) in calls {
            guard let url = URL(string: path, relativeTo: origin)?.absoluteURL else { continue }
            var req = URLRequest(url: url, timeoutInterval: 12)
            req.httpMethod = method
            Self.applyHeaders(&req)
            if let c = cookie { req.setValue(c, forHTTPHeaderField: "Cookie") }
            if let form {
                req.httpBody = Self.formEncode(form)
                req.setValue("application/x-www-form-urlencoded; charset=UTF-8", forHTTPHeaderField: "Content-Type")
            }
            let t0 = Date()
            do {
                let (data, resp) = try await session.data(for: req)
                let ms = Int(Date().timeIntervalSince(t0) * 1000)
                let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
                var kind: String
                if data.isEmpty { kind = "empty reply" }
                else if Self.looksLikeChallenge(data) { kind = "browser check page" }
                else if let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                    kind = J.isSuccess(obj) ? "OK" : "refused: " + (((obj["error"] as? String) ?? (obj["message"] as? String)) ?? "no message")
                } else { kind = "not JSON (\(data.count) bytes)" }
                lines.append("\(label): HTTP \(code), \(ms) ms, \(kind)")
            } catch {
                lines.append("\(label): failed, \((error as NSError).localizedDescription)")
            }
        }
        let t0 = Date()
        do {
            let r = try await WebsiteFetcher.shared.search(path: "/s/warm%20bodies")
            lines.append("Website search: \(r.books.count) books on \(r.host), \(Int(Date().timeIntervalSince(t0) * 1000)) ms")
        } catch {
            lines.append("Website search: " + ((error as? LocalizedError)?.errorDescription ?? error.localizedDescription))
        }
        if cookie == nil { lines.append("Not signed in, so Search is expected to be refused.") }
        return lines
    }

    // MARK: - Account

    func login(email: String, password: String) async throws {
        var lastMessage: String?
        for attempt in 0..<2 {
            let origin = base?.absoluteString ?? ""
            let r: Resp
            if attempt == 0 {
                r = try await send("/rpc.php", method: "POST", form: [
                    ("isModal", "true"), ("email", email), ("password", password), ("site_mode", "books"),
                    ("action", "login"), ("gg_json_mode", "1"), ("redirectUrl", origin + "/"),
                ], authed: false)
            } else {
                r = try await send("/eapi/user/login", method: "POST", form: [("email", email), ("password", password)], authed: false)
            }
            guard let d = try? object(r) else { continue }
            let s = (d["response"] as? [String: Any]) ?? (d["user"] as? [String: Any]) ?? [:]
            let id = J.string(s["id"]) ?? J.string(s["user_id"]) ?? ""
            let key = J.string(s["remix_userkey"]) ?? J.string(s["user_key"]) ?? ""
            if !id.isEmpty, !key.isEmpty { userID = id; userKey = key; return }
            lastMessage = (s["message"] as? String) ?? (d["error"] as? String) ?? (d["message"] as? String)
            if let m = lastMessage?.lowercased(), m.contains("too many") || m.contains("attempt") { break }
        }
        throw APIError.auth(lastMessage ?? "Incorrect email or password.")
    }

    /// The account email from the last profile fetch, so Settings can show who is signed in.
    private(set) var profileEmail: String?

    func profile() async throws -> (today: Int, limit: Int)? {
        let d = try checked(try object(try await send("/eapi/user/profile")))
        if let e = (d["user"] as? [String: Any]).flatMap({ J.string($0["email"]) }), !e.isEmpty { profileEmail = e }
        guard let u = d["user"] as? [String: Any], let t = J.int(u["downloads_today"]), let l = J.int(u["downloads_limit"]) else { return nil }
        return (t, l)
    }

    // MARK: - Books

    func search(_ query: String, page: Int, filters: SearchFilters) async throws -> Page<ZBook> {
        var form: [(String, String)] = [("message", query), ("page", String(page)), ("limit", String(pageSize))]
        for (i, l) in filters.languages.enumerated() { form.append(("languages[\(i)]", l)) }
        for (i, e) in filters.formats.enumerated() { form.append(("extensions[\(i)]", e)) }
        if !filters.order.isEmpty { form.append(("order", filters.order)) }
        let d = try checked(try object(try await send("/eapi/book/search", method: "POST", form: form)))
        let books = J.books(d["books"] ?? (d["exactMatch"] as? [String: Any])?["books"])
        return Page(items: books, hasMore: books.count >= pageSize)
    }

    /// Where a search was answered. `viaWebsite` is true when Z-Library was limiting app search and the site answered.
    struct SearchOutcome { var page: Page<ZBook>; var viaWebsite: Bool }

    /// After Z-Library limits app search, searches go to the website for a few minutes instead of asking again.
    private var appSearchPausedUntil: Date?
    var appSearchPaused: Bool { (appSearchPausedUntil ?? .distantPast) > Date() }

    /// The normal search; when Z-Library limits app search, the same search on its website with the same account,
    /// shown as the same list of books. Only if the website can't answer either is `APIError.busy` thrown.
    func searchAnywhere(_ query: String, page: Int, filters: SearchFilters) async throws -> SearchOutcome {
        if !appSearchPaused {
            do { return SearchOutcome(page: try await search(query, page: page, filters: filters), viaWebsite: false) }
            catch let e as APIError { guard case .busy = e else { throw e }; appSearchPausedUntil = Date().addingTimeInterval(300) }
        }
        do { return SearchOutcome(page: try await websiteSearch(query, page: page, filters: filters), viaWebsite: true) }
        catch is CancellationError { throw CancellationError() }
        catch {
            if websiteIssue == nil { websiteIssue = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription }
            throw APIError.busy
        }
    }

    /// Why the last website search couldn't be used (shown under the "limiting search" card).
    var websiteIssue: String?

    /// The website's search page for `query`, read into books.
    func websiteSearch(_ query: String, page: Int, filters: SearchFilters) async throws -> Page<ZBook> {
        var allowed = CharacterSet.urlPathAllowed
        allowed.remove(charactersIn: "/?#")
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines).addingPercentEncoding(withAllowedCharacters: allowed) ?? ""
        var opts: [String] = []
        for l in filters.languages { opts.append("languages%5B%5D=\(l)") }
        for e in filters.formats { opts.append("extensions%5B%5D=\(e)") }
        if !filters.order.isEmpty, filters.order != "bestmatch" { opts.append("order=\(filters.order)") }
        if page > 1 { opts.append("page=\(page)") }
        websiteIssue = nil
        let path = "/s/\(q)" + (opts.isEmpty ? "" : "?" + opts.joined(separator: "&"))
        var books: [ZBook]
        do { books = try await WebsiteFetcher.shared.search(path: path).books }
        catch is CancellationError { throw CancellationError() }
        catch {
            websiteIssue = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            throw error
        }
        let wanted = Set(filters.formats.map { $0.lowercased() })
        if !wanted.isEmpty { books = books.filter { $0.format.map(wanted.contains) ?? true } }
        return Page(items: books, hasMore: books.count >= 20)
    }

    /// The books you've downloaded on Z-Library (the plugin's "Downloaded" list).
    func downloadedBooks(page: Int) async throws -> Page<ZBook> {
        let d = try checked(try object(try await send("/eapi/user/book/downloaded?page=\(page)&limit=\(pageSize)")))
        let books = J.books(d["books"])
        return Page(items: books, hasMore: books.count >= pageSize)
    }

    /// The books you've saved (favorites), newest save first.
    func savedBooks(page: Int) async throws -> Page<ZBook> {
        let d = try checked(try object(try await send("/eapi/user/book/saved?order=saved_date&page=\(page)&limit=\(pageSize)")))
        let books = J.books(d["books"])
        return Page(items: books, hasMore: books.count >= pageSize)
    }

    func popular() async throws -> [ZBook] {
        J.books(try checked(try object(try await send("/eapi/book/most-popular")))["books"])
    }

    func recommended() async throws -> [ZBook] {
        J.books(try checked(try object(try await send("/eapi/user/book/recommended")))["books"])
    }

    func details(_ b: ZBook) async throws -> ZBook {
        let d = try checked(try object(try await send("/eapi/book/\(b.id)/\(b.hash)")))
        guard let j = d["book"] as? [String: Any], let full = ZBook(json: j) else { throw APIError.badResponse }
        return full
    }

    func similar(_ b: ZBook) async throws -> [ZBook] {
        J.books(try checked(try object(try await send("/eapi/book/\(b.id)/\(b.hash)/similar")))["books"])
    }

    /// The same book in other formats (separate files on Z-Library), e.g. the EPUB of a PDF.
    func otherFormats(_ b: ZBook) async throws -> [ZBook] {
        J.books(try checked(try object(try await send("/eapi/book/\(b.id)/\(b.hash)/formats")))["books"])
    }

    func downloadURL(for b: ZBook) async throws -> URL {
        let d = try checked(try object(try await send("/eapi/book/\(b.id)/\(b.hash)/file")))
        guard let f = d["file"] as? [String: Any] else { throw APIError.badResponse }
        guard let link = f["downloadLink"] as? String, let url = URL(string: link) else {
            if (f["allowDownload"] as? Bool) == false { throw APIError.limit }
            throw APIError.message("The server didn't give a download link for this book.")
        }
        return url
    }
}
