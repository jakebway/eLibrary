import SwiftUI
import Security

/// Sign-in state, saved filters and the current server. Credentials live in the Keychain.
@MainActor
final class Account: ObservableObject {
    @Published var email: String = UserDefaults.standard.string(forKey: "acct.email") ?? ""
    @Published var signedIn = false
    @Published var host: String = UserDefaults.standard.string(forKey: "zlib.host") ?? "—"
    @Published var quota: (today: Int, limit: Int)?
    @Published var busy = false
    @Published var testing = false
    @Published var serverResults: [ServerResult] = []
    @Published var testTotal = 0
    @Published var testNote: String?
    @Published var diagnosis: [String] = []
    @Published var diagnosing = false
    @Published var customServer: String = UserDefaults.standard.string(forKey: "zlib.custom") ?? ""
    @Published var filters: SearchFilters = {
        if let d = UserDefaults.standard.data(forKey: "filters"), let f = try? JSONDecoder().decode(SearchFilters.self, from: d) { return f }
        return SearchFilters()
    }() {
        didSet { if let d = try? JSONEncoder().encode(filters) { UserDefaults.standard.set(d, forKey: "filters") } }
    }

    private let api = ZAPI.shared

    init() {
        api.onBaseChange = { [weak self] url in Task { @MainActor in self?.host = url.host ?? "—" } }
        // Moved off a dead server: check the few best-known servers (not all of them) and settle on a good one.
        api.onFailover = { [weak self] in Task { @MainActor in await self?.lightCheck(minGap: 120) } }
        // Every real request's time feeds a running average, like a streaming player judging its CDN by real downloads.
        api.onTiming = { [weak self] h, ms in Task { @MainActor in self?.observe(host: h, ms: ms) } }
        if let id = Keychain.get("userID"), let key = Keychain.get("userKey") {
            api.userID = id; api.userKey = key; signedIn = true
        }
    }

    func signIn(email: String, password: String) async throws {
        busy = true; defer { busy = false }
        try await api.login(email: email.trimmingCharacters(in: .whitespaces), password: password)
        Keychain.set("userID", api.userID); Keychain.set("userKey", api.userKey)
        self.email = email
        UserDefaults.standard.set(email, forKey: "acct.email")
        signedIn = true
        await refreshQuota()
    }

    func signOut() {
        api.userID = nil; api.userKey = nil
        Keychain.set("userID", nil); Keychain.set("userKey", nil)
        signedIn = false; quota = nil
    }

    func refreshQuota() async {
        guard signedIn else { return }
        quota = try? await api.profile() ?? nil
        if email.isEmpty, let e = api.profileEmail {
            email = e
            UserDefaults.standard.set(e, forKey: "acct.email")
        }
    }

    /// Uses the address the user typed (empty goes back to automatic). Returns false when it isn't a valid address.
    func applyCustomServer(_ text: String) -> Bool {
        guard api.setCustomServer(text) else { return false }
        customServer = UserDefaults.standard.string(forKey: "zlib.custom") ?? ""
        host = api.base?.host ?? UserDefaults.standard.string(forKey: "zlib.host") ?? "—"
        return true
    }

    // MARK: Choosing a server
    //
    // Modelled on how streaming apps pick a CDN: stay on a server while it works well (switching costs a fresh
    // connection and can land on a worse one), judge it by how real requests perform rather than constant pinging, and
    // when something goes wrong look at a handful of the best-known servers first, not the whole list. The whole list
    // is only tested on request, the first time, when nothing else answers, or every few days in the background.
    // That keeps the app to a few requests at launch instead of well over a hundred, and less traffic is also less
    // likely to get the app's requests limited.

    private static let rankingKey = "zlib.ranking", rankedAtKey = "zlib.rankedAt"
    /// The last measured time (ms) for each server that answered, fastest first. Survives relaunches.
    private var ranking: [ServerResult] = {
        let raw = UserDefaults.standard.array(forKey: Account.rankingKey) as? [[String: Any]] ?? []
        return raw.compactMap { d in (d["h"] as? String).map { ServerResult(host: $0, ms: d["ms"] as? Int) } }
    }()
    private var rankedAt: Date? = UserDefaults.standard.object(forKey: Account.rankedAtKey) as? Date

