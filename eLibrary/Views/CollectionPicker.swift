import SwiftUI

/// "Add or remove books" for one collection, like Kindle's: every book on the shelf with a tick, a search field to find
/// one quickly, and books already in the collection listed first. Each tap saves straight away.
struct CollectionPicker: View {
    @EnvironmentObject var library: LibraryStore
    @Environment(\.dismiss) private var dismiss
    let collectionID: String
    @State private var query = ""
    /// Who was in the collection when the list opened. Fixes the order, so rows don't jump about as you tick them.
    @State private var initial: Set<String> = []

    private var collection: BookCollection? { library.collections.first { $0.id == collectionID } }

    private var rows: [LocalBook] {
        let q = query.trimmingCharacters(in: .whitespaces)
        let all = library.books.filter { q.isEmpty || $0.title.localizedCaseInsensitiveContains(q) || $0.author.localizedCaseInsensitiveContains(q) }
        return all.sorted {
            let a = initial.contains($0.id), b = initial.contains($1.id)
            if a != b { return a }
            return $0.title.localizedStandardCompare($1.title) == .orderedAscending
        }
    }

    var body: some View {
        VStack(spacing: 14) {
            HStack(alignment: .firstTextBaseline) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(collection?.name ?? "Collection").font(.title2.weight(.bold)).foregroundStyle(.white).lineLimit(1)
                    let n = collection?.bookIDs.count ?? 0
                    Text("\(n) \(n == 1 ? "book" : "books")").font(.caption).foregroundStyle(Theme.text3)
                        .contentTransition(.numericText())
                }
                Spacer()
                Button("Done") { dismiss() }
                    .font(.headline).foregroundStyle(.black)
                    .padding(.horizontal, 18).frame(height: 36).background(Theme.accent, in: Capsule())
            }
            SearchField(prompt: "Search your library", text: $query)
            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(rows) { b in row(b) }
                }
            }
            .scrollIndicators(.hidden)
            .scrollDismissesKeyboard(.immediately)
        }
        .padding(.horizontal, 20).padding(.top, 20)
        .onAppear { initial = Set(collection?.bookIDs ?? []) }
    }

    private func row(_ b: LocalBook) -> some View {
        let inside = collection?.bookIDs.contains(b.id) == true
        return Button {
            UISelectionFeedbackGenerator().selectionChanged()
            withAnimation(.snappy(duration: 0.2)) { library.toggleInCollection(b.id, collectionID) }
        } label: {
            HStack(spacing: 14) {
                LocalCover(book: b).frame(width: 40)
                VStack(alignment: .leading, spacing: 3) {
                    Text(b.title).font(.subheadline.weight(.semibold)).foregroundStyle(.white).lineLimit(2).multilineTextAlignment(.leading)
                    if !b.author.isEmpty { Text(b.author).font(.caption).foregroundStyle(Theme.text3).lineLimit(1) }
                }
                Spacer(minLength: 8)
                Image(systemName: inside ? "checkmark.circle.fill" : "circle")
                    .font(.system(size: 24)).foregroundStyle(inside ? Theme.accent : Theme.text3)
                    .contentTransition(.symbolEffect(.replace))
            }
            .padding(.vertical, 8)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(inside ? .isSelected : [])
    }
}
