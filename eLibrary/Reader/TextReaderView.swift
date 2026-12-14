import SwiftUI

/// Plain-text books: split into paragraphs and shown in a smooth scrolling column that remembers its place.
struct TextReaderView: View {
    let book: LocalBook
    let prefs: ReaderPrefs
    var onTap: () -> Void
    @Binding var progress: Double
    @State private var paragraphs: [String] = []
    @State private var position: Int?

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 14 * prefs.fontSize) {
                ForEach(paragraphs.indices, id: \.self) { i in
                    Text(paragraphs[i])
                        .font(prefs.font.map { Font.custom($0, size: 18 * prefs.fontSize) } ?? .system(size: 18 * prefs.fontSize, design: .serif))
                        .lineSpacing(6 * prefs.fontSize * (prefs.lineHeight - 1))
                        .foregroundStyle(Color(hex: prefs.look.fg))
                        .multilineTextAlignment(.leading)
                        .frame(maxWidth: 680, alignment: .leading)
                        .id(i)
                }
            }
            .scrollTargetLayout()
            .padding(.horizontal, 22 * prefs.margins + 4)
            .padding(.vertical, 50)
            .frame(maxWidth: .infinity)
        }
        .scrollPosition(id: $position, anchor: .top)
        .scrollIndicators(.hidden)
        .contentShape(Rectangle())
        .onTapGesture(perform: onTap)
        .task { await load() }
        .onChange(of: position) { _, p in
            guard let p, !paragraphs.isEmpty else { return }
            let prog = Double(p) / Double(max(1, paragraphs.count - 1))
            progress = prog
            Library.shared.update(book.id) { b in
                b.locator = "txt:\(p)"
                b.progress = prog
                b.lastOpened = Date()
                if prog >= 0.995 { b.finished = true }
            }
        }
    }

    private func load() async {
        let url = book.fileURL
        let text: String = await Task.detached {
            guard let data = try? Data(contentsOf: url) else { return "" }
            for enc in [String.Encoding.utf8, .utf16, .windowsCP1252, .isoLatin1] {
                if let s = String(data: data, encoding: enc) { return s }
            }
            return String(decoding: data, as: UTF8.self)
        }.value
        let normalized = text.replacingOccurrences(of: "\r\n", with: "\n")
        var parts = normalized.components(separatedBy: "\n\n")
        if parts.count < 5 { parts = normalized.components(separatedBy: "\n") }
        paragraphs = parts.map { $0.replacingOccurrences(of: "\n", with: " ").trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        if let l = book.locator, l.hasPrefix("txt:"), let i = Int(l.dropFirst(4)), i < paragraphs.count {
            try? await Task.sleep(nanoseconds: 100_000_000)
            position = i
        }
    }
}
