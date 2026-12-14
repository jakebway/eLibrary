import UIKit
import ReadiumShared
import ReadiumStreamer

struct BookInfo { var title: String?; var author: String?; var cover: UIImage? }

enum ReadiumError: LocalizedError {
    case unsupported
    var errorDescription: String? { "This file type can't be opened in eLibrary yet. Search for the EPUB or PDF version." }
}

/// Opens EPUB and PDF files with the Readium toolkit.
@MainActor
final class ReadiumEnv {
    static let shared = ReadiumEnv()

    private let httpClient = DefaultHTTPClient()
    private lazy var assetRetriever = AssetRetriever(httpClient: httpClient)
    private lazy var opener = PublicationOpener(
        parser: DefaultPublicationParser(httpClient: httpClient, assetRetriever: assetRetriever, pdfFactory: DefaultPDFDocumentFactory())
    )

    func open(_ url: URL) async throws -> Publication {
        guard let file = FileURL(url: url) else { throw ReadiumError.unsupported }
        let asset = try await assetRetriever.retrieve(url: file).get()
        return try await opener.open(asset: asset, allowUserInteraction: false).get()
    }

    /// Title, author and cover straight from the file, used when importing.
    func inspect(_ url: URL) async -> BookInfo {
        guard let pub = try? await open(url) else { return BookInfo() }
        let author = pub.metadata.authors.map(\.name).joined(separator: ", ")
        let cover = try? await pub.cover().get()
        return BookInfo(title: pub.metadata.title, author: author.isEmpty ? nil : author, cover: cover)
    }
}
