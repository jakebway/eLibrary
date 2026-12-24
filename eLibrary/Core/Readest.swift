import SwiftUI
import CryptoKit

/// A book in the user's Readest cloud library.
struct ReadestBook: Identifiable, Hashable {
    let hash: String
    let title: String
    let author: String
    let format: String
    let inCloud: Bool
    var id: String { hash }
    var readable: Bool { SearchFilters.readable.contains(format) }
}

enum ReadestError: LocalizedError {
    case message(String)
    var errorDescription: String? { if case .message(let m) = self { return m }; return nil }
}

/// Readest keeps accounts on Supabase and synced book files on its own storage API (the same calls the
/// Readest apps and its KOReader plugin make). Signing in uses your normal Readest email and password.
@MainActor
final class Readest: ObservableObject {
    @Published var signedIn = false
    @Published var email = UserDefaults.standard.string(forKey: "readest.email") ?? ""
    @Published var busy = false
    @Published var books: [ReadestBook] = []
    @Published var loadError: String?
    @Published var states: [String: DownloadState] = [:]
    /// Books (by local id) being uploaded to the Readest cloud right now, and the last result to tell the user about.
    @Published var uploading: Set<String> = []
    @Published var uploadNotice: String?

    /// Readest's public (anon) Supabase key, the same one its open-source KOReader plugin ships with. Built in; only changes if Readest rotates it.
    @Published var anonKey: String = (UserDefaults.standard.string(forKey: "readest.anonKey")).flatMap { $0.isEmpty ? nil : $0 } ?? Readest.builtInKey {
        didSet { UserDefaults.standard.set(anonKey, forKey: "readest.anonKey") }
    }
    static let builtInKey = "eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9.eyJpc3MiOiJzdXBhYmFzZSIsInJlZiI6InZic3l4ZnVzampxZHhranFseXNjIiwicm9sZSI6ImFub24iLCJpYXQiOjE3MzQxMjM2NzEsImV4cCI6MjA0OTY5OTY3MX0.3U5Uqaou_1SgrVe1eo9rApc0uKjqhpQdUXhvwUHmUfg"

    private let auth = "https://vbsyxfusjjqdxkjqlysc.supabase.co/auth/v1/token"
    private let api = "https://web.readest.com/api"
    private var userID = Keychain.get("readest.user") ?? ""
    private var token = Keychain.get("readest.access") ?? ""
    private var refresh = Keychain.get("readest.refresh") ?? ""
    private var expires: TimeInterval = UserDefaults.standard.double(forKey: "readest.expires")

    init() { signedIn = !refresh.isEmpty }

    // MARK: Account

    func signIn(email: String, password: String) async throws {
        busy = true; defer { busy = false }
        let e = email.trimmingCharacters(in: .whitespaces)
        try await tokenRequest(grant: "password", body: ["email": e, "password": password])
        self.email = e
        UserDefaults.standard.set(e, forKey: "readest.email")
        signedIn = true
    }

    func signOut() {
        token = ""; refresh = ""; userID = ""; expires = 0
        for k in ["user", "access", "refresh"] { Keychain.set("readest." + k, nil) }
        signedIn = false; books = []; states = [:]
    }

    private func tokenRequest(grant: String, body: [String: String]) async throws {
        guard !anonKey.trimmingCharacters(in: .whitespaces).isEmpty else {
            throw ReadestError.message("Readest sign-in needs its public key. It is under Advanced on the connect screen.")
        }
        var req = URLRequest(url: URL(string: auth + "?grant_type=" + grant)!)
        req.httpMethod = "POST"
        req.setValue(anonKey.trimmingCharacters(in: .whitespacesAndNewlines), forHTTPHeaderField: "apikey")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONSerialization.data(withJSONObject: body)
        let (data, resp) = try await URLSession.shared.data(for: req)
        let d = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
        guard (resp as? HTTPURLResponse)?.statusCode == 200, let t = d["access_token"] as? String else {
            let m = (d["msg"] as? String) ?? (d["error_description"] as? String) ?? (d["message"] as? String)
            if grant == "refresh_token" { signOut() }
            throw ReadestError.message(m ?? "Couldn't sign in to Readest. Check your email and password.")
        }
        token = t
        refresh = (d["refresh_token"] as? String) ?? refresh
        userID = ((d["user"] as? [String: Any])?["id"] as? String) ?? userID
        expires = (d["expires_at"] as? Double) ?? Date().timeIntervalSince1970 + ((d["expires_in"] as? Double) ?? 3600)
        Keychain.set("readest.user", userID); Keychain.set("readest.access", token); Keychain.set("readest.refresh", refresh)
        UserDefaults.standard.set(expires, forKey: "readest.expires")
    }

