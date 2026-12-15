import SwiftUI

struct SignInView: View {
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject var account: Account
    @State private var email = ""
    @State private var password = ""
    @State private var error: String?
    @FocusState private var field: Field?
    enum Field { case email, password }

    var body: some View {
        ScrollView {
            VStack(spacing: 18) {
                Image(systemName: "person.crop.circle.fill").font(.system(size: 54)).foregroundStyle(Theme.accent).padding(.top, 30)
                Text("Sign in to Z-Library").font(.title2.weight(.bold)).foregroundStyle(.white)
                Text("Your account is used to search and download. It's stored in this device's Keychain and only sent to Z-Library.")
                    .font(.footnote).foregroundStyle(Theme.text2).multilineTextAlignment(.center)

                VStack(spacing: 10) {
                    TextField("Email", text: $email)
                        .textContentType(.username).keyboardType(.emailAddress)
                        .textInputAutocapitalization(.never).autocorrectionDisabled()
                        .focused($field, equals: .email).submitLabel(.next)
                        .onSubmit { field = .password }
                        .padding(.horizontal, 16).frame(height: Theme.controlHeight).background(Theme.card, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                    SecureField("Password", text: $password)
                        .textContentType(.password)
                        .focused($field, equals: .password).submitLabel(.go)
                        .onSubmit { Task { await submit() } }
                        .padding(.horizontal, 16).frame(height: Theme.controlHeight).background(Theme.card, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                }
                if let error { Text(error).font(.footnote).foregroundStyle(Theme.danger).multilineTextAlignment(.center) }

                Button { Task { await submit() } } label: {
                    if account.busy { ProgressView().tint(.black) } else { Text("Sign in") }
                }
                .buttonStyle(PrimaryButtonStyle())
                .disabled(email.isEmpty || password.isEmpty || account.busy)
                .opacity(email.isEmpty || password.isEmpty ? 0.5 : 1)
            }
            .padding(.horizontal, 24).padding(.bottom, 30)
            .frame(maxWidth: 520)
        }
        .scrollIndicators(.hidden)
        .onAppear { email = account.email }
    }

    private func submit() async {
        error = nil; field = nil
        do { try await account.signIn(email: email, password: password); dismiss() }
        catch { self.error = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription }
    }
}

/// Sort, format and language options. Used inside the Settings card and in the Discover filter sheet.
struct FilterOptions: View {
    @EnvironmentObject var account: Account

    var body: some View {
        VStack(alignment: .leading, spacing: 22) {
            group("Sort by") {
                flow(SearchFilters.orders.map { ($0.0, $0.1) }, selected: { account.filters.order == $0 }) { account.filters.order = $0 }
            }
            group("Format") {
                flow(SearchFilters.allFormats.map { ($0, $0) }, selected: { account.filters.formats.contains($0) }) { toggle(&account.filters.formats, $0) }
                Text("EPUB and PDF open in the built-in reader. Pick none to search every format.").font(.caption).foregroundStyle(Theme.text3)
            }
            group("Language") {
                flow(SearchFilters.languages.map { ($0.0, $0.1) }, selected: { account.filters.languages.contains($0) }) { toggle(&account.filters.languages, $0) }
                Text("None selected searches every language.").font(.caption).foregroundStyle(Theme.text3)
            }
        }
    }

    private func toggle(_ list: inout [String], _ v: String) {
        if let i = list.firstIndex(of: v) { list.remove(at: i) } else { list.append(v) }
    }

    private func group<C: View>(_ title: String, @ViewBuilder _ content: () -> C) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(title).font(.subheadline.weight(.semibold)).foregroundStyle(.white)
            content()
        }
    }

    private func flow(_ items: [(String, String)], selected: @escaping (String) -> Bool, tap: @escaping (String) -> Void) -> some View {
        FlowLayout(spacing: 8) {
            ForEach(items, id: \.0) { value, label in
                Button { withAnimation(.snappy(duration: 0.2)) { tap(value) } } label: { Chip(text: label, selected: selected(value)) }.buttonStyle(.plain)
            }
        }
    }
}

/// The filter sheet opened from Discover.
struct FiltersView: View {
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject var account: Account

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                HStack {
                    Text("Search filters").font(.title2.weight(.bold)).foregroundStyle(.white)
                    Spacer()
                    Button("Reset") { account.filters = SearchFilters() }.foregroundStyle(Theme.accent)
                    Button("Done") { dismiss() }.fontWeight(.bold).foregroundStyle(Theme.accent)
                }
                FilterOptions()
            }
            .padding(24)
        }
        .scrollIndicators(.hidden)
    }
}

/// Wraps chips onto as many lines as needed.
struct FlowLayout: Layout {
    var spacing: CGFloat = 8
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        arrange(proposal.width ?? 320, subviews).size
    }
    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        for (i, p) in arrange(bounds.width, subviews).points.enumerated() {
            subviews[i].place(at: CGPoint(x: bounds.minX + p.x, y: bounds.minY + p.y), proposal: .unspecified)
        }
    }
    private func arrange(_ width: CGFloat, _ subviews: Subviews) -> (points: [CGPoint], size: CGSize) {
        var pts: [CGPoint] = [], x: CGFloat = 0, y: CGFloat = 0, rowH: CGFloat = 0, maxW: CGFloat = 0
        for s in subviews {
            let sz = s.sizeThatFits(.unspecified)
            if x + sz.width > width, x > 0 { x = 0; y += rowH + spacing; rowH = 0 }
            pts.append(CGPoint(x: x, y: y))
            x += sz.width + spacing; rowH = max(rowH, sz.height); maxW = max(maxW, x - spacing)
        }
        return (pts, CGSize(width: maxW, height: y + rowH))
    }
}
