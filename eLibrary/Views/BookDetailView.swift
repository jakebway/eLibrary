import SwiftUI

struct BookDetailView: View {
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject var library: LibraryStore
    @State var book: ZBook
    let openBook: (LocalBook) -> Void
    let onNeedSignIn: () -> Void
    /// Tapping an author closes this page and searches for their books.
    var onAuthor: (String) -> Void = { _ in }

    @State private var similar: [ZBook] = []
    @State private var expanded = false
    /// The same book in other formats on Z-Library, and which format you picked.
    @State private var editions: [ZBook] = []
    @State private var choice: FormatChoice = .original

    enum FormatChoice: Hashable { case original, edition(ZBook), convert(String) }

    /// What Get downloads: the picked edition, or this book.
    private var downloadBook: ZBook { if case .edition(let e) = choice { return e }; return book }
    private var convertTo: String? { if case .convert(let f) = choice { return f }; return nil }
    private var chosenFormat: String {
        switch choice {
        case .original: return book.format == nil ? "—" : book.formatLabel
        case .edition(let e): return e.formatLabel
        case .convert(let f): return f.uppercased()
        }
    }
    /// Formats we can make on the phone that Z-Library doesn't already have as a file of their own.
    private var convertTargets: [String] {
        let have = Set(editions.compactMap(\.format) + [book.format ?? ""])
        return Converter.targets(from: book.format ?? "").filter { !have.contains($0) }
    }

    var body: some View {
        ScrollView {
            VStack(spacing: 22) {
                RemoteCover(book: book).frame(width: 170).padding(.top, 64)
                VStack(spacing: 6) {
                    Text(book.title).font(.title2.weight(.bold)).foregroundStyle(.white).multilineTextAlignment(.center)
                    authorLine
                    if let s = book.series { Text(s).font(.subheadline).foregroundStyle(Theme.text2) }
                }
                facts
                GetButton(book: downloadBook, convertTo: convertTo, onRead: { local in dismiss(); openBook(local) }, onNeedSignIn: onNeedSignIn)
                if let to = convertTo {
                    Text("Downloads the \(book.formatLabel), then converts it to \(to.uppercased()) on your iPhone.")
                        .font(.footnote).foregroundStyle(Theme.text3).multilineTextAlignment(.center)
                }
                if choice == .original, let f = book.format, !SearchFilters.readable.contains(f), !LocalBook.comicFormats.contains(f) {
                    Label(editions.contains(where: { $0.format == "epub" }) || Converter.targets(from: f).contains("epub")
                          ? "This is a \(book.formatLabel) file. Tap Format above to get it as EPUB."
                          : "This is a \(book.formatLabel) file. eLibrary reads EPUB, PDF and comics, so you can download it and share it to another app.",
                          systemImage: "info.circle")
                        .font(.footnote).foregroundStyle(Theme.text2)
                        .padding(14).background(Theme.card, in: RoundedRectangle(cornerRadius: Theme.tileRadius, style: .continuous))
                }
                if let s = book.summary, !s.isEmpty { about(s) }
                if !similar.isEmpty { similarShelf }
            }
            .padding(.horizontal, 22)
            .padding(.bottom, 40)
        }
        .scrollIndicators(.hidden)
        .background(Theme.bg.ignoresSafeArea())
        .overlay(alignment: .topLeading) {
            GlassIconButton(icon: "xmark") { dismiss() }
                .accessibilityLabel("Close")
                .padding(.leading, 16).padding(.top, 8)
        }
        .task(id: book.id) {
            choice = .original
            editions = (try? await ZAPI.shared.otherFormats(book))?.filter { $0.id != book.id && $0.format != nil && $0.format != book.format } ?? []
        }
        .task {
            similar = BookInfoCache.shared.cachedSimilar(book)
            async let sim = BookInfoCache.shared.similar(for: book)
            book = await BookInfoCache.shared.details(for: book)
            similar = await sim
        }
    }

    /// Z-Library lists several authors in one string ("A; B", "A, B", "A & B"). One name taps straight through;
    /// several open a small menu to pick whose books to see.
    private var authorNames: [String] {
        book.author.split(whereSeparator: { ";,&".contains($0) })
            .map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    }

