import SwiftUI

/// Your Readest cloud library as a second place to get books from.
struct ReadestView: View {
    @EnvironmentObject var readest: Readest
    @EnvironmentObject var library: LibraryStore
    @Environment(\.dismiss) private var dismiss
    @State private var query = ""

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("Readest").font(.title2.weight(.bold)).foregroundStyle(.white)
                Spacer()
                Button("Done") { dismiss() }.fontWeight(.bold).foregroundStyle(Theme.accent)
            }
            .padding(.horizontal, 24).padding(.top, 22).padding(.bottom, 10)

            if !readest.signedIn {
                EmptyState(icon: "person.crop.circle.badge.exclamationmark", title: "Not connected",
                           message: "Connect your Readest account in Settings to download the books in your cloud library.")
            } else {
                TextField("Search your Readest books", text: $query)
                    .textInputAutocapitalization(.never).autocorrectionDisabled()
                    .padding(.horizontal, 16).frame(height: 46)
                    .background(Theme.cardHi, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                    .padding(.horizontal, 20).padding(.bottom, 8)
                if let e = readest.loadError { Text(e).font(.footnote).foregroundStyle(Theme.danger).padding(.horizontal, 24) }
                if readest.busy && readest.books.isEmpty { ProgressView().tint(Theme.accent).padding(40) }
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(filtered) { b in row(b); Divider().overlay(Theme.line) }
                        if !readest.busy && filtered.isEmpty && readest.loadError == nil {
                            Text(readest.books.isEmpty ? "Nothing in your Readest cloud yet. Upload books from the Readest app first." : "No matches.")
                                .font(.subheadline).foregroundStyle(Theme.text2).padding(30)
                        }
                    }
                    .padding(.horizontal, 24)
                }
                .refreshable { await readest.loadLibrary() }
            }
        }
        .background(Theme.bg)
        .task { await readest.loadLibrary() }
    }

    private var filtered: [ReadestBook] {
        let q = query.trimmingCharacters(in: .whitespaces)
        return q.isEmpty ? readest.books : readest.books.filter { $0.title.localizedCaseInsensitiveContains(q) || $0.author.localizedCaseInsensitiveContains(q) }
    }

    private func row(_ b: ReadestBook) -> some View {
        let have = library.books.contains { $0.title == b.title }
        return HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                Text(b.title).font(.body.weight(.semibold)).foregroundStyle(.white).lineLimit(2)
                Text([b.author, b.format.uppercased(), b.inCloud ? nil : "not uploaded"].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · "))
                    .font(.caption).foregroundStyle(Theme.text2).lineLimit(1)
                if case .failed(let m)? = readest.states[b.id] { Text(m).font(.caption).foregroundStyle(Theme.danger) }
            }
            Spacer(minLength: 8)
            switch readest.states[b.id] {
            case .preparing?, .downloading?: ProgressView().tint(Theme.accent)
            default:
                Button { readest.download(b, into: library) } label: {
                    Image(systemName: have ? "checkmark.circle.fill" : "arrow.down.circle.fill").font(.system(size: 28))
                        .foregroundStyle(have ? Theme.text3 : Theme.accent)
                }
                .buttonStyle(.plain).disabled(have || !b.inCloud)
            }
        }
        .padding(.vertical, 12)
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
                    .padding(.horizontal, 16).frame(height: 52).background(Theme.cardHi, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                SecureField("Password", text: $password).textContentType(.password)
                    .padding(.horizontal, 16).frame(height: 52).background(Theme.cardHi, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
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
                        Text("The public key Readest's own apps use to talk to its server. It isn't a secret and isn't your password.")
                            .font(.caption).foregroundStyle(Theme.text3)
                    }.padding(.top, 8)
                } label: { Text("Advanced").font(.subheadline.weight(.semibold)).foregroundStyle(Theme.text2) }
                .tint(Theme.text2)
            }
            .padding(24)
        }
        .background(Theme.bg)
        .onAppear { email = readest.email; showKey = readest.anonKey.isEmpty }
    }

    private func go() async {
        error = nil
        do { try await readest.signIn(email: email, password: password); dismiss() }
        catch { self.error = error.localizedDescription; if readest.anonKey.isEmpty { showKey = true } }
    }
}
