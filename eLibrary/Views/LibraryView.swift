import SwiftUI
import UniformTypeIdentifiers

struct LibraryView: View {
    @EnvironmentObject var library: LibraryStore
    let openBook: (LocalBook) -> Void
    let goDiscover: () -> Void

    enum Filter: String, CaseIterable { case all = "All", reading = "Reading", finished = "Finished" }
    @State private var filter: Filter = .all
    @State private var toDelete: LocalBook?
    @State private var shareItem: URL?
    @State private var notReadable: LocalBook?

    private var shown: [LocalBook] {
        switch filter {
        case .all: return library.books
        case .reading: return library.books.filter(\.started)
        case .finished: return library.books.filter(\.finished)
        }
    }

    /// Books you're partway through, most recently opened first.
    private var recent: [LocalBook] {
        library.books.filter { $0.started && !$0.finished && $0.readable }
            .sorted { ($0.lastOpened ?? .distantPast) > ($1.lastOpened ?? .distantPast) }
            .prefix(6).map { $0 }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                PageHeader(title: "Library") {
                    Menu {
                        Button { addFromFiles() } label: { Label("Add from Files", systemImage: "folder") }
                        Button { goDiscover() } label: { Label("Find books online", systemImage: "magnifyingglass") }
                    } label: {
                        Image(systemName: "plus").font(.system(size: 17, weight: .bold)).foregroundStyle(.white)
                            .frame(width: 38, height: 38).glass(Circle(), interactive: true)
                    }
                    if library.importing > 0 { ProgressView().tint(Theme.accent) }
                }

                if library.books.isEmpty {
                    emptyState
                } else {
                    if !recent.isEmpty, filter == .all { continueShelf }
                    chips
                    grid
                }
            }
            .padding(.horizontal, 20)
            .padding(.top, 8)
            .padding(.bottom, 90)
        }
        .scrollIndicators(.hidden)
        .confirmationDialog("Delete this book?", isPresented: Binding(get: { toDelete != nil }, set: { if !$0 { toDelete = nil } }), titleVisibility: .visible) {
            Button("Delete from device", role: .destructive) { if let b = toDelete { library.delete(b) }; toDelete = nil }
        } message: { Text(toDelete?.title ?? "") }
        .alert("Can't open this format", isPresented: Binding(get: { notReadable != nil }, set: { if !$0 { notReadable = nil } })) {
            Button("OK", role: .cancel) {}
        } message: { Text("eLibrary reads EPUB and PDF. Search for the EPUB version of this book, or share the file to another reader.") }
        .sheet(item: $shareItem) { url in ShareSheet(url: url) }
    }

    private func addFromFiles() {
        FilePicker.present(types: [.epub, .pdf], multiple: true) { urls in
            Task { await library.importFiles(urls) }
        }
    }

    private func tap(_ b: LocalBook) { b.readable ? openBook(b) : (notReadable = b) }

    private var emptyState: some View {
        VStack(spacing: 22) {
            Spacer(minLength: 60)
            EmptyState(icon: "books.vertical", title: "Your shelf is empty",
                       message: "Add EPUB or PDF files, or search Z-Library and download books straight to this shelf.")
            VStack(spacing: 10) {
                Button("Find books online", action: goDiscover).buttonStyle(PrimaryButtonStyle())
                Button("Add from Files", action: addFromFiles).buttonStyle(SecondaryButtonStyle())
            }
            .frame(maxWidth: 340)
        }
        .frame(maxWidth: .infinity)
    }

    private var continueShelf: some View {
        VStack(alignment: .leading, spacing: 12) {
            SectionTitle(text: "Continue reading")
            ScrollView(.horizontal) {
                HStack(spacing: 12) {
                    ForEach(recent) { b in
                        continueCard(b)
                            .containerRelativeFrame(.horizontal) { w, _ in recent.count == 1 ? w : w * 0.86 }
                    }
                }
                .scrollTargetLayout()
            }
            .scrollIndicators(.hidden)
            .scrollTargetBehavior(.viewAligned)
        }
    }

    private func continueCard(_ b: LocalBook) -> some View {
        Button { tap(b) } label: {
            HStack(spacing: 16) {
                LocalCover(book: b).frame(width: 84)
                VStack(alignment: .leading, spacing: 6) {
                    Text(b.title).font(.headline).foregroundStyle(.white).lineLimit(2).multilineTextAlignment(.leading)
                    if !b.author.isEmpty { Text(b.author).font(.subheadline).foregroundStyle(Theme.text2).lineLimit(1) }
                    Spacer(minLength: 4)
                    ProgressView(value: b.progress).tint(Theme.accent)
                    Text("\(Int(b.progress * 100))% read").font(.caption).foregroundStyle(Theme.text3)
                }
                Spacer(minLength: 0)
            }
            .padding(14)
            .frame(maxWidth: .infinity, minHeight: 140, alignment: .leading)
            .background(Theme.card, in: RoundedRectangle(cornerRadius: 24, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 24, style: .continuous).stroke(Theme.line, lineWidth: 0.5))
        }
        .buttonStyle(.plain)
    }

    private var chips: some View {
        HStack(spacing: 8) {
            ForEach(Filter.allCases, id: \.self) { f in
                Button { withAnimation(.snappy) { filter = f } } label: { Chip(text: f.rawValue, selected: filter == f) }.buttonStyle(.plain)
            }
        }
    }

    private var grid: some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 108, maximum: 170), spacing: 16, alignment: .top)], spacing: 22) {
            ForEach(shown) { b in
                Button { tap(b) } label: {
                    VStack(alignment: .leading, spacing: 8) {
                        LocalCover(book: b)
                            .overlay(alignment: .bottom) {
                                if b.started { ProgressView(value: b.progress).tint(Theme.accent).padding(8) }
                            }
                            .overlay(alignment: .topTrailing) {
                                if b.finished { Image(systemName: "checkmark.circle.fill").foregroundStyle(Theme.accent).padding(6).shadow(radius: 3) }
                                else if !b.readable { Text(b.format.uppercased()).font(.system(size: 9, weight: .heavy)).padding(.horizontal, 5).padding(.vertical, 2).background(.black.opacity(0.7), in: Capsule()).padding(6) }
                            }
                        Text(b.title).font(.footnote.weight(.semibold)).foregroundStyle(.white).lineLimit(2).multilineTextAlignment(.leading)
                        if !b.author.isEmpty { Text(b.author).font(.caption).foregroundStyle(Theme.text3).lineLimit(1) }
                    }
                }
                .buttonStyle(.plain)
                .contextMenu {
                    Button { tap(b) } label: { Label("Open", systemImage: "book") }
                    Button { library.setFinished(b.id, !b.finished) } label: {
                        Label(b.finished ? "Mark as unread" : "Mark as finished", systemImage: b.finished ? "arrow.uturn.backward" : "checkmark.circle")
                    }
                    Button { shareItem = library.fileURL(for: b) } label: { Label("Share file", systemImage: "square.and.arrow.up") }
                    Divider()
                    Button(role: .destructive) { toDelete = b } label: { Label("Delete", systemImage: "trash") }
                }
            }
        }
    }
}

extension URL: @retroactive Identifiable { public var id: String { absoluteString } }

struct ShareSheet: UIViewControllerRepresentable {
    let url: URL
    func makeUIViewController(context: Context) -> UIActivityViewController { UIActivityViewController(activityItems: [url], applicationActivities: nil) }
    func updateUIViewController(_ vc: UIActivityViewController, context: Context) {}
}
