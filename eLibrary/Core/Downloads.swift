import SwiftUI

enum DownloadState: Equatable {
    case preparing
    case downloading(Double)
    case converting(String)        // target format
    case failed(String)
}

private final class FileFetcher: NSObject, URLSessionDownloadDelegate {
    var onProgress: ((Double) -> Void)?
    private var continuation: CheckedContinuation<(URL, HTTPURLResponse), Error>?
    private var session: URLSession?
    private var movedTo: URL?
    private var lastSent = -1.0

    func fetch(_ req: URLRequest, onProgress: @escaping (Double) -> Void) async throws -> (URL, HTTPURLResponse) {
        self.onProgress = onProgress
        let cfg = URLSessionConfiguration.default
        cfg.httpShouldSetCookies = false
        cfg.httpCookieStorage = nil
        cfg.timeoutIntervalForRequest = 60
        let s = URLSession(configuration: cfg, delegate: self, delegateQueue: nil)
        session = s
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (c: CheckedContinuation<(URL, HTTPURLResponse), Error>) in
                continuation = c
                s.downloadTask(with: req).resume()
            }
        } onCancel: { [weak s] in s?.invalidateAndCancel() }
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64,
                    totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        guard totalBytesExpectedToWrite > 0 else { return }
        let p = Double(totalBytesWritten) / Double(totalBytesExpectedToWrite)
        guard p - lastSent >= 0.01 || p >= 1 else { return }
        lastSent = p
        onProgress?(p)
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        // The system deletes `location` when this returns, so keep our own copy.
        let keep = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try? FileManager.default.moveItem(at: location, to: keep)
        movedTo = keep
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        session.finishTasksAndInvalidate()
        guard let c = continuation else { return }
        continuation = nil
        if let error { c.resume(throwing: error); return }
        guard let http = task.response as? HTTPURLResponse, let file = movedTo else { c.resume(throwing: APIError.badResponse); return }
        c.resume(returning: (file, http))
    }
}

/// Downloads books from Z-Library into the library, with live progress per book.
@MainActor
final class Downloads: ObservableObject {
    @Published private(set) var states: [String: DownloadState] = [:]
    /// The books being downloaded (id → book), for the downloads list.
    @Published private(set) var books: [String: ZBook] = [:]
    /// Downloads still running (failed ones wait on their own Retry button).
    var active: [ZBook] {
        states.compactMap { id, s in if case .failed = s { return nil }; return books[id] }.sorted { $0.title < $1.title }
    }
    /// 0...1 across everything downloading, or nil while none report progress yet.
    var overallProgress: Double? {
        let p = states.values.compactMap { s -> Double? in if case .downloading(let v) = s { return v }; return nil }
        return p.isEmpty ? nil : p.reduce(0, +) / Double(p.count)
    }
    private var tasks: [String: Task<Void, Never>] = [:]

    func state(for b: ZBook) -> DownloadState? { states[b.id] }

    /// Downloads `b`; with `convertTo`, converts it on the phone before it goes on the shelf.
    func start(_ b: ZBook, library: LibraryStore, account: Account, convertTo: String? = nil, onDone: ((LocalBook) -> Void)? = nil) {
        guard tasks[b.id] == nil else { return }
        books[b.id] = b
        states[b.id] = .preparing
        tasks[b.id] = Task {
            defer { if !Task.isCancelled { tasks[b.id] = nil; if states[b.id] == nil { books[b.id] = nil } } }     // cancelled: the slot may belong to a new download
            do {
                var (file, ext) = try await fetch(b)
                var meta = b
                if let to = convertTo?.lowercased(), to != ext {
                    states[b.id] = .converting(to)
                    let converted = try await Converter.convert(file, from: ext, to: to, title: b.title, author: b.author)
                    try? FileManager.default.removeItem(at: file)
                    file = converted
                    ext = to
                }
                meta.format = ext
                guard let local = await library.add(from: file, meta: meta, move: true) else { throw APIError.message("Couldn't save the file.") }
                states[b.id] = nil
                await account.refreshQuota()
                onDone?(local)
            } catch {
                if Task.isCancelled { return }          // `cancel` has already cleared it
                states[b.id] = .failed((error as? LocalizedError)?.errorDescription ?? error.localizedDescription)
            }
        }
    }

    /// Gets the file. A network failure moves to another server and tries once more, so a dead mirror never sticks.
    private func fetch(_ b: ZBook) async throws -> (URL, String) {
        let api = ZAPI.shared
        var attempt = 0
        while true {
            do {
                let link = try await api.downloadURL(for: b)
                var req = URLRequest(url: link)
                req.setValue(ZAPI.userAgent, forHTTPHeaderField: "User-Agent")
                if link.scheme == "https", let c = api.cookie { req.setValue(c, forHTTPHeaderField: "Cookie") }
                let (file, http) = try await FileFetcher().fetch(req) { p in
                    Task { @MainActor in
                        // A late report must not bring back a download that was cancelled or has moved on.
                        switch self.states[b.id] { case .preparing?, .downloading?: self.states[b.id] = .downloading(p); default: break }
                    }
                }
                let type = (http.value(forHTTPHeaderField: "Content-Type") ?? "").lowercased()
                let size = (try? FileManager.default.attributesOfItem(atPath: file.path)[.size] as? Int) ?? 0
                if type.contains("text/html") || http.statusCode != 200 || size == 0 {
                    try? FileManager.default.removeItem(at: file)
                    throw http.statusCode == 200 && type.contains("text/html") ? APIError.limit : APIError.message("Download failed (\(http.statusCode)).")
                }
                states[b.id] = .downloading(1)
                return (file, (b.format ?? "epub").lowercased())
            } catch let e as URLError where attempt == 0 && e.code != .cancelled {
                attempt += 1
                states[b.id] = .preparing
                try await api.failOver()
            }
        }
    }

    func cancel(_ b: ZBook) {
        tasks[b.id]?.cancel()
        tasks[b.id] = nil
        states[b.id] = nil
        books[b.id] = nil
    }

    func dismissError(_ b: ZBook) { if case .failed = states[b.id] { states[b.id] = nil; books[b.id] = nil } }
}
