import SwiftUI

/// Search Google Fonts and install them for the reader.
struct FontsView: View {
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject var fonts: FontStore
    @State private var query = ""

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 18) {
                HStack {
                    Text("Fonts").font(.title2.weight(.bold)).foregroundStyle(.white)
                    Spacer()
                    Button("Done") { dismiss() }.fontWeight(.bold).foregroundStyle(Theme.accent)
                }
                Text("Free fonts from Google Fonts. Installed fonts show up in the reader's Font list.")
                    .font(.footnote).foregroundStyle(Theme.text2)

                HStack(spacing: 10) {
                    Image(systemName: "magnifyingglass").foregroundStyle(Theme.text2)
                    TextField("Search \(fonts.catalog.isEmpty ? "fonts" : "\(fonts.catalog.count) fonts")", text: $query)
                        .autocorrectionDisabled().textInputAutocapitalization(.never)
                    if !query.isEmpty {
                        Button { query = "" } label: { Image(systemName: "xmark.circle.fill").foregroundStyle(Theme.text3) }.buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 16).frame(height: 48).glass(Capsule())

                if !fonts.installed.isEmpty && query.isEmpty {
                    SectionTitle(text: "Installed")
                    ForEach(fonts.installed) { f in row(CatalogFont(family: f.family, category: ""), showCategory: false) }
                }

                SectionTitle(text: query.isEmpty ? "Featured" : "Results")
                if let e = fonts.catalogError { Text(e).font(.footnote).foregroundStyle(Theme.text3) }
                let list = fonts.results(for: query)
                if list.isEmpty {
                    Text(fonts.loadingCatalog ? "Loading fonts…" : "No fonts match “\(query)”.").font(.subheadline).foregroundStyle(Theme.text2)
                }
                ForEach(list) { f in row(f, showCategory: true) }
                if fonts.loadingCatalog { ProgressView().tint(Theme.accent).frame(maxWidth: .infinity) }
            }
            .padding(24)
        }
        .scrollIndicators(.hidden)
        .scrollDismissesKeyboard(.immediately)
        .task { await fonts.loadCatalog() }
    }

    private func row(_ f: CatalogFont, showCategory: Bool) -> some View {
        let installed = fonts.isInstalled(f.family)
        let working = fonts.busy.contains(f.family)
        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(f.family).font(.subheadline.weight(.semibold)).foregroundStyle(.white)
                    if showCategory && !f.category.isEmpty { Text(f.category).font(.caption).foregroundStyle(Theme.text3) }
                }
                Spacer(minLength: 8)
                if working {
                    ProgressView().tint(Theme.accent)
                } else if installed {
                    Menu {
                        Button(role: .destructive) { fonts.uninstall(f.family) } label: { Label("Remove font", systemImage: "trash") }
                    } label: {
                        Label("Installed", systemImage: "checkmark").font(.footnote.weight(.bold)).foregroundStyle(Theme.accent)
                            .padding(.horizontal, 12).frame(height: 32).background(Theme.accent.opacity(0.16), in: Capsule())
                    }
                } else {
                    Button { Task { await fonts.install(f.family) } } label: {
                        Text(fonts.errors[f.family] == nil ? "Install" : "Retry").font(.footnote.weight(.bold)).foregroundStyle(.black)
                            .padding(.horizontal, 16).frame(height: 32).background(Theme.accent, in: Capsule())
                    }.buttonStyle(.plain)
                }
            }
            if installed {
                Text("The quick brown fox jumps over the lazy dog")
                    .font(.custom(f.family, size: 18)).foregroundStyle(Color(white: 0.85)).lineLimit(2)
            }
            if let e = fonts.errors[f.family] { Text(e).font(.caption).foregroundStyle(Theme.danger) }
        }
        .padding(14).frame(maxWidth: .infinity, alignment: .leading)
        .background(Theme.card, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
    }
}
