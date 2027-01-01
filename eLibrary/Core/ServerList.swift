import Foundation

/// The zlibrary plugin's two server lists: the one built into it (`SEED_URLS` in zlibrary/config_catalog.lua) and the one it
/// updates between releases (assets/domains.json). Every build ships the lists of that day (Scripts/update-servers.py);
/// after that the app reads them from the plugin's own repository itself, a few times a day.
struct ServerList: Codable {
    /// When these lists were read from the plugin (seconds since 1970).
    var updated: Double
    var seeds: [String]
    var domains: [String]

    var all: Set<String> { Set(seeds + domains) }

    static let bundled: ServerList = {
        if let url = Bundle.main.url(forResource: "servers", withExtension: "json"), let d = try? Data(contentsOf: url),
           let l = try? JSONDecoder().decode(ServerList.self, from: d), !l.seeds.isEmpty { return l }
        return ServerList(updated: 0, seeds: ["z-lib.fo"], domains: [])
    }()

    /// The plugin's own files only, over three routes. These lists decide which server is sent your sign-in, so they never
    /// come from a proxy run by someone else. GitHub first: the other two can be up to 12 hours behind.
    private static let routes = [
        "https://raw.githubusercontent.com/ZlibraryKO/zlibrary.koplugin/main/",
        "https://fastly.jsdelivr.net/gh/ZlibraryKO/zlibrary.koplugin@main/",
        "https://cdn.jsdelivr.net/gh/ZlibraryKO/zlibrary.koplugin@main/",
    ]

    /// The plugin's lists as they are now, or nil if no route works. `seeds` are kept if only that file can't be read.
    static func fetch(keeping seeds: [String]) async -> ServerList? {
        for route in routes {
            async let list = text(route + "assets/domains.json")
            async let code = text(route + "zlibrary/config_catalog.lua")
            let (json, lua) = await (list, code)
            guard let json, let domains = domains(in: Data(json.utf8)), domains.count >= 5 else { continue }
            let found = lua.map(seedsIn) ?? []
            return ServerList(updated: Date().timeIntervalSince1970, seeds: found.count >= 3 ? found : seeds, domains: domains)
        }
        return nil
    }

    /// The last resort when none of the routes work: the list the current Z-Library server gives out itself.
    static func fromServer(_ origin: URL) async -> [String] {
        guard let t = await text(origin.absoluteString + "/eapi/info/domains/singlelogin") else { return [] }
        return domains(in: Data(t.utf8)) ?? []
    }

    private static func text(_ address: String) async -> String? {
        guard let url = URL(string: address) else { return nil }
        var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 8)
        ZAPI.applyHeaders(&req)
        guard let (data, resp) = try? await URLSession.shared.data(for: req), (resp as? HTTPURLResponse)?.statusCode == 200 else { return nil }
        return String(data: data, encoding: .utf8)
    }

    static func domains(in data: Data) -> [String]? {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any], let list = obj["domains"] as? [[String: Any]] else { return nil }
        let hosts = clean(list.compactMap { $0["domain"] as? String })
        return hosts.isEmpty ? nil : hosts
    }

    /// The addresses in the plugin's `SEED_URLS = { … }` table, in order, without the ones it has commented out.
    static func seedsIn(_ lua: String) -> [String] {
        guard let start = lua.range(of: "Config.SEED_URLS = {"), let end = lua.range(of: "\n}", range: start.upperBound..<lua.endIndex) else { return [] }
        return clean(lua[start.upperBound..<end.lowerBound].split(separator: "\n").compactMap { line in
            let l = line.trimmingCharacters(in: .whitespaces)
            guard l.hasPrefix("\"https://") else { return nil }
            return String(l.dropFirst("\"https://".count).prefix { $0 != "/" && $0 != "\"" })
        })
    }

    /// Plain web host names only, each once.
    private static func clean(_ hosts: [String]) -> [String] {
        var seen = Set<String>()
        return hosts.map { $0.lowercased().trimmingCharacters(in: .whitespaces) }.filter {
            $0.range(of: "^[a-z0-9-]+(\\.[a-z0-9-]+)*\\.[a-z]{2,}$", options: .regularExpression) != nil
                && !$0.hasSuffix(".onion") && seen.insert($0).inserted
        }
    }
}
