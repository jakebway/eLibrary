import Foundation

/// Talks to Z-Library's app API (the same endpoints the KOReader plugin zlibrary.koplugin uses).
/// Every request is made by hand so redirects that move the library to another mirror are followed safely.
enum ZLibError: LocalizedError {
    case noServer, notSignedIn, blocked(String), badCredentials(String), limitReached, server(String), network(String)

    var errorDescription: String? {
        switch self {
        case .noServer: return "No Z-Library server is set. Open Account and tap Find a server."
        case .notSignedIn: return "Sign in to your Z-Library account first."
        case .blocked(let host): return "\(host) is showing a browser check. Try Find a server in Account to switch to another mirror."
        case .badCredentials(let m): return m
        case .limitReached: return "You've reached today's download limit. It resets in a few hours."
        case .server(let m): return m
        case .network(let m): return m
        }
    }
}

final class ZLibClient {
    static let shared = ZLibClient()

    static let userAgent = "eLibrary/1.0 (iPhone; based on zlibrary.koplugin)"

    /// The mirror in use, e.g. https://z-lib.fm
    var baseURL: String? {
        get { UserDefaults.standard.string(forKey: "zl.base") }
        set { UserDefaults.standard.set(newValue, forKey: "zl.base") }
    }
    var session: (id: String, key: String)? {
        guard let id = Keychain.get("zl.uid"), let key = Keychain.get("zl.ukey"), !id.isEmpty, !key.isEmpty else { return nil }
        return (id, key)
    }

    /// API calls: redirects are handled manually (see `send`).
    private let api: URLSession
    private let noRedirect = NoRedirect()

    private init() {
        let c = URLSessionConfiguration.default
        c.httpShouldSetCookies = false
        c.httpCookieAcceptPolicy = .never
        c.timeoutIntervalForRequest = 20
        c.requestCachePolicy = .reloadIgnoringLocalCacheData
        api = URLSession(configuration: c, delegate: noRedirect, delegateQueue: nil)
    }

    // MARK: - Transport

    struct Response { var status: Int; var data: Data; var headers: [AnyHashable: Any]; var url: URL }

    private func cookieHeader() -> String? {
        guard let s = session else { return nil }
        return "remix_userid=\(s.id); remix_userkey=\(s.key)"
    }

    static func form(_ pairs: [(String, String)]) -> Data {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        let s = pairs.map { "\($0.0.addingPercentEncoding(withAllowedCharacters: allowed) ?? $0.0)=\($0.1.addingPercentEncoding(withAllowedCharacters: allowed) ?? $0.1)" }
            .joined(separator: "&")
        return Data(s.utf8)
    }