    private func saveRanking(full: Bool) {
        ranking = ZAPI.ranked(ranking)
        UserDefaults.standard.set(ranking.map { ["h": $0.host, "ms": $0.ms as Any] }, forKey: Self.rankingKey)
        if full { rankedAt = Date(); UserDefaults.standard.set(rankedAt, forKey: Self.rankedAtKey) }
    }

    private func merge(_ results: [ServerResult]) {
        for r in results {
            ranking.removeAll { $0.host == r.host }
            ranking.append(r)
        }
    }

    /// Settles on the preferred server among `ranked`, but only one that really answers a real call.
    private func settle(from ranked: [ServerResult]) async -> Bool {
        guard let best = ranked.first(where: { $0.ms != nil }) else { return false }
        let preferred = Self.choose(from: ranked, current: host, random: Int.random(in: 0..<3)) ?? best.host
        let order = [preferred] + ranked.filter { $0.ms != nil && $0.host != preferred }.prefix(6).map(\.host)
        for h in order where await ZAPI.verify(h) {
            api.clearBlocked(h)
            use(server: h)
            lastGood = Date()
            return true
        }
        return false
    }

    /// Tests every server on the list, then switches to a fast one that really works. Settings' button, the first
    /// launch, and the fallback when the quick check finds nothing.
    func findFastestServer() async {
        guard !testing else { return }
        testing = true; serverResults = []; testTotal = 0; testNote = nil
        defer { testing = false }
        let ranked = await api.benchmark { [weak self] results, total in
            self?.serverResults = results; self?.testTotal = total
        }
        serverResults = ranked
        ranking = ranked.filter { $0.ms != nil }
        saveRanking(full: true)
        lastLight = Date()
        if !(await settle(from: ranked)) {
            testNote = ranked.contains(where: { $0.ms != nil })
                ? "Servers answer, but none returned books just now. Try again in a minute."
                : "None of the servers answered. Check your connection, or try your own address below."
            return
        }
        testNote = nil
    }

    private var lastLight: Date?
    private var lastGood: Date?

    /// The quick check: the current server, the five best from last time and two others, eight servers at most.
    func lightCheck(minGap: TimeInterval = 0) async {
        guard customServer.isEmpty, !testing else { return }
        if let t = lastLight, Date().timeIntervalSince(t) < minGap { return }
        lastLight = Date()
        if ranking.isEmpty { await findFastestServer(); return }
        var hosts: [String] = []
        func add(_ h: String) { if !hosts.contains(h) { hosts.append(h) } }
        if host != "—" { add(host) }
        ranking.filter { $0.ms != nil }.prefix(5).forEach { add($0.host) }
        api.allServers().filter { !hosts.contains($0) }.shuffled().prefix(2).forEach(add)
        let results = await withTaskGroup(of: ServerResult.self) { g -> [ServerResult] in
            for h in hosts { g.addTask { ServerResult(host: h, ms: await ZAPI.timedProbe(h)) } }
            var out: [ServerResult] = []
            for await r in g { out.append(r) }
            return out
        }
        merge(results)
        saveRanking(full: false)
        if !(await settle(from: ZAPI.ranked(results))) { await findFastestServer() }
    }

    /// At launch: go straight back to the server that worked last time if it still does (one request), otherwise do
    /// the quick check. The full test runs the first time, and quietly every three days.
    func startup() async {
        guard customServer.isEmpty else { return }
        if ranking.isEmpty || host == "—" { await findFastestServer(); return }
        if await ZAPI.verify(host) {
            api.pin(host: host)
            lastGood = Date()
        } else {
            await lightCheck()
        }
        if rankedAt.map({ Date().timeIntervalSince($0) > 3 * 86400 }) ?? true {
            Task { try? await Task.sleep(nanoseconds: 20_000_000_000); await self.refreshRankingQuietly() }
        }
    }