    private func validToken() async throws -> String {
        if Date().timeIntervalSince1970 > expires - 120 {
            try await tokenRequest(grant: "refresh_token", body: ["refresh_token": refresh])
        }
        return token
    }

    private func authed(_ url: URL) async throws -> URLRequest {
        var r = URLRequest(url: url)
        r.setValue("Bearer " + (try await validToken()), forHTTPHeaderField: "Authorization")
        r.timeoutInterval = 45
        return r
    }

    // MARK: Library

    func loadLibrary() async {
        guard signedIn else { return }
        busy = true; loadError = nil; defer { busy = false }
        do {
            let req = try await authed(URL(string: api + "/sync?since=0&type=books")!)
            let (data, resp) = try await URLSession.shared.data(for: req)
            guard (resp as? HTTPURLResponse)?.statusCode == 200 else { throw ReadestError.message("Readest didn't accept the request. Try signing in again.") }
            let d = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
            let rows = d["books"] as? [[String: Any]] ?? []
            books = rows.compactMap { r in
                guard r["deleted_at"] == nil || r["deleted_at"] is NSNull,
                      let h = (r["book_hash"] as? String) ?? (r["hash"] as? String), !h.isEmpty,
                      (r["title"] as? String) != "Dummy Book" else { return nil }
                let up = r["uploaded_at"]
                return ReadestBook(hash: h, title: (r["title"] as? String) ?? "Untitled", author: (r["author"] as? String) ?? "",
                                   format: ((r["format"] as? String) ?? "epub").lowercased(),
                                   inCloud: up != nil && !(up is NSNull))
            }.sorted { $0.title.localizedCaseInsensitiveCompare($1.title) == .orderedAscending }
        } catch { loadError = error.localizedDescription }
    }

    // MARK: Covers

    private let coverMem = NSCache<NSString, UIImage>()
    private var coverDir: URL {
        let d = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("readest-covers")
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }

    /// A cover already on hand (memory or disk), so rows never flash.
    func cachedCover(_ b: ReadestBook) -> UIImage? {
        if let i = coverMem.object(forKey: b.hash as NSString) { return i }
        if let d = try? Data(contentsOf: coverDir.appendingPathComponent(b.hash + ".img")), let i = UIImage(data: d) {
            coverMem.setObject(i, forKey: b.hash as NSString); return i
        }
        return nil
    }

    /// Readest keeps each book's cover next to its file in the same cloud storage.
    func loadCover(_ b: ReadestBook) async -> UIImage? {
        if let i = cachedCover(b) { return i }
        guard b.inCloud, !userID.isEmpty else { return nil }
        do {
            var comps = URLComponents(string: api + "/storage/download")!
            comps.queryItems = [URLQueryItem(name: "fileKey", value: "\(userID)/Readest/Books/\(b.hash)/cover.png")]
            let (data, resp) = try await URLSession.shared.data(for: try await authed(comps.url!))
            guard (resp as? HTTPURLResponse)?.statusCode == 200,
                  let link = ((try? JSONSerialization.jsonObject(with: data)) as? [String: Any])?["downloadUrl"] as? String,
                  let url = URL(string: link) else { return nil }
            let (img, r2) = try await URLSession.shared.data(from: url)
            guard (r2 as? HTTPURLResponse)?.statusCode == 200, let image = UIImage(data: img) else { return nil }
            coverMem.setObject(image, forKey: b.hash as NSString)
            try? img.write(to: coverDir.appendingPathComponent(b.hash + ".img"), options: .atomic)
            return image
        } catch { return nil }
    }

    // MARK: Download

    func download(_ b: ReadestBook, into library: LibraryStore) {
        guard states[b.id] == nil else { return }
        states[b.id] = .preparing
        Task {
            do {
                let key = "\(userID)/Readest/Books/\(b.hash)/\(b.hash).\(b.format)"
                var comps = URLComponents(string: api + "/storage/download")!
                comps.queryItems = [URLQueryItem(name: "fileKey", value: key)]
                let req = try await authed(comps.url!)
                let (data, resp) = try await URLSession.shared.data(for: req)
                let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
                guard code == 200, let link = ((try? JSONSerialization.jsonObject(with: data)) as? [String: Any])?["downloadUrl"] as? String,
                      let url = URL(string: link) else {
                    throw ReadestError.message(code == 404 ? "This book isn't uploaded to your Readest cloud." : "Readest wouldn't give a download link.")
                }
                states[b.id] = .downloading(0)
                let (tmp, r2) = try await URLSession.shared.download(from: url)
                guard (r2 as? HTTPURLResponse)?.statusCode == 200 else { throw ReadestError.message("The download failed.") }
                let named = FileManager.default.temporaryDirectory
                    .appendingPathComponent(LibraryStore.safeName(b.title) + "." + b.format)
                try? FileManager.default.removeItem(at: named)
                try FileManager.default.moveItem(at: tmp, to: named)
                guard await library.add(from: named, meta: nil, move: true) != nil else { throw ReadestError.message("Couldn't save the file.") }
                states[b.id] = nil
            } catch { states[b.id] = .failed(error.localizedDescription) }
        }
    }

