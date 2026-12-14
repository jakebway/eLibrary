import SwiftUI

struct LibraryView: View {
    var open: (LocalBook) -> Void
    @EnvironmentObject var app: AppState
    @EnvironmentObject var library: Library
    @State private var shelf: Shelf = .all
    @State private var sort: Sort = .recent
    @State private var query = ""
    @State private var confirmDelete: LocalBook?

    enum Shelf: String, CaseIterable { case all = "All", reading = "Reading", unread = "Unread", finished = "Finished" }
    enum Sort: String, CaseIterable { case recent = "Recently read", added = "Recently added", title = "Title", author = "Author" }

    private var shown: [LocalBook] {
        var list = library.books
        switch shelf {
        case .all: break
        case .reading: list = list.filter { $0.progress > 0 && !$0.finished }
        case .unread: list = list.filter { $0.progress == 0 && !$0.finished }
        case .finished: list = list.filter(\.finished)
        }
        let q = query.trimmingCharacters(in: .whitespaces)
        if !q.isEmpty { list = list.filter { $0.title.localizedCaseInsensitiveContains(q) || $0.author.localizedCaseInsensitiveContains(q) } }
        switch sort {
        case .recent: list.sort { ($0.lastOpened ?? $0.added) > ($1.lastOpened ?? $1.added) }
        case .added: list.sort { $0.added > $1.added }
        case .title: list.sort { $0.title.localizedCaseInsensitiveCompare($1.title) == .orderedAscending }
        case .author: list.sort { $0.author.localizedCaseInsensitiveCompare($1.author) == .orderedAscending }
        }
        return list
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                ScreenHeader(title: "Library", subtitle: library.books.isEmpty ? nil : "\(library.books.count) book\(library.books.count == 1 ? "" : "s")") {
                    Menu {
                        Picker("Sort", selection: $sort) { ForEach(Sort.allCases, id: \.self) { Text($0.rawValue) } }
                    } label: {
                        Image(systemName: "arrow.up.arrow.down").font(.system(size: 16, weight: .semibold))
                            .foregroundStyle(.white).frame(width: 44, height: 44).modifier(GlassCircle())
                    }
                    GlassIconButton("plus") { importFiles() }
                }

                if library.books.isEmpty {
                    empty
                } else {
                    if let current = library.continueReading.first, shelf == .all, query.isEmpty {
                        ContinueCard(book: current) { open(current) }
                            .padding(.horizontal, 20)
                    }
                    controls
                    grid
                }
            }
            .padding(.bottom, 40)
        }
        .scrollIndicators(.hidden)
        .background(Theme.bg)
        .confirmationDialog("Delete this book?", isPresented: Binding(get: { confirmDelete != nil }, set: { if !$0 { confirmDelete = nil } }),
                            titleVisibility: .visible, presenting: confirmDelete) { b in
            Button("Delete \u{201C}\(b.title)\u{201D}", role: .destructive) { withAnimation { library.remove(b) } }
        } message: { _ in Text("The file is removed from this iPhone.") }
    }

    private var controls: some View {
        VStack(spacing: 12) {
            if library.books.count > 6 {
                HStack(spacing: 8) {
                    Image(systemName: "magnifyingglass").foregroundStyle(Theme.text2)
                    TextField("Search your books", text: $query).textInputAutocapitalization(.never).autocorrectionDisabled()
                    if !query.isEmpty {
                        Button { query = "" } label: { Image(systemName: "xmark.circle.fill").foregroundStyle(Theme.text3) }
                    }
                }
                .padding(.horizontal, 16).frame(height: 44)
                .background(Theme.card, in: Capsule())
                .padding(.horizontal, 20)
            }
            ScrollView(.horizontal) {
                HStack(spacing: 8) {
                    ForEach(Shelf.allCases, id: \.self) { s in
                        Button { withAnimation(.snappy) { shelf = s } } label: { Chip(text: s.rawValue, on: shelf == s) }
                            .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 20)
            }
            .scrollIndicators(.hidden)
        }
    }

    private var grid: some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 104, maximum: 160), spacing: 16, alignment: .top)], spacing: 22) {
            ForEach(shown) { b in
                Button { open(b) } label: { BookTile(book: b) }
                    .buttonStyle(PressScale())
                    .contextMenu {
                        Button { open(b) } label: { Label(b.isReadable ? "Read" : "Open in…", systemImage: b.isReadable ? "book" : "square.and.arrow.up") }
                        if b.finished {
                            Button { library.update(b.id) { $0.finished = false } } label: { Label("Mark as unread", systemImage: "arrow.uturn.backward") }
                        } else {
                            Button { library.update(b.id) { $0.finished = true; $0.progress = 1 } } label: { Label("Mark as finished", systemImage: "checkmark.circle") }
                        }
                        Button { Share.file(b.fileURL) } label: { Label("Share file", systemImage: "square.and.arrow.up") }
                        Divider()
                        Button(role: .destructive) { confirmDelete = b } label: { Label("Delete", systemImage: "trash") }
                    }
            }
        }
        .padding(.horizontal, 20)
        .animation(.snappy, value: shown.map(\.id))
    }

    private var empty: some View {
        VStack(spacing: 18) {
            Image(systemName: "books.vertical")
                .font(.system(size: 54, weight: .light))
                .foregroundStyle(Theme.accent)
                .padding(.top, 60)
            Text("Your shelves are empty").font(.title2.weight(.semibold))
            Text("Find something in Discover, or add EPUB, PDF and TXT files from the Files app.")
                .font(.subheadline).foregroundStyle(Theme.text2).multilineTextAlignment(.center)
            VStack(spacing: 10) {
                Button { app.tab = .discover } label: { Label("Discover books", systemImage: "sparkle.magnifyingglass") }
                    .buttonStyle(PrimaryButtonStyle())
                Button { importFiles() } label: { Label("Add from Files", systemImage: "folder") }
                    .buttonStyle(SecondaryButtonStyle())
            }
            .padding(.top, 8)
        }
        .padding(.horizontal, 32)
        .frame(maxWidth: 460)
        .frame(maxWidth: .infinity)
    }

    private func importFiles() {
        FilePicker.present(types: FilePicker.bookTypes, multiple: true) { urls in
            Library.shared.importFiles(urls)
        }
    }
}