    /// Back in the app after a while: one request to make sure the current server still works.
    func resumed() async {
        guard customServer.isEmpty, !testing, let t = lastGood, Date().timeIntervalSince(t) > 30 * 60 else { return }
        if await ZAPI.verify(host) { lastGood = Date() } else { await lightCheck(minGap: 60) }
    }

    /// Re-measures every server in the background without switching unless the current one is clearly worse.
    private func refreshRankingQuietly() async {
        guard customServer.isEmpty, !testing else { return }
        let ranked = await api.benchmark { _, _ in }
        guard ranked.contains(where: { $0.ms != nil }) else { return }
        ranking = ranked.filter { $0.ms != nil }
        saveRanking(full: true)
        if Self.choose(from: ranked, current: host, random: 0) != host { _ = await settle(from: ranked) }
    }

    // Passive measurement: a running average of how long real requests take on each server.
    private var average: [String: Double] = [:]

    private func observe(host h: String, ms: Int) {
        guard !h.isEmpty else { return }
        average[h] = average[h].map { $0 * 0.8 + Double(ms) * 0.2 } ?? Double(ms)
        if h == host { lastGood = Date() }
        // Only real slowness counts: averaged over several requests and well behind the best-known server.
        guard h == host, let avg = average[h], let best = ranking.first?.ms else { return }
        let threshold = max(Double(best) * 3, Double(best) + 1500)
        if avg > threshold { Task { await lightCheck(minGap: 600) } }
    }

    /// Which server to settle on. Like the plugin, not always the single quickest: stay where you are while the current
    /// server is within reach of the best (so the app doesn't hop between near-equal servers), otherwise pick
    /// from the fastest three, which also spreads the load. `random` is 0...2.
    nonisolated static func choose(from ranked: [ServerResult], current: String, random: Int) -> String? {
        let ok = ranked.filter { $0.ms != nil }
        guard let best = ok.first, let bestMS = best.ms else { return nil }
        let limit = max(Int(Double(bestMS) * 1.5), bestMS + 120)
        if let cur = ok.first(where: { $0.host == current }), let ms = cur.ms, ms <= limit { return current }
        let pool = ok.prefix(3).filter { ($0.ms ?? .max) <= limit }
        return pool.isEmpty ? best.host : pool[min(random, pool.count - 1)].host
    }

    /// Shows what the current server answers for the health check, Popular and a search, exactly as received.
    func runDiagnosis() async {
        guard !diagnosing else { return }
        diagnosing = true; diagnosis = []; defer { diagnosing = false }
        diagnosis = await api.diagnose()
    }

    /// Switch to a specific server from the test results.
    func use(server host: String) {
        api.pin(host: host)
        customServer = ""
        self.host = host
    }

    /// Call when a request says the saved sign-in no longer works.
    func sessionExpired() { signOut() }
}

enum Keychain {
    static func get(_ key: String) -> String? {
        let q: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: "eLibrary",
                                kSecAttrAccount as String: key, kSecReturnData as String: true]
        var out: AnyObject?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess, let d = out as? Data else {
            return UserDefaults.standard.string(forKey: "kc." + key)   // fallback if the Keychain is unavailable when sideloaded
        }
        return String(data: d, encoding: .utf8)
    }

    static func set(_ key: String, _ value: String?) {
        let base: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: "eLibrary", kSecAttrAccount as String: key]
        SecItemDelete(base as CFDictionary)
        UserDefaults.standard.removeObject(forKey: "kc." + key)
        guard let value else { return }
        var add = base
        add[kSecValueData as String] = Data(value.utf8)
        add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
        if SecItemAdd(add as CFDictionary, nil) != errSecSuccess {
            UserDefaults.standard.set(value, forKey: "kc." + key)
        }
    }
}