    // MARK: Upload

    /// Formats the Readest apps can open.
    static let uploadable: Set<String> = ["epub", "pdf", "cbz", "fb2", "mobi", "azw3", "azw"]

    /// Readest's book id: an MD5 over 1 KB samples taken at fixed spots through the file (its `partialMD5`).
    nonisolated static func partialMD5(_ url: URL) throws -> String {
        let h = try FileHandle(forReadingFrom: url)
        defer { try? h.close() }
        let size = try h.seekToEnd()
        var md5 = Insecure.MD5()
        for i in -1...10 {
            let start: UInt64 = i == -1 ? 0 : UInt64(1024) << UInt64(2 * i)
            if start >= size { break }
            try h.seek(toOffset: start)
            if let d = try h.read(upToCount: Int(min(1024, size - start))) { md5.update(data: d) }
        }
        return md5.finalize().map { String(format: "%02x", $0) }.joined()
    }

    private func jsonPost(_ path: String, _ body: [String: Any]) async throws -> (Data, Int) {
        var req = try await authed(URL(string: api + path)!)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONSerialization.data(withJSONObject: body)
        let (data, resp) = try await URLSession.shared.data(for: req)
        return (data, (resp as? HTTPURLResponse)?.statusCode ?? 0)
    }

    /// Asks Readest for an upload link for `name` (under your cloud folder) and sends the file there.
    private func put(name: String, bookHash: String, file: URL? = nil, data: Data? = nil) async throws {
        let size = file.flatMap { (try? FileManager.default.attributesOfItem(atPath: $0.path)[.size] as? Int) ?? nil } ?? data?.count ?? 0
        let (reply, code) = try await jsonPost("/storage/upload", ["fileName": name, "fileSize": size, "bookHash": bookHash])
        let obj = (try? JSONSerialization.jsonObject(with: reply)) as? [String: Any]
        guard code == 200, let link = obj?["uploadUrl"] as? String, let url = URL(string: link) else {
            if code == 403 { throw ReadestError.message("Readest says there isn't enough cloud storage left, or you need to sign in again.") }
            throw ReadestError.message("Readest wouldn't give an upload link (\(code)).")
        }
        var req = URLRequest(url: url)
        req.httpMethod = "PUT"
        req.timeoutInterval = 600
        let resp: URLResponse
        if let file { (_, resp) = try await URLSession.shared.upload(for: req, fromFile: file) }
        else { (_, resp) = try await URLSession.shared.upload(for: req, from: data ?? Data()) }
        let c = (resp as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(c) else { throw ReadestError.message("The upload to Readest failed (\(c)).") }
    }

    func upload(_ b: LocalBook, file: URL, cover: UIImage?) {
        guard signedIn, !uploading.contains(b.id) else { return }
        uploading.insert(b.id)
        Task {
            defer { uploading.remove(b.id) }
            do {
                let ext = b.format.lowercased()
                let hash = try await Task.detached { try Readest.partialMD5(file) }.value
                if books.contains(where: { $0.hash == hash && $0.inCloud }) {
                    uploadNotice = "\u{201C}\(b.title)\u{201D} is already in your Readest library."
                    return
                }
                let dir = "Readest/Books/\(hash)"
                if let png = cover?.pngData() { try? await put(name: "\(dir)/cover.png", bookHash: hash, data: png) }
                try await put(name: "\(dir)/\(hash).\(ext)", bookHash: hash, file: file)
                let now = Int(Date().timeIntervalSince1970 * 1000)
                let meta = Insecure.MD5.hash(data: Data((b.title + "|" + b.author).utf8)).map { String(format: "%02x", $0) }.joined()
                let record: [String: Any] = [
                    "hash": hash, "metaHash": meta, "format": ext.uppercased(), "title": b.title, "author": b.author,
                    "createdAt": now, "updatedAt": now, "uploadedAt": now, "tags": [String](),
                ]
                let (reply, code) = try await jsonPost("/sync", ["books": [record], "configs": [Any](), "notes": [Any]()])
                guard code == 200 else {
                    let msg = String(data: reply.prefix(120), encoding: .utf8) ?? ""
                    throw ReadestError.message("The file uploaded, but Readest wouldn\u{2019}t add it to your library (\(code)). \(msg)")
                }
                uploadNotice = "\u{201C}\(b.title)\u{201D} is in your Readest library now."
                await loadLibrary()
            } catch { uploadNotice = error.localizedDescription }
        }
    }
}
