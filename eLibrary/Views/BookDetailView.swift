import SwiftUI

struct BookDetailView: View {
    @State var book: ZBook
    var open: (LocalBook) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var similar: [ZBook] = []
    @State private var expanded = false
    @State private var saved = false
    @State private var history: [ZBook] = []

    var body: some View {
        ScrollView {
            VStack(spacing: 22) {
                hero
                DownloadButton(book: book, compact: false, open: openFromSheet)
                    .padding(.horizontal, 24)
                facts
                if let s = book.summary, !s.isEmpty { about(s) }
                if !similar.isEmpty {
                    ShelfRow(title: "More like this", books: similar) { b in
                        history.append(book)
                        withAnimation(.snappy) { book = b; similar = []; expanded = false; saved = false }
                    }
                }
            }
            .padding(.bottom, 40)
        }
        .scrollIndicators(.hidden)
        .background(alignment: .top) { backdrop }
        .background(Theme.bg)
        .overlay(alignment: .topLeading) {
            if !history.isEmpty {
                GlassIconButton("chevron.left", size: 40) {
                    withAnimation(.snappy) { book = history.removeLast(); similar = [] }
                }
                .padding(16)
            }
        }
        .task(id: book.id) { await load() }
    }

    private func openFromSheet(_ b: LocalBook) {
        dismiss()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) { open(b) }
    }

    private func load() async {
        let start = book
        if let full = try? await ZLibClient.shared.details(start), book.id == start.id {
            var merged = full
            if merged.cover == nil { merged.cover = start.cover }
            book = merged
        }
        if let s = try? await ZLibClient.shared.similar(start), book.id == start.id {
            similar = s.filter { $0.id != start.id }
        }
    }

    private var backdrop: some View {
        AsyncImage(url: book.cover) { phase in
            if case .success(let img) = phase { img.resizable().scaledToFill() } else { Color.clear }
        }
        .frame(height: 420)
        .blur(radius: 50)
        .opacity(0.55)
        .overlay(LinearGradient(colors: [.clear, Theme.bg], startPoint: .center, endPoint: .bottom))
        .clipped()
        .ignoresSafeArea()
    }

    private var hero: some View {
        VStack(spacing: 14) {
            CoverView(title: book.title, author: book.author, remote: book.cover, radius: 12)
                .frame(width: 170)
                .padding(.top, 36)
                .id(book.id)
                .transition(.scale(scale: 0.9).combined(with: .opacity))
            Text(book.title)
                .font(.system(.title2, design: .serif).weight(.bold))
                .multilineTextAlignment(.center)
                .foregroundStyle(.white)
                .padding(.horizontal, 28)
            Text(book.author).font(.subheadline).foregroundStyle(Theme.text2).multilineTextAlignment(.center).padding(.horizontal, 28)
            HStack(spacing: 10) {
                Button {
                    saved.toggle()
                    let b = book, on = saved
                    UIImpactFeedbackGenerator(style: .light).impactOccurred()
                    Task { try? await ZLibClient.shared.setSaved(b, on) }
                } label: {
                    Label(saved ? "Saved" : "Save", systemImage: saved ? "heart.fill" : "heart")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(saved ? Theme.accent : .white)
                        .padding(.horizontal, 16).frame(height: 38)
                        .modifier(GlassCapsule())
                }
                .buttonStyle(.plain)
                if let r = book.rating {
                    Label(r, systemImage: "flame.fill").font(.subheadline.weight(.semibold)).foregroundStyle(.white)
                        .padding(.horizontal, 16).frame(height: 38).modifier(GlassCapsule())
                }
            }
        }
    }

    private var facts: some View {
        let items: [(String, String?)] = [
            ("Format", book.formatLabel), ("Size", book.sizeText), ("Year", book.year), ("Pages", book.pages),
            ("Language", book.language), ("Publisher", book.publisher), ("Series", book.series), ("ISBN", book.isbn),
        ]
        let shown: [(String, String)] = items.compactMap { pair in pair.1.map { (pair.0, $0) } }.filter { !$0.1.isEmpty }
        return LazyVGrid(columns: [GridItem(.flexible(), alignment: .topLeading), GridItem(.flexible(), alignment: .topLeading)], spacing: 14) {
            ForEach(shown, id: \.0) { pair in
                VStack(alignment: .leading, spacing: 3) {
                    Text(pair.0.uppercased()).font(.caption2.weight(.bold)).kerning(0.8).foregroundStyle(Theme.text3)
                    Text(pair.1).font(.subheadline).foregroundStyle(.white).lineLimit(2)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .padding(18)
        .background(Theme.card, in: RoundedRectangle(cornerRadius: 22, style: .continuous))
        .padding(.horizontal, 20)
    }

    private func about(_ s: String) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("About this book").font(.system(.headline, design: .serif))
            Text(s).font(.subheadline).foregroundStyle(Color(white: 0.82)).lineSpacing(3)
                .lineLimit(expanded ? nil : 6)
            if s.count > 320 {
                Button(expanded ? "Less" : "More") { withAnimation(.snappy) { expanded.toggle() } }
                    .font(.subheadline.weight(.semibold)).foregroundStyle(Theme.accent)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 24)
    }
}
