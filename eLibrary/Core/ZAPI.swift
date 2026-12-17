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

    static let seeds = [
        "z-lib.fo", "z-lib.fm", "z-library.do", "z-lib.gd", "1lib.sk", "z-lib.gl", "z-lib.do", "z-lib.gs",
        "library-oceania.sk", "library-latin.sk", "library-asia.sk", "lib-africa.sk",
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

    var base: URL?
    var userID: String?
    var userKey: String?
    var onBaseChange: ((URL) -> Void)?
    /// A server stopped answering and we moved off it (Account then re-tests them all and settles on the fastest).
    var onFailover: (() -> Void)?
    /// How long each real request took (host, milliseconds), so the server is judged by how it actually performs.
    var onTiming: ((String, Int) -> Void)?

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

    // MARK: - Servers

    /// Every host worth trying, best guess first: the one that worked last, then what the server last told us, then built-ins.
    private func candidateHosts(excluding bad: String?) -> [String] {
        var out: [String] = []
        func add(_ h: String) {
            let host = h.trimmingCharacters(in: .whitespaces).lowercased()
            if !host.isEmpty, host != bad, !out.contains(host) { out.append(host) }
        }
        if let h = UserDefaults.standard.string(forKey: "zlib.host") { add(h) }
        (UserDefaults.standard.stringArray(forKey: "zlib.domains") ?? []).forEach(add)
        Self.seeds.forEach(add)
        if let url = Bundle.main.url(forResource: "domains", withExtension: "json"),
           let data = try? Data(contentsOf: url),
           let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let list = obj["domains"] as? [[String: Any]] {
            list.compactMap { $0["domain"] as? String }.forEach(add)
        }
        return out
    }

    /// The server address the user typed in Settings, if any. When set it is the only server used.
    static var customOrigin: URL? {
        guard let s = UserDefaults.standard.string(forKey: "zlib.custom"), !s.isEmpty else { return nil }
        return normalize(s)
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

    /// Switches to a custom server, or back to automatic mirror finding when `input` is empty. False if it isn't a valid address.
    @discardableResult
    func setCustomServer(_ input: String) -> Bool {
        let t = input.trimmingCharacters(in: .whitespacesAndNewlines)
        if t.isEmpty {
            UserDefaults.standard.removeObject(forKey: "zlib.custom")
        } else {
            guard let u = Self.normalize(t) else { return false }
            UserDefaults.standard.set(u.absoluteString, forKey: "zlib.custom")
        }
        base = nil
        if let c = Self.customOrigin { base = c; onBaseChange?(c) }
        return true
    }

    // MARK: Remembering bad servers

    private var failedAt: [String: Date] = [:]
    private static let blockedKey = "zlib.blocked"
    private static let blockedFor: TimeInterval = 14 * 24 * 3600     // the plugin retries a browser-checked server after two weeks

    /// A server that answered with a browser check instead of the API is skipped when connecting, for two weeks.
    func markBlocked(_ host: String?) {
        guard let host else { return }
        var d = UserDefaults.standard.dictionary(forKey: Self.blockedKey) as? [String: Double] ?? [:]
        d[host.lowercased()] = Date().timeIntervalSince1970
        UserDefaults.standard.set(d, forKey: Self.blockedKey)
    }

    func clearBlocked(_ host: String) {
        var d = UserDefaults.standard.dictionary(forKey: Self.blockedKey) as? [String: Double] ?? [:]
        guard d.removeValue(forKey: host.lowercased()) != nil else { return }
        UserDefaults.standard.set(d, forKey: Self.blockedKey)
    }

    private func isBlocked(_ host: String) -> Bool {
        let d = UserDefaults.standard.dictionary(forKey: Self.blockedKey) as? [String: Double] ?? [:]
        guard let t = d[host.lowercased()] else { return false }
        return Date().timeIntervalSince1970 - t < Self.blockedFor
    }

    /// The order to try servers in when connecting: healthy ones first (best guess first), ones that just failed or are
    /// behind a browser check last. If every server is in that last group they are all tried anyway.
    private func connectOrder(excluding bad: String?) -> [String] {
        let all = candidateHosts(excluding: bad)
        let now = Date()
        let good = all.filter { !isBlocked($0) && (failedAt[$0].map { now.timeIntervalSince($0) > 300 } ?? true) }
        let rest = all.filter { !good.contains($0) }
        return good + rest.filter { !isBlocked($0) } + rest.filter { isBlocked($0) }
    }

    /// The plugin's own list of servers from a CDN (jsDelivr, GitHub): it stays reachable when Z-Library's servers are not.
    private func refreshDomainsFromCDN() async {
        let urls = [
            "https://fastly.jsdelivr.net/gh/ZlibraryKO/zlibrary.koplugin@main/assets/domains.json",
            "https://cdn.jsdelivr.net/gh/ZlibraryKO/zlibrary.koplugin@main/assets/domains.json",
            "https://raw.githubusercontent.com/ZlibraryKO/zlibrary.koplugin/main/assets/domains.json",
        ]
        for u in urls {
            guard let url = URL(string: u) else { continue }
            var req = URLRequest(url: url, timeoutInterval: 6)
            req.setValue(Self.userAgent, forHTTPHeaderField: "User-Agent")
            guard let (data, resp) = try? await URLSession.shared.data(for: req), (resp as? HTTPURLResponse)?.statusCode == 200,
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let list = obj["domains"] as? [[String: Any]] else { continue }
            let hosts = list.compactMap { $0["domain"] as? String }.filter { !$0.hasSuffix(".onion") }
            if hosts.count > 2 {
                let known = UserDefaults.standard.stringArray(forKey: "zlib.domains") ?? []
                UserDefaults.standard.set(Array(NSOrderedSet(array: hosts + known)) as? [String] ?? hosts, forKey: "zlib.domains")
                return
            }
        }
    }

    /// Finds a working mirror. `force` ignores the current one (it just failed). Servers are probed six at a time and
    /// the first that answers wins; if none does, the plugin's list is refreshed from a CDN and everything is tried once more.
    func connect(force: Bool = false) async throws {
        if let c = Self.customOrigin {
            if base != c { base = c; onBaseChange?(c) }
            return
        }
        if !force, base != nil { return }
        let bad = force ? base?.host : nil
        if let bad { failedAt[bad] = Date() }
        for round in 0..<2 {
            if round == 1 {
                try? await Task.sleep(nanoseconds: 700_000_000)      // a network that is only just waking up often answers now
                await refreshDomainsFromCDN()
            }
            let hosts = connectOrder(excluding: bad)
            var index = 0
            while index < hosts.count {
                let batch = Array(hosts[index..<min(index + 6, hosts.count)])
                index += 6
                let found = await withTaskGroup(of: String?.self) { group -> String? in
                    for h in batch { group.addTask { await Self.probe(h) } }
                    for await r in group { if let r { group.cancelAll(); return r } }
                    return nil
                }
                if let host = found {
                    setBase(host: host)
                    Task { await self.refreshDomains() }
                    return
                }
            }
        }
        throw APIError.noServer
    }

    /// Leave the current server for the first one that answers, then let Account find the fastest in the background.
    func failOver() async throws {
        try await connect(force: true)
        onFailover?()
    }

    func setBase(host: String) {
        guard let url = URL(string: "https://\(host)") else { return }
        base = url
        UserDefaults.standard.set(host, forKey: "zlib.host")
        onBaseChange?(url)
    }

    /// Server checks go through a session set up exactly like the app's own (same redirect and cookie handling, no
    /// stored cookies), so a server that passes a check behaves the same way for real requests.
    private static let probeSession: URLSession = {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.httpShouldSetCookies = false
        cfg.httpCookieStorage = nil
        cfg.urlCache = nil
        cfg.timeoutIntervalForRequest = 8
        cfg.waitsForConnectivity = false
        return URLSession(configuration: cfg, delegate: RedirectGuard(), delegateQueue: nil)
    }()

    private nonisolated static func request(_ host: String, _ path: String, timeout: TimeInterval) -> URLRequest? {
        guard let url = URL(string: "https://\(host)\(path)") else { return nil }
        var req = URLRequest(url: url, timeoutInterval: timeout)
        req.cachePolicy = .reloadIgnoringLocalCacheData
        applyHeaders(&req)
        return req
    }

    /// One GET that waits out a browser check that is still loading (it usually clears by itself) by asking again once.
    private nonisolated static func fetch(_ req: URLRequest) async -> (Data, HTTPURLResponse)? {
        guard var (data, resp) = try? await probeSession.data(for: req) else { return nil }
        if looksLikeChallenge(data) {
            try? await Task.sleep(nanoseconds: 1_800_000_000)
            guard let again = try? await probeSession.data(for: req) else { return nil }
            (data, resp) = again
        }
        guard let http = resp as? HTTPURLResponse else { return nil }
        return (data, http)
    }

    private nonisolated static func answersOK(_ r: (Data, HTTPURLResponse)?) -> Bool {
        guard let (data, http) = r, http.statusCode == 200, !looksLikeChallenge(data),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return false }
        return J.isSuccess(obj)
    }

    /// The server's health check answers as Z-Library.
    nonisolated static func probe(_ host: String) async -> String? {
        guard let req = request(host, "/eapi/info/ok", timeout: 6) else { return nil }
        return answersOK(await fetch(req)) ? host : nil
    }

    /// True when the server answers a real call (the Popular list) the way the app needs. The health check alone isn't
    /// enough: some servers pass it and then loop on redirects or return errors for everything else. Search isn't used
    /// for this, since Z-Library limits it on every server.
    nonisolated static func verify(_ host: String) async -> Bool {
        guard let req = request(host, "/eapi/book/most-popular", timeout: 8) else { return false }
        return answersOK(await fetch(req))
    }

    /// Round-trip time to a server's health endpoint in milliseconds, best of two tries (the first one pays for DNS and TLS).
    nonisolated static func timedProbe(_ host: String) async -> Int? {
        guard await probe(host) != nil, let req = request(host, "/eapi/info/ok", timeout: 6) else { return nil }
        var best: Int?
        for _ in 0..<2 {
            let t0 = Date()
            guard let (_, http) = try? await probeSession.data(for: req), (http as? HTTPURLResponse)?.statusCode == 200 else { continue }
            let ms = Int(Date().timeIntervalSince(t0) * 1000)
            best = min(best ?? ms, ms)
        }
        return best
    }

    /// Every server from the plugin's list (plus any the server has told us about), unique, in a stable order.
    func allServers() -> [String] { candidateHosts(excluding: nil) }

    /// Tests every known server, a handful at a time, and reports results as they come in. Returns them fastest first.
    func benchmark(onUpdate: @escaping ([ServerResult], Int) -> Void) async -> [ServerResult] {
        let hosts = allServers()
        var results: [ServerResult] = []
        var next = 0
        await withTaskGroup(of: ServerResult.self) { group in
            func addNext() {
                guard next < hosts.count else { return }
                let h = hosts[next]; next += 1
                group.addTask { ServerResult(host: h, ms: await Self.timedProbe(h)) }
            }
            for _ in 0..<min(8, hosts.count) { addNext() }
            for await r in group {
                results.append(r)
                onUpdate(Self.ranked(results), hosts.count)
                if Task.isCancelled { group.cancelAll() } else { addNext() }
            }
        }
        return Self.ranked(results)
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

    /// Use this server from now on (switches back to automatic mode if a custom address was set).
    func pin(host: String) {
        UserDefaults.standard.removeObject(forKey: "zlib.custom")
        setBase(host: host)
    }

    nonisolated static func looksLikeChallenge(_ data: Data) -> Bool {
        let head = String(decoding: data.prefix(2048), as: UTF8.self)
        let t = head.drop(while: { $0.isWhitespace })
        if t.first == "{" || t.first == "[" || !head.contains("<") { return false }
        return ["Verifying your browser", "DiamWall", "__cf_chl", "Just a moment", "Checking your browser", "/cdn-cgi/"].contains { head.contains($0) }
    }

    /// Keeps the mirror list fresh for next time.
    private func refreshDomains() async {
        guard let r = try? await send("/eapi/info/domains/singlelogin", authed: false, retried: true),
              let obj = try? JSONSerialization.jsonObject(with: r.data) as? [String: Any],
              let list = obj["domains"] as? [[String: Any]] else { return }
        let hosts = list.compactMap { $0["domain"] as? String }
        if hosts.count > 2 { UserDefaults.standard.set(hosts, forKey: "zlib.domains") }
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

    func send(_ path: String, method: String = "GET", form: [(String, String)]? = nil,
              authed: Bool = true, retried: Bool = false, checks: Int = 0) async throws -> Resp {
        if base == nil { try await connect() }
        guard let base, let url = URL(string: path, relativeTo: base)?.absoluteURL else { throw APIError.noServer }
        var req = URLRequest(url: url)
        req.httpMethod = method
        req.timeoutInterval = 12          // a working server answers in well under a second; don't sit on a dead one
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
        let started = Date()
        do {
            let (d, r) = try await session.data(for: req)
            guard let h = r as? HTTPURLResponse else { throw APIError.badResponse }
            data = d; http = h
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            if retried { throw (error as? APIError) ?? APIError.noServer }
            try await failOver()
            return try await send(path, method: method, form: form, authed: authed, retried: true)
        }
        let took = Date().timeIntervalSince(started)
        if http.statusCode < 400 { onTiming?(base.host ?? "", Int(took * 1000)) }
        // A "verifying your browser" page usually clears by itself after a moment, so give the same server a couple of
        // chances before treating it as blocked: wait, then ask again. Only a check that keeps coming back sends us
        // elsewhere (and the server is then skipped for a while).
        if Self.looksLikeChallenge(data) {
            if checks < 2 {
                try? await Task.sleep(nanoseconds: UInt64(1_800_000_000 * (checks + 1)))
                return try await send(path, method: method, form: form, authed: authed, retried: retried, checks: checks + 1)
            }
            markBlocked(base.host)
            if retried || Self.customOrigin != nil { throw APIError.blocked }
            try await failOver()
            return try await send(path, method: method, form: form, authed: authed, retried: true)
        }
        // 429 means Z-Library is limiting requests (on every server at once, since 2026-12-17), not that this server is
        // down. Moving to another server can't help and only starts a full re-test, so wait briefly, try once more on
        // the same server, and otherwise say so. Searches aren't retried: they are what is being limited.
        if http.statusCode == 429 {
            if !retried, method == "GET" {
                let wait = Double(http.value(forHTTPHeaderField: "Retry-After") ?? "") ?? 1.2
                try? await Task.sleep(nanoseconds: UInt64(min(max(wait, 0.5), 4) * 1_000_000_000))
                return try await send(path, method: method, form: form, authed: authed, retried: true)
            }
            throw APIError.busy
        }
        // A server that is up but broken (errors, a parking page instead of the API): move on.
        let head = data.prefix(64).drop(while: { $0 == 0x20 || $0 == 0x0A || $0 == 0x0D || $0 == 0x09 }).first
        let isJSON = head == UInt8(ascii: "{") || head == UInt8(ascii: "[")
        if !retried, Self.customOrigin == nil,
           http.statusCode >= 500 || (path.hasPrefix("/eapi") && !isJSON && !(301...308).contains(http.statusCode)) {
            try await failOver()
            return try await send(path, method: method, form: form, authed: authed, retried: true)
        }
        // A redirect back to the same server that never settles (the 5-hop cap stopped it): this server is broken for
        // the app right now, so move on.
        if (301...308).contains(http.statusCode), Self.customOrigin == nil,
           let loc = http.value(forHTTPHeaderField: "Location"),
           URL(string: loc, relativeTo: url)?.absoluteURL.host == base.host {
            if retried { throw APIError.noServer }
            try await failOver()
            return try await send(path, method: method, form: form, authed: authed, retried: true)
        }
        // Mirror moved to another host: pin it and repeat once.
        if (301...308).contains(http.statusCode), !retried,
           let loc = http.value(forHTTPHeaderField: "Location"),
           let target = URL(string: loc, relativeTo: url)?.absoluteURL,
           target.scheme == "https", let host = target.host, host != base.host {
            setBase(host: host)
            return try await send(path, method: method, form: form, authed: authed, retried: true)
        }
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
        guard let host = base?.host ?? UserDefaults.standard.string(forKey: "zlib.host") else { return nil }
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
        if cookie == nil { lines.append("Not signed in, so Search is expected to be refused.") }
        return lines
    }

    // MARK: - Account

    func login(email: String, password: String) async throws {
        try await connect()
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
