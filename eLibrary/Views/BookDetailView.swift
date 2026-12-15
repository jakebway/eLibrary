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
                if let f = book.format, !SearchFilters.readable.contains(f) {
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
            similar = BookInfoCache.shared.cachedSimilar(book)
            async let sim = BookInfoCache.shared.similar(for: book)
            book = await BookInfoCache.shared.details(for: book)
            similar = await sim
        }
    }

    private var facts: some View {
        let items: [(String, String)] = [
            ("Format", book.format == nil ? "—" : book.formatLabel), ("Size", book.sizeText ?? "—"), ("Year", book.year ?? "—"),
            ("Language", book.language ?? "—"), ("Pages", book.pages ?? "—"),
        ].filter { $0.1 != "—" }
        // Nothing known yet: show quiet placeholders instead of a "?" while the details arrive.
        if items.isEmpty {
            return AnyView(HStack(spacing: 10) {
                ForEach(0..<3, id: \.self) { _ in
                    RoundedRectangle(cornerRadius: 16, style: .continuous).fill(Theme.card).frame(width: 84, height: 54)
                }
            }.frame(maxWidth: .infinity, alignment: .center).redacted(reason: .placeholder))
        }
        return AnyView(ScrollView(.horizontal) {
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
        .scrollIndicators(.hidden))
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
                        Button { book = BookInfoCache.shared.best(b); expanded = false; similar = BookInfoCache.shared.cachedSimilar(b); Task { async let sim = BookInfoCache.shared.similar(for: b); book = await BookInfoCache.shared.details(for: b); similar = await sim } } label: {
                            VStack(alignment: .leading, spacing: 6) {
                                RemoteCover(book: b).frame(width: 100).onAppear { BookInfoCache.shared.prefetch([b]) }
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
