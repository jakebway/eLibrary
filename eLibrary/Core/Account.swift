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
        // Moved off a dead server: re-test them all right away and settle on the fastest.
        api.onFailover = { [weak self] in Task { @MainActor in await self?.keepFastest(maxAge: 30) } }
        // A slow answer: re-test if the last check is more than a minute old.
        api.onSlow = { [weak self] in Task { @MainActor in await self?.keepFastest(maxAge: 60) } }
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

    /// Tests every server on the list, then switches to the fastest one that answers.
    func findFastestServer() async {
        guard !testing else { return }
        testing = true; serverResults = []; testTotal = 0; testNote = nil
        defer { testing = false }
        let ranked = await api.benchmark { [weak self] results, total in
            self?.serverResults = results; self?.testTotal = total
        }
        serverResults = ranked
        guard let best = ranked.first(where: { $0.ms != nil }) else {
            testNote = "None of the servers answered. Check your connection, or try your own address below."
            return
        }
        for r in ranked where r.ms != nil { api.clearBlocked(r.host) }      // it answers as Z-Library again
        // Settle on the preferred server, but only one that really works: try it, then the next fastest, and so on.
        let preferred = Self.choose(from: ranked, current: host, random: Int.random(in: 0..<3)) ?? best.host
        let order = [preferred] + ranked.filter { $0.ms != nil && $0.host != preferred }.prefix(7).map(\.host)
        var chosen = preferred
        for h in order where await ZAPI.verify(h) { chosen = h; break }
        use(server: chosen)
        testNote = nil
    }

    /// Which server to settle on. Like the plugin, not always the single quickest: stay where you are while the current
    /// server is still within reach of the best (so the app doesn't hop between near-equal servers), otherwise pick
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

    private var lastCheck: Date?

    /// Runs on every launch: re-tests the servers and moves to the fastest, unless the user set their own address.
    func autoPickServer() async { await keepFastest(maxAge: 0) }

    /// Keeps the app on the fastest working server without anyone pressing a button. Called at launch, whenever the app
    /// comes back to the front, every 15 minutes while it's open, after any server stops answering, and after a slow answer.
    /// `maxAge`: skip if the last full test is newer than this many seconds.
    func keepFastest(maxAge: TimeInterval) async {
        guard customServer.isEmpty, !testing else { return }
        if let last = lastCheck, Date().timeIntervalSince(last) < maxAge { return }
        lastCheck = Date()
        await findFastestServer()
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
