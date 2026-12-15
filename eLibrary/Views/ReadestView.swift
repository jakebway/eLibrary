import SwiftUI

/// Your Readest cloud library as a second place to get books from. Laid out like Discover's search results.
struct ReadestView: View {
    @EnvironmentObject var readest: Readest
    @EnvironmentObject var library: LibraryStore
    @Environment(\.dismiss) private var dismiss
    @State private var query = ""

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 16) {
                HStack {
                    Text("Readest").font(.system(size: 34, weight: .bold, design: .rounded)).foregroundStyle(.white)
                    Spacer()
                    Button("Done") { dismiss() }.fontWeight(.bold).foregroundStyle(Theme.accent)
                }
                if !readest.signedIn {
                    EmptyState(icon: "person.crop.circle.badge.exclamationmark", title: "Not connected",
                               message: "Connect your Readest account in Settings to download the books in your cloud library.")
                } else {
                    HStack(spacing: 10) {
                        Image(systemName: "magnifyingglass").foregroundStyle(Theme.text2)
                        TextField("Search your Readest books", text: $query)
                            .textInputAutocapitalization(.never).autocorrectionDisabled()
                    }
                    .padding(.horizontal, 16).frame(height: 48)
                    .background(Theme.card, in: Capsule())

                    if let e = readest.loadError { Text(e).font(.footnote).foregroundStyle(Theme.danger) }
                    if readest.busy && readest.books.isEmpty { ProgressView().tint(Theme.accent).frame(maxWidth: .infinity).padding(40) }
                    ForEach(filtered) { b in row(b); Divider().overlay(Theme.line) }
                    if !readest.busy && filtered.isEmpty && readest.loadError == nil {
                        Text(readest.books.isEmpty ? "Nothing in your Readest cloud yet. Upload books from the Readest app first." : "No matches.")
                            .font(.subheadline).foregroundStyle(Theme.text2).frame(maxWidth: .infinity).padding(30)
                    }
                }
            }
            .padding(.horizontal, 20).padding(.top, 22).padding(.bottom, 30)
        }
        .scrollIndicators(.hidden)
        .scrollDismissesKeyboard(.immediately)
        .refreshable { await readest.loadLibrary() }
        .background(Theme.bg)
        .task { await readest.loadLibrary() }
    }

    private var filtered: [ReadestBook] {
        let q = query.trimmingCharacters(in: .whitespaces)
        return q.isEmpty ? readest.books : readest.books.filter { $0.title.localizedCaseInsensitiveContains(q) || $0.author.localizedCaseInsensitiveContains(q) }
    }

    private func row(_ b: ReadestBook) -> some View {
        let have = library.books.contains { $0.title == b.title }
        return HStack(spacing: 14) {
            ReadestCover(book: b).frame(width: 58)
            VStack(alignment: .leading, spacing: 3) {
                Text(b.title).font(.subheadline.weight(.semibold)).foregroundStyle(.white).lineLimit(2)
                if !b.author.isEmpty { Text(b.author).font(.footnote).foregroundStyle(Theme.text2).lineLimit(1) }
                Text([b.format.uppercased(), b.inCloud ? nil : "not uploaded"].compactMap { $0 }.joined(separator: " · "))
                    .font(.caption).foregroundStyle(Theme.text3).lineLimit(1)
                if case .failed(let m)? = readest.states[b.id] { Text(m).font(.caption).foregroundStyle(Theme.danger).lineLimit(2) }
            }
            Spacer(minLength: 8)
            switch readest.states[b.id] {
            case .preparing?, .downloading?:
                ProgressView().tint(Theme.accent).frame(height: 34).padding(.horizontal, 14)
            default:
                Button { readest.download(b, into: library) } label: {
                    Label(have ? "Added" : "Get", systemImage: have ? "checkmark" : "arrow.down")
                        .font(.system(size: 14, weight: .bold))
                        .foregroundStyle(have ? Theme.text3 : Theme.accent)
                        .padding(.horizontal, 14).frame(height: 34)
                        .background((have ? Theme.cardHi : Theme.accent.opacity(0.16)), in: Capsule())
                }
                .buttonStyle(.plain).disabled(have || !b.inCloud)
            }
        }
        .padding(.vertical, 4)
    }
}

/// A Readest cloud cover, with the generated cover as placeholder.
struct ReadestCover: View {
    @EnvironmentObject var readest: Readest
    let book: ReadestBook
    @State private var image: UIImage?
    var body: some View {
        Group {
            if let image { Image(uiImage: image).resizable().scaledToFill() }
            else { GeneratedCover(title: book.title, author: book.author) }
        }
        .modifier(CoverFrame())
        .task(id: book.hash) {
            if let c = readest.cachedCover(book) { image = c; return }
            image = await readest.loadCover(book)
        }
    }
}

/// Sign-in sheet for Readest.
struct ReadestSignInView: View {
    @EnvironmentObject var readest: Readest
    @Environment(\.dismiss) private var dismiss
    @State private var email = ""
    @State private var password = ""
    @State private var error: String?
    @State private var showKey = false

    var body: some View {
        ScrollView {
            VStack(spacing: 14) {
                Text("Connect Readest").font(.title2.weight(.bold)).foregroundStyle(.white).frame(maxWidth: .infinity, alignment: .leading)
                Text("Use the email and password of your Readest account. Accounts made with Google or Apple sign-in need a password set first on readest.com.")
                    .font(.footnote).foregroundStyle(Theme.text2).frame(maxWidth: .infinity, alignment: .leading)
                TextField("Email", text: $email).textContentType(.username).keyboardType(.emailAddress)
                    .textInputAutocapitalization(.never).autocorrectionDisabled()
                    .padding(.horizontal, 16).frame(height: Theme.controlHeight).background(Theme.cardHi, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                SecureField("Password", text: $password).textContentType(.password)
                    .padding(.horizontal, 16).frame(height: Theme.controlHeight).background(Theme.cardHi, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                if let error { Text(error).font(.footnote).foregroundStyle(Theme.danger) }
                Button { Task { await go() } } label: {
                    if readest.busy { ProgressView().tint(.black) } else { Text("Connect") }
                }
                .buttonStyle(PrimaryButtonStyle()).disabled(email.isEmpty || password.isEmpty || readest.busy)

                DisclosureGroup(isExpanded: $showKey) {
                    VStack(alignment: .leading, spacing: 8) {
                        TextField("Readest public key", text: $readest.anonKey)
                            .textInputAutocapitalization(.never).autocorrectionDisabled()
                            .padding(.horizontal, 16).frame(height: 48).background(Theme.cardHi, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                        Text("Built in already. Only change it if Readest rotates its public key.")
                            .font(.caption).foregroundStyle(Theme.text3)
                    }.padding(.top, 8)
                } label: { Text("Advanced").font(.subheadline.weight(.semibold)).foregroundStyle(Theme.text2) }
                .tint(Theme.text2)
            }
            .padding(24)
        }
        .background(Theme.bg)
        .onAppear { email = readest.email; showKey = false }
    }

    private func go() async {
        error = nil
        do { try await readest.signIn(email: email, password: password); dismiss() }
        catch { self.error = error.localizedDescription; if readest.anonKey.isEmpty { showKey = true } }
    }
}