    /// One request, following up to five redirects. A redirect to another host means the mirror moved: the new
    /// host is remembered as the server for everything after. Never follows https down to http.
    func send(_ path: String, method: String = "GET", form: [(String, String)]? = nil, base: String? = nil,
              auth: Bool = true, extraHeaders: [String: String] = [:], timeout: TimeInterval = 20) async throws -> Response {
        guard let root = base ?? baseURL, var url = URL(string: root + path) else { throw ZLibError.noServer }
        var cookies: [String: String] = [:]
        for _ in 0..<6 {
            var req = URLRequest(url: url, timeoutInterval: timeout)
            req.httpMethod = method
            req.setValue(Self.userAgent, forHTTPHeaderField: "User-Agent")
            req.setValue("application/json, text/javascript, */*; q=0.01", forHTTPHeaderField: "Accept")
            var cookie = auth ? (cookieHeader() ?? "") : ""
            if !cookies.isEmpty {
                let extra = cookies.map { "\($0.key)=\($0.value)" }.joined(separator: "; ")
                cookie = cookie.isEmpty ? extra : cookie + "; " + extra
            }
            if !cookie.isEmpty { req.setValue(cookie, forHTTPHeaderField: "Cookie") }
            for (k, v) in extraHeaders { req.setValue(v, forHTTPHeaderField: k) }
            if let form {
                req.httpBody = Self.form(form)
                req.setValue("application/x-www-form-urlencoded; charset=UTF-8", forHTTPHeaderField: "Content-Type")
            }
            let data: Data, resp: URLResponse
            do { (data, resp) = try await api.data(for: req) }
            catch { throw ZLibError.network(Self.friendly(error)) }
            guard let http = resp as? HTTPURLResponse else { throw ZLibError.network("No answer from the server.") }

            if (300...399).contains(http.statusCode),
               let loc = http.value(forHTTPHeaderField: "Location"),
               let next = URL(string: loc, relativeTo: url)?.absoluteURL {
                if url.scheme == "https" && next.scheme != "https" { throw ZLibError.network("The server tried to switch to an insecure address.") }
                // A WAF may set a cookie on the redirect and expect it back.
                if let sc = http.value(forHTTPHeaderField: "Set-Cookie") {
                    for part in sc.components(separatedBy: CharacterSet(charactersIn: ";,")) {
                        let kv = part.split(separator: "=", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
                        if kv.count == 2, !["expires", "max-age", "domain", "path", "samesite", "secure", "httponly"].contains(kv[0].lowercased()) {
                            cookies[kv[0]] = kv[1]
                        }
                    }
                }
                if next.host != url.host, base == nil, let scheme = next.scheme, let host = next.host {
                    baseURL = scheme + "://" + host + (next.port.map { ":\($0)" } ?? "")
                }
                url = next
                continue
            }
            return Response(status: http.statusCode, data: data, headers: http.allHeaderFields, url: url)
        }
        throw ZLibError.network("The server kept redirecting.")
    }

    /// Sends a request and reads the JSON object it answers with.
    func json(_ path: String, method: String = "GET", form: [(String, String)]? = nil, base: String? = nil,
              auth: Bool = true, extraHeaders: [String: String] = [:], timeout: TimeInterval = 20) async throws -> [String: Any] {
        if auth && session == nil { throw ZLibError.notSignedIn }
        let r = try await send(path, method: method, form: form, base: base, auth: auth, extraHeaders: extraHeaders, timeout: timeout)
        guard let obj = try? JSONSerialization.jsonObject(with: r.data) as? [String: Any] else {
            if Self.looksLikeBotCheck(r.data) { throw ZLibError.blocked(r.url.host ?? "This server") }
            if r.status >= 400 { throw ZLibError.server("The server answered with error \(r.status).") }
            throw ZLibError.server("The server sent something unexpected. Try another mirror in Account.")
        }
        if !J.isSuccess(obj), let msg = Self.message(in: obj) {
            if msg == "Access denied" || r.status == 401 { throw ZLibError.server("Your sign-in has expired. Sign in again in Account.") }
            throw ZLibError.server(msg)
        }
        return obj
    }

    static func message(in d: [String: Any]) -> String? {
        if let s = d["error"] as? String { return s }
        if let e = d["error"] as? [String: Any], let m = e["message"] as? String { return m }
        if let errs = d["errors"] as? [Any], let first = errs.first {
            if let s = first as? String { return s }
            if let e = first as? [String: Any], let m = e["message"] as? String { return m }
        }
        if let r = d["response"] as? [String: Any], let m = r["message"] as? String { return m }
        return d["message"] as? String
    }

    static func looksLikeBotCheck(_ data: Data) -> Bool {
        let head = String(decoding: data.prefix(4096), as: UTF8.self)
        guard head.contains("<") else { return false }
        return ["Verifying your browser", "DiamWall", "/cdn-cgi/mitigation/", "__cf_chl", "Just a moment", "Checking your browser"]
            .contains { head.contains($0) }
    }

    static func friendly(_ error: Error) -> String {
        let e = error as NSError
        switch e.code {
        case NSURLErrorTimedOut: return "The server took too long to answer. Try again, or switch mirrors in Account."
        case NSURLErrorNotConnectedToInternet: return "You're offline."
        case NSURLErrorCannotFindHost, NSURLErrorDNSLookupFailed, NSURLErrorCannotConnectToHost:
            return "Couldn't reach this server. Tap Find a server in Account."
        default: return e.localizedDescription
        }
    }

    // MARK: - Account

    /// Signs in with email and password. Tries the website's rpc.php first, then the older /eapi/user/login,
    /// because Z-Library has switched which of the two works more than once.
    func login(email: String, password: String) async throws {
        guard let base = baseURL else { throw ZLibError.noServer }
        let endpoints: [(String, [(String, String)])] = [
            ("/rpc.php", [("isModal", "true"), ("email", email), ("password", password), ("site_mode", "books"),
                          ("action", "login"), ("gg_json_mode", "1"), ("redirectUrl", base + "/")]),
            ("/eapi/user/login", [("email", email), ("password", password)]),
        ]
        var firstError: Error?
        for (path, body) in endpoints {
            do {
                let r = try await send(path, method: "POST", form: body, auth: false, extraHeaders: [
                    "X-Requested-With": "XMLHttpRequest", "Origin": baseURL ?? base, "Referer": (baseURL ?? base) + "/",
                ])
                guard let d = try? JSONSerialization.jsonObject(with: r.data) as? [String: Any] else {
                    if Self.looksLikeBotCheck(r.data) { throw ZLibError.blocked(r.url.host ?? "This server") }
                    throw ZLibError.server("Sign-in failed: the server sent something unexpected.")
                }
                let s = (d["response"] as? [String: Any]) ?? (d["user"] as? [String: Any]) ?? [:]
                let uid = J.string(s["id"]) ?? J.string(s["user_id"]) ?? ""
                let key = J.string(s["remix_userkey"]) ?? J.string(s["user_key"]) ?? ""
                if !uid.isEmpty && !key.isEmpty {
                    Keychain.set(uid, for: "zl.uid")
                    Keychain.set(key, for: "zl.ukey")
                    Keychain.set(email, for: "zl.email")
                    return
                }
                throw ZLibError.badCredentials(Self.message(in: s) ?? Self.message(in: d) ?? "Incorrect email or password.")
            } catch let e as ZLibError {
                if case .blocked = e { throw e }
                if case .network = e { throw e }
                if firstError == nil { firstError = e }
            }
        }
        throw firstError ?? ZLibError.badCredentials("Incorrect email or password.")
    }

    /// Uses an existing remix_userid / remix_userkey pair instead of a password.
    func useSessionKeys(userId: String, userKey: String) {
        Keychain.set(userId, for: "zl.uid")
        Keychain.set(userKey, for: "zl.ukey")
    }

    func signOut() {
        Keychain.delete("zl.uid"); Keychain.delete("zl.ukey")
    }

    struct Profile { var name: String?; var email: String?; var today: Int; var limit: Int }

    func profile() async throws -> Profile {
        let d = try await json("/eapi/user/profile")
        let u = d["user"] as? [String: Any] ?? [:]
        return Profile(name: J.clean(J.string(u["name"])), email: J.clean(J.string(u["email"])),
                       today: J.int(u["downloads_today"]) ?? 0, limit: J.int(u["downloads_limit"]) ?? 0)
    }

    // MARK: - Books

    func search(_ query: String, filters: SearchFilters, page: Int) async throws -> Page<ZBook> {
        var body: [(String, String)] = [("message", query), ("page", String(page)), ("limit", "30")]
        for (i, l) in filters.languages.enumerated() { body.append(("languages[\(i)]", l)) }
        for (i, f) in filters.formats.enumerated() { body.append(("extensions[\(i)]", f)) }
        if !filters.order.isEmpty { body.append(("order", filters.order)) }
        let d = try await json("/eapi/book/search", method: "POST", form: body)
        var books = J.books(d["books"])
        if books.isEmpty, let exact = d["exactMatch"] as? [String: Any] { books = J.books(exact["books"]) }
        return Page(items: books, hasMore: Self.hasMore(d, page: page, count: books.count))
    }

    static func hasMore(_ d: [String: Any], page: Int, count: Int) -> Bool {
        if let p = d["pagination"] as? [String: Any], let total = J.int(p["total_pages"]) {
            return (J.int(p["current"]) ?? page) < total
        }
        return count >= 30
    }

    func popular(filters: SearchFilters) async throws -> [ZBook] {
        // With languages or formats chosen, an empty search ordered by popularity respects them; the plain
        // most-popular list does not.
        if !filters.languages.isEmpty || !filters.formats.isEmpty {
            var f = filters; f.order = "popular"
            if let p = try? await search("", filters: f, page: 1), !p.items.isEmpty { return p.items }
        }
        return J.books(try await json("/eapi/book/most-popular")["books"])
    }

    func recommended() async throws -> [ZBook] {
        J.books(try await json("/eapi/user/book/recommended")["books"])
    }

    func details(_ b: ZBook) async throws -> ZBook {
        let d = try await json("/eapi/book/\(b.id)/\(b.hash)")
        guard let raw = d["book"] as? [String: Any], let book = ZBook(json: raw) else { throw ZLibError.server("Couldn't load this book.") }
        return book
    }

    func similar(_ b: ZBook) async throws -> [ZBook] {
        J.books(try await json("/eapi/book/\(b.id)/\(b.hash)/similar")["books"])
    }

    func saved(page: Int) async throws -> Page<ZBook> {
        let d = try await json("/eapi/user/book/saved?order=saved_date&page=\(page)&limit=30")
        let b = J.books(d["books"])
        return Page(items: b, hasMore: Self.hasMore(d, page: page, count: b.count))
    }

    func downloaded(page: Int) async throws -> Page<ZBook> {
        let d = try await json("/eapi/user/book/downloaded?page=\(page)&limit=30")
        let b = J.books(d["books"])
        return Page(items: b, hasMore: Self.hasMore(d, page: page, count: b.count))
    }

    func setSaved(_ b: ZBook, _ on: Bool) async throws {
        _ = try await json("/eapi/user/book/\(b.id)/\(on ? "save" : "unsave")")
    }

    /// Asks for a signed download link. Fails with `.limitReached` when today's quota is used up.
    func downloadLink(_ b: ZBook) async throws -> URL {
        let d = try await json("/eapi/book/\(b.id)/\(b.hash)/file")
        let file = d["file"] as? [String: Any] ?? [:]
        guard let link = J.string(file["downloadLink"]), let url = URL(string: link, relativeTo: URL(string: baseURL ?? ""))?.absoluteURL else {
            if (file["allowDownload"] as? Bool) == false || J.int(file["allowDownload"]) == 0 { throw ZLibError.limitReached }
            throw ZLibError.server("Z-Library didn't give a download link for this book.")
        }
        return url
    }

    // MARK: - Mirrors

    /// Known mirrors: the plugin's bundled list, the seed list, and the operator's own live list when reachable.
    func candidateMirrors() async -> [String] {
        var list: [String] = []
        if let current = baseURL { list.append(current) }
        list += ["https://z-lib.fm", "https://z-lib.fo", "https://z-lib.gd", "https://z-library.do", "https://z-lib.gl",
                 "https://library-oceania.sk", "https://library-latin.sk", "https://library-asia.sk", "https://lib-africa.sk"]
        if let url = Bundle.main.url(forResource: "domains", withExtension: "json"),
           let data = try? Data(contentsOf: url),
           let d = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            list += Self.domains(in: d)
        }
        if let data = UserDefaults.standard.data(forKey: "zl.domains"),
           let d = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            list += Self.domains(in: d)
        }
        var seen = Set<String>()
        return list.filter { seen.insert($0).inserted }
    }

    static func domains(in d: [String: Any]) -> [String] {
        (d["domains"] as? [[String: Any]] ?? []).compactMap { J.string($0["domain"]) }
            .filter { !$0.hasSuffix(".onion") }
            .map { "https://" + $0 }
    }

    /// True when a mirror answers the API's health check with JSON (not a bot check).
    func isHealthy(_ base: String) async -> Bool {
        guard let r = try? await send("/eapi/info/ok", base: base, auth: false, timeout: 8),
              let d = try? JSONSerialization.jsonObject(with: r.data) as? [String: Any] else { return false }
        return J.isSuccess(d)
    }

    /// Checks mirrors in parallel and switches to the first healthy one, preferring the list's order.
    func discoverMirror(progress: @escaping (String) -> Void = { _ in }) async -> String? {
        let candidates = await candidateMirrors()
        let found: String? = await withTaskGroup(of: (Int, String, Bool).self) { group in
            for (i, c) in candidates.enumerated() {
                group.addTask { (i, c, await self.isHealthy(c)) }
            }
            var best: (Int, String)?
            for await (i, c, ok) in group {
                progress(c)
                if ok, best == nil || i < best!.0 {
                    best = (i, c)
                    if i < 3 { group.cancelAll(); break }
                }
            }
            return best?.1
        }
        if let found {
            baseURL = found
            // Refresh the operator's own list in the background for next time.
            if let d = try? await json("/eapi/info/domains/singlelogin", auth: false),
               let data = try? JSONSerialization.data(withJSONObject: d) {
                UserDefaults.standard.set(data, forKey: "zl.domains")
            }
        }
        return found
    }
}

/// Stops URLSession following redirects so `send` can handle mirror moves itself.
private final class NoRedirect: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}
