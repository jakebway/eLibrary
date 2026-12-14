import Foundation
import SwiftUI

/// Sign-in state, search preferences and recent searches.
@MainActor
final class AppState: ObservableObject {
    static let shared = AppState()

    @Published var signedIn: Bool
    @Published var server: String?
    @Published var profile: ZLibClient.Profile?
    @Published var filters: SearchFilters { didSet { persistFilters() } }
    @Published var recentSearches: [String] { didSet { UserDefaults.standard.set(recentSearches, forKey: "recent") } }
    @Published var tab: Tab = .library

    enum Tab: Hashable { case library, discover, account }

    private init() {
        signedIn = ZLibClient.shared.session != nil
        server = ZLibClient.shared.baseURL
        if let d = UserDefaults.standard.data(forKey: "filters"), let f = try? JSONDecoder().decode(SearchFilters.self, from: d) {
            filters = f
        } else {
            filters = SearchFilters()
        }
        recentSearches = UserDefaults.standard.stringArray(forKey: "recent") ?? []
    }

    var email: String? { Keychain.get("zl.email") }
    var serverHost: String { server.flatMap { URL(string: $0)?.host } ?? "Not set" }

    private func persistFilters() {
        if let d = try? JSONEncoder().encode(filters) { UserDefaults.standard.set(d, forKey: "filters") }
    }

    func remember(search q: String) {
        let t = q.trimmingCharacters(in: .whitespaces)
        guard !t.isEmpty else { return }
        recentSearches.removeAll { $0.caseInsensitiveCompare(t) == .orderedSame }
        recentSearches.insert(t, at: 0)
        if recentSearches.count > 12 { recentSearches.removeLast(recentSearches.count - 12) }
    }

    func refreshServer() { server = ZLibClient.shared.baseURL }

    func didSignIn() {
        signedIn = true
        refreshServer()
        Task { await loadProfile() }
    }

    func signOut() {
        ZLibClient.shared.signOut()
        signedIn = false
        profile = nil
    }

    func loadProfile() async {
        guard signedIn else { return }
        if let p = try? await ZLibClient.shared.profile() { profile = p }
        refreshServer()
    }

    /// First launch: find a working mirror without asking.
    func ensureServer() async {
        if ZLibClient.shared.baseURL == nil { _ = await ZLibClient.shared.discoverMirror() }
        refreshServer()
    }
}