    @ViewBuilder private var authorLine: some View {
        let names = authorNames
        if names.count > 1 {
            Menu {
                ForEach(names, id: \.self) { n in Button(n) { dismiss(); onAuthor(n) } }
            } label: { authorLabel }
        } else if let n = names.first {
            Button { dismiss(); onAuthor(n) } label: { authorLabel }.buttonStyle(.plain)
        }
    }

    private var authorLabel: some View {
        HStack(spacing: 4) {
            Text(book.author).font(.headline).multilineTextAlignment(.center)
            Image(systemName: "chevron.right").font(.system(size: 11, weight: .bold))
        }
        .foregroundStyle(Theme.accent)
        .contentShape(Rectangle())
        .accessibilityHint("Shows more books by this author")
    }

    private var facts: some View {
        let items: [(String, String)] = [
            ("Size", (choice == .original ? book.sizeText : downloadBook.sizeText) ?? "—"), ("Year", book.year ?? "—"),
            ("Language", book.language ?? "—"), ("Pages", book.pages ?? "—"),
        ].filter { $0.1 != "—" }
        // Nothing known yet: show quiet placeholders instead of a "?" while the details arrive.
        if items.isEmpty && book.format == nil {
            return AnyView(HStack(spacing: 10) {
                ForEach(0..<3, id: \.self) { _ in
                    RoundedRectangle(cornerRadius: Theme.tileRadius, style: .continuous).fill(Theme.card).frame(width: 84, height: 54)
                }
            }.frame(maxWidth: .infinity, alignment: .center).redacted(reason: .placeholder))
        }
        return AnyView(ScrollView(.horizontal) {
            HStack(spacing: 10) {
                if book.format != nil { formatChip }
                ForEach(items, id: \.0) { k, v in
                    VStack(spacing: 3) {
                        Text(v).font(.subheadline.weight(.bold)).foregroundStyle(.white).lineLimit(1)
                        Text(k).font(.caption2).foregroundStyle(Theme.text3)
                    }
                    .padding(.horizontal, 16).padding(.vertical, 10)
                    .background(Theme.card, in: RoundedRectangle(cornerRadius: Theme.tileRadius, style: .continuous))
                }
            }
        }
        .scrollIndicators(.hidden))
    }

    /// Tap to pick a format: the book's own, another edition Z-Library has, or one made on the phone.
    private var formatChip: some View {
        Menu {
            Section("Download as") {
                pick(.original, "\(book.formatLabel) · original")
                ForEach(editions) { e in pick(.edition(e), [e.formatLabel, e.sizeText].compactMap { $0 }.joined(separator: " · ")) }
            }
            if !convertTargets.isEmpty {
                Section("Convert on this iPhone") {
                    ForEach(convertTargets, id: \.self) { f in pick(.convert(f), f.uppercased()) }
                }
            }
        } label: {
            VStack(spacing: 3) {
                HStack(spacing: 4) {
                    Text(chosenFormat).font(.subheadline.weight(.bold)).foregroundStyle(choice == .original ? .white : Theme.accent).lineLimit(1)
                    Image(systemName: "chevron.up.chevron.down").font(.system(size: 9, weight: .bold)).foregroundStyle(Theme.text3)
                }
                Text("Format").font(.caption2).foregroundStyle(Theme.text3)
            }
            .padding(.horizontal, 16).padding(.vertical, 10)
            .background(Theme.card, in: RoundedRectangle(cornerRadius: Theme.tileRadius, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: Theme.tileRadius, style: .continuous).stroke(choice == .original ? Color.clear : Theme.accent.opacity(0.6), lineWidth: 1))
        }
        .accessibilityLabel("Format \(chosenFormat)")
    }

    @ViewBuilder private func pick(_ c: FormatChoice, _ text: String) -> some View {
        Button { withAnimation(.snappy) { choice = c } } label: {
            if choice == c { Label(text, systemImage: "checkmark") } else { Text(text) }
        }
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
