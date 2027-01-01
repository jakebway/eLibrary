import SwiftUI
import Security

/// Sign-in state, saved filters and the current server. Credentials live in the Keychain.
@MainActor
final class Account: ObservableObject {
    @Published var email: String = UserDefaults.standard.string(forKey: "acct.email") ?? ""
    @Published var signedIn = false
    @Published var host: String = ZAPI.shared.base?.host ?? "—"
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
        host = api.base?.host ?? "—"
        return true
    }

    // MARK: Choosing a server
    //
    // The plugin's way (see ZAPI): the saved server is used until a request finds it dead, then discovery picks the
    // first that answers. This button is its "Auto-discover base URL": test every server, pick one of the fastest five.

    /// How many servers are known, and when the plugin's lists were last read.
    @Published private(set) var serverList: (count: Int, updated: Date) = (0, .distantPast)

    func findFastestServer() async {
        guard !testing else { return }
        testing = true; serverResults = []; testTotal = 0; testNote = nil
        defer { testing = false }
        let r = await api.discoverAll { [weak self] results, total in
            self?.serverResults = results; self?.testTotal = total
        }
        serverResults = r.results
        noteServerList()
        if let chosen = r.chosen {
            customServer = ""
            host = chosen
        } else {
            testNote = "None of the servers answered. Check your connection, or try your own address below."
        }
    }

    private var lastVerify = Date.distantPast

    /// Opening the app or coming back to it: keep up with the plugin's server lists.
    func refreshServerList() async {
        await api.refreshServers(force: ProcessInfo.processInfo.arguments.contains("-freshServerList"))      // UI test: always download
        noteServerList()
    }

    private func noteServerList() { serverList = (api.serverCount, api.serversUpdated) }

    /// App launch: pick the fastest server, quietly (a server you chose yourself is left alone).
    func pickOnLaunch() async {
        guard customServer.isEmpty, !testing else { return }
        if let h = await api.pickFastest() { host = h }
        noteServerList()
        lastVerify = Date()
    }

    /// Opening Discover: make sure the current server still answers, and change only if it doesn't (at most every 3 minutes).
    func verifyForDiscover() async {
        guard customServer.isEmpty, !testing, Date().timeIntervalSince(lastVerify) > 180 else { return }
        lastVerify = Date()
        if let new = await api.verifyCurrent() { host = new }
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