struct PressScale: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.96 : 1)
            .animation(.spring(duration: 0.25), value: configuration.isPressed)
    }
}

struct BookTile: View {
    var book: LocalBook
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            CoverView(title: book.title, author: book.author, local: book.hasCover ? book.coverURL : nil, remote: book.coverRemote)
                .overlay(alignment: .topTrailing) {
                    if !book.isReadable {
                        Text(book.format.uppercased()).font(.system(size: 9, weight: .bold)).padding(.horizontal, 6).padding(.vertical, 3)
                            .background(.black.opacity(0.7), in: Capsule()).padding(6)
                    }
                }
            Text(book.title).font(.footnote.weight(.semibold)).foregroundStyle(.white).lineLimit(2).multilineTextAlignment(.leading)
            HStack(spacing: 6) {
                if book.progress > 0 && !book.finished {
                    ProgressBar(value: book.progress).frame(maxWidth: 60)
                }
                Text(book.progress > 0 || book.finished ? book.percentText : book.author)
                    .font(.caption2).foregroundStyle(book.finished ? Theme.accent : Theme.text2).lineLimit(1)
            }
        }
    }
}

/// The big "pick up where you left off" card at the top of the library.
struct ContinueCard: View {
    var book: LocalBook
    var action: () -> Void
    var body: some View {
        Button(action: action) {
            HStack(spacing: 16) {
                CoverView(title: book.title, author: book.author, local: book.hasCover ? book.coverURL : nil, remote: book.coverRemote, radius: 8)
                    .frame(width: 78)
                VStack(alignment: .leading, spacing: 6) {
                    Text("CONTINUE READING").font(.caption2.weight(.bold)).kerning(1.2).foregroundStyle(Theme.accent)
                    Text(book.title).font(.system(.headline, design: .serif)).foregroundStyle(.white).lineLimit(2).multilineTextAlignment(.leading)
                    Text(book.author).font(.caption).foregroundStyle(Theme.text2).lineLimit(1)
                    Spacer(minLength: 2)
                    HStack(spacing: 8) {
                        ProgressBar(value: book.progress)
                        Text(book.percentText).font(.caption.monospacedDigit()).foregroundStyle(Theme.text2)
                    }
                }
                Image(systemName: "play.fill").font(.system(size: 15, weight: .bold)).foregroundStyle(.black)
                    .frame(width: 40, height: 40).background(Theme.accent, in: Circle())
            }
            .padding(14)
            .frame(height: 145)
            .background(
                LinearGradient(colors: [Theme.cardHi, Theme.card], startPoint: .topLeading, endPoint: .bottomTrailing),
                in: RoundedRectangle(cornerRadius: 24, style: .continuous)
            )
            .overlay(RoundedRectangle(cornerRadius: 24, style: .continuous).stroke(Color.white.opacity(0.06)))
        }
        .buttonStyle(PressScale())
    }
}
