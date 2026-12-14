import SwiftUI

struct BookDetailView: View {
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject var library: LibraryStore
    @State var book: ZBook
    let openBook: (LocalBook) -> Void
    let onNeedSignIn: () -> Void

    @State private var similar: [ZBook] = []
    @State private var expanded = false

    var body: some View {
        ScrollView {
            VStack(spacing: 22) {
                RemoteCover(book: book).frame(width: 170).padding(.top, 26)
                VStack(spacing: 6) {
                    Text(book.title).font(.title2.weight(.bold)).foregroundStyle(.white).multilineTextAlignment(.center)
                    Text(book.author).font(.headline).foregroundStyle(Theme.accent).multilineTextAlignment(.center)
                    if let s = book.series { Text(s).font(.subheadline).foregroundStyle(Theme.text2) }
                }
                facts
                GetButton(book: book, onRead: { local in dismiss(); openBook(local) }, onNeedSignIn: onNeedSignIn)
                if !SearchFilters.readable.contains(book.format ?? "") {
                    Label("This is a \(book.formatLabel) file. eLibrary reads EPUB and PDF, so you can download it and share it to another app.", systemImage: "info.circle")
                        .font(.footnote).foregroundStyle(Theme.text2)
                        .padding(14).background(Theme.card, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                }
                if let s = book.summary, !s.isEmpty { about(s) }
                if !similar.isEmpty { similarShelf }
            }
            .padding(.horizontal, 22)
            .padding(.bottom, 40)
        }
        .scrollIndicators(.hidden)
        .task {
            if let full = try? await ZAPI.shared.details(book) { book = full }
            similar = (try? await ZAPI.shared.similar(book)) ?? []
        }
    }

    private var facts: some View {
        let items: [(String, String)] = [
            ("Format", book.formatLabel), ("Size", book.sizeText ?? "—"), ("Year", book.year ?? "—"),
            ("Language", book.language ?? "—"), ("Pages", book.pages ?? "—"),
        ].filter { $0.1 != "—" }
        return ScrollView(.horizontal) {
            HStack(spacing: 10) {
                ForEach(items, id: \.0) { k, v in
                    VStack(spacing: 3) {
                        Text(v).font(.subheadline.weight(.bold)).foregroundStyle(.white).lineLimit(1)
                        Text(k).font(.caption2).foregroundStyle(Theme.text3)
                    }
                    .padding(.horizontal, 16).padding(.vertical, 10)
                    .background(Theme.card, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                }
            }
        }
        .scrollIndicators(.hidden)
    }

    private func about(_ text: String) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            SectionTitle(text: "About")
            Text(text).font(.callout).foregroundStyle(Color(white: 0.8)).lineLimit(expanded ? nil : 6)
            if text.count > 280 {
                Button(expanded ? "Less" : "More") { withAnimation(.snappy) { expanded.toggle() } }
                    .font(.callout.weight(.semibold)).foregroundStyle(Theme.accent)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var similarShelf: some View {
        VStack(alignment: .leading, spacing: 12) {
            SectionTitle(text: "Similar books")
            ScrollView(.horizontal) {
                LazyHStack(alignment: .top, spacing: 14) {
                    ForEach(similar) { b in
                        Button { book = b; expanded = false; similar = [] ; Task { similar = (try? await ZAPI.shared.similar(b)) ?? [] } } label: {
                            VStack(alignment: .leading, spacing: 6) {
                                RemoteCover(book: b).frame(width: 100)
                                Text(b.title).font(.caption.weight(.semibold)).foregroundStyle(.white).lineLimit(2).multilineTextAlignment(.leading)
                            }.frame(width: 100, alignment: .leading)
                        }.buttonStyle(.plain)
                    }
                }
            }
            .scrollIndicators(.hidden)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}
