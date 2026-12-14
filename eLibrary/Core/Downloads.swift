import Foundation
import ReadiumShared
import ReadiumStreamer
import SwiftUI

/// Opens book files with the Readium toolkit.
final class ReadiumService {
    static let shared = ReadiumService()
    private let httpClient = DefaultHTTPClient()
    private lazy var assetRetriever = AssetRetriever(httpClient: httpClient)
    private lazy var opener = PublicationOpener(
        parser: DefaultPublicationParser(httpClient: httpClient, assetRetriever: assetRetriever, pdfFactory: DefaultPDFDocumentFactory())
    )

    struct OpenError: LocalizedError { var errorDescription: String? }

    func open(_ url: URL) async throws -> Publication {
        guard let file = FileURL(url: url) else { throw OpenError(errorDescription: "This file can't be found.") }
        let asset: Asset
        switch await assetRetriever.retrieve(url: file) {
        case .success(let a): asset = a
        case .failure: throw OpenError(errorDescription: "This file type isn't supported by the reader.")
        }
        switch await opener.open(asset: asset, allowUserInteraction: false) {
        case .success(let p): return p
        case .failure: throw OpenError(errorDescription: "This book couldn't be opened. The file may be damaged or protected.")
        }
    }
}

/// Downloads Z-Library books into the library, with live progress.
@MainActor
final class DownloadCenter: ObservableObject {
    static let shared = DownloadCenter()

    @Published var progress: [String: Double] = [:]   // Z-Library id -> 0...1
    @Published var lastError: String?
    @Published var justFinished: LocalBook?

    private let session: URLSession = {
        let c = URLSessionConfiguration.default
        c.httpShouldSetCookies = false
        c.timeoutIntervalForRequest = 60
        c.timeoutIntervalForResource = 60 * 30
        c.httpMaximumConnectionsPerHost = 6
        return URLSession(configuration: c)
    }()
    private var observers: [String: NSKeyValueObservation] = [:]

    func isDownloading(_ b: ZBook) -> Bool { progress[b.id] != nil }

    func download(_ b: ZBook) {
        guard progress[b.id] == nil else { return }
        progress[b.id] = 0
        Task {
            do {
                let link = try await ZLibClient.shared.downloadLink(b)
                let file = try await fetch(link, for: b)
                let entry = Library.shared.addDownloaded(file: file, from: b)
                UINotificationFeedbackGenerator().notificationOccurred(.success)
                justFinished = entry
            } catch {
                lastError = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
                UINotificationFeedbackGenerator().notificationOccurred(.error)
            }
            progress[b.id] = nil
            observers[b.id] = nil
        }
    }

    private func fetch(_ link: URL, for b: ZBook) async throws -> URL {
        var req = URLRequest(url: link)
        req.setValue(ZLibClient.userAgent, forHTTPHeaderField: "User-Agent")
        if let s = ZLibClient.shared.session { req.setValue("remix_userid=\(s.id); remix_userkey=\(s.key)", forHTTPHeaderField: "Cookie") }
        if let base = ZLibClient.shared.baseURL { req.setValue(base + "/", forHTTPHeaderField: "Referer") }

        let ext = (b.format ?? "").isEmpty ? "" : "." + (b.format ?? "")
        let title = String("\(b.title) - \(b.author)".prefix(120))
        let dest = Library.shared.uniqueURL(for: title + ext)

        return try await withCheckedThrowingContinuation { (cont: CheckedContinuation<URL, Error>) in
            let task = session.downloadTask(with: req) { tmp, resp, err in
                if let err { cont.resume(throwing: ZLibError.network(ZLibClient.friendly(err))); return }
                guard let tmp, let http = resp as? HTTPURLResponse else { cont.resume(throwing: ZLibError.network("The download stopped.")); return }
                let type = (http.value(forHTTPHeaderField: "Content-Type") ?? "").lowercased()
                if type.contains("text/html") { cont.resume(throwing: ZLibError.limitReached); return }
                guard http.statusCode == 200 else { cont.resume(throwing: ZLibError.server("Download failed (error \(http.statusCode)).")); return }
                let size = (try? FileManager.default.attributesOfItem(atPath: tmp.path)[.size] as? Int) ?? 0
                guard size > 0 else { cont.resume(throwing: ZLibError.server("The server sent an empty file.")); return }
                var target = dest
                if ext.isEmpty, let suggested = http.suggestedFilename, !(suggested as NSString).pathExtension.isEmpty {
                    target = dest.appendingPathExtension((suggested as NSString).pathExtension.lowercased())
                }
                do {
                    try FileManager.default.moveItem(at: tmp, to: target)
                    cont.resume(returning: target)
                } catch { cont.resume(throwing: error) }
            }
            observers[b.id] = task.progress.observe(\.fractionCompleted) { [weak self] p, _ in
                let f = p.fractionCompleted
                Task { @MainActor in if self?.progress[b.id] != nil { self?.progress[b.id] = f } }
            }
            task.resume()
        }
    }
}
