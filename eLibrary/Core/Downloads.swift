import SwiftUI

enum DownloadState: Equatable {
    case preparing
    case downloading(Double)
    case failed(String)
}

private final class FileFetcher: NSObject, URLSessionDownloadDelegate {
    var onProgress: ((Double) -> Void)?
    private var continuation: CheckedContinuation<(URL, HTTPURLResponse), Error>?
    private var session: URLSession?
    private var movedTo: URL?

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
        onProgress?(Double(totalBytesWritten) / Double(totalBytesExpectedToWrite))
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
    private var tasks: [String: Task<Void, Never>] = [:]

    func state(for b: ZBook) -> DownloadState? { states[b.id] }

    func start(_ b: ZBook, library: LibraryStore, account: Account, onDone: ((LocalBook) -> Void)? = nil) {
        guard tasks[b.id] == nil else { return }
        states[b.id] = .preparing
        tasks[b.id] = Task {
            defer { tasks[b.id] = nil }
            do {
                let api = ZAPI.shared
                let link = try await api.downloadURL(for: b)
                var req = URLRequest(url: link)
                req.setValue(ZAPI.userAgent, forHTTPHeaderField: "User-Agent")
                if link.scheme == "https", let c = api.cookie { req.setValue(c, forHTTPHeaderField: "Cookie") }
                let (file, http) = try await FileFetcher().fetch(req) { p in
                    Task { @MainActor in self.states[b.id] = .downloading(p) }
                }
                let type = (http.value(forHTTPHeaderField: "Content-Type") ?? "").lowercased()
                let size = (try? FileManager.default.attributesOfItem(atPath: file.path)[.size] as? Int) ?? 0
                if type.contains("text/html") || http.statusCode != 200 || size == 0 {
                    try? FileManager.default.removeItem(at: file)
                    throw http.statusCode == 200 && type.contains("text/html") ? APIError.limit : APIError.message("Download failed (\(http.statusCode)).")
                }
                states[b.id] = .downloading(1)
                guard let local = await library.add(from: file, meta: b, move: true) else { throw APIError.message("Couldn't save the file.") }
                states[b.id] = nil
                await account.refreshQuota()
                onDone?(local)
            } catch is CancellationError {
                states[b.id] = nil
            } catch {
                states[b.id] = .failed((error as? LocalizedError)?.errorDescription ?? error.localizedDescription)
            }
        }
    }

    func cancel(_ b: ZBook) {
        tasks[b.id]?.cancel()
        tasks[b.id] = nil
        states[b.id] = nil
    }

    func dismissError(_ b: ZBook) { if case .failed = states[b.id] { states[b.id] = nil } }
}
