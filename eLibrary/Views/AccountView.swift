import SwiftUI

struct AccountView: View {
    @EnvironmentObject var app: AppState
    @State private var list: ListKind?

    enum ListKind: String, Identifiable { case saved = "Saved books", downloaded = "Download history"; var id: String { rawValue } }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                ScreenHeader(title: "Account")
                if app.signedIn {
                    profileCard
                    VStack(spacing: 0) {
                        row("heart.fill", "Saved books") { list = .saved }
                        Divider().overlay(Theme.line).padding(.leading, 58)
                        row("clock.arrow.circlepath", "Download history") { list = .downloaded }
                    }
                    .background(Theme.card, in: RoundedRectangle(cornerRadius: 22, style: .continuous))
                    .padding(.horizontal, 20)
                } else {
                    SignInCard()
                }
                ServerCard()
                if app.signedIn {
                    Button(role: .destructive) { withAnimation { app.signOut() } } label: { Text("Sign out").foregroundStyle(Theme.danger) }
                        .buttonStyle(SecondaryButtonStyle())
                        .padding(.horizontal, 20)
                }
                about
            }
            .padding(.bottom, 40)
        }
        .scrollIndicators(.hidden)
        .scrollDismissesKeyboard(.interactively)
        .background(Theme.bg)
        .sheet(item: $list) { k in AccountListSheet(kind: k).presentationDragIndicator(.visible) }
        .refreshable { await app.loadProfile() }
    }

    private var profileCard: some View {
        HStack(spacing: 16) {
            ZStack {
                Circle().fill(Theme.accent.opacity(0.18))
                Text(String((app.profile?.name ?? app.email ?? "?").prefix(1)).uppercased())
                    .font(.system(size: 24, weight: .bold, design: .serif)).foregroundStyle(Theme.accent)
            }
            .frame(width: 56, height: 56)
            VStack(alignment: .leading, spacing: 3) {
                Text(app.profile?.name ?? "Signed in").font(.headline)
                Text(app.profile?.email ?? app.email ?? "").font(.caption).foregroundStyle(Theme.text2).lineLimit(1)
            }
            Spacer()
            if let p = app.profile, p.limit > 0 {
                let left = max(0, p.limit - p.today)
                ZStack {
                    Circle().stroke(Color.white.opacity(0.12), lineWidth: 5)
                    Circle().trim(from: 0, to: CGFloat(left) / CGFloat(p.limit))
                        .stroke(Theme.accent, style: StrokeStyle(lineWidth: 5, lineCap: .round)).rotationEffect(.degrees(-90))
                    VStack(spacing: 0) {
                        Text("\(left)").font(.headline.monospacedDigit())
                        Text("left").font(.system(size: 9)).foregroundStyle(Theme.text2)
                    }
                }
                .frame(width: 58, height: 58)
                .accessibilityLabel("\(left) of \(p.limit) downloads left today")
            }
        }
        .padding(18)
        .background(Theme.card, in: RoundedRectangle(cornerRadius: 24, style: .continuous))
        .padding(.horizontal, 20)
    }

    private func row(_ icon: String, _ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 14) {
                Image(systemName: icon).foregroundStyle(Theme.accent).frame(width: 28)
                Text(title).foregroundStyle(.white)
                Spacer()
                Image(systemName: "chevron.right").font(.caption.weight(.bold)).foregroundStyle(Theme.text3)
            }
            .padding(.horizontal, 16).frame(height: 56).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private var about: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("eLibrary \(Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "")")
                .font(.footnote.weight(.semibold)).foregroundStyle(Theme.text2)
            Text("Z-Library features are a port of the open-source KOReader plugin zlibrary.koplugin, using Z-Library's unofficial app API. Reader powered by Readium. Please respect copyright in your country.")
                .font(.caption).foregroundStyle(Theme.text3)
        }
        .padding(.horizontal, 24)
        .padding(.top, 8)
    }
}

struct SignInCard: View {
    @EnvironmentObject var app: AppState
    @State private var email = Keychain.get("zl.email") ?? ""
    @State private var password = ""
    @State private var busy = false
    @State private var error: String?
    @State private var useKeys = false
    @State private var userId = ""
    @State private var userKey = ""
    @FocusState private var field: Int?

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Sign in to Z-Library").font(.system(.title3, design: .serif).weight(.bold))
            Text("Use the email and password of your Z-Library account.").font(.subheadline).foregroundStyle(Theme.text2)
            if useKeys {
                input("remix_userid", text: $userId, tag: 0, secure: false)
                input("remix_userkey", text: $userKey, tag: 1, secure: true)
            } else {
                input("Email", text: $email, tag: 0, secure: false)
                    .keyboardType(.emailAddress).textContentType(.username)
                input("Password", text: $password, tag: 1, secure: true)
                    .textContentType(.password)
            }
            if let error {
                Label(error, systemImage: "exclamationmark.circle.fill").font(.footnote).foregroundStyle(Theme.danger)
            }
            Button(action: submit) {
                if busy { ProgressView().tint(.black) } else { Text("Sign in") }
            }
            .buttonStyle(PrimaryButtonStyle())
            .disabled(busy)
            Button(useKeys ? "Use email and password" : "Use session keys instead") { withAnimation { useKeys.toggle(); error = nil } }
                .font(.footnote).foregroundStyle(Theme.text2)
                .frame(maxWidth: .infinity)
        }
        .padding(20)
        .background(Theme.card, in: RoundedRectangle(cornerRadius: 26, style: .continuous))
        .padding(.horizontal, 20)
    }

    private func input(_ title: String, text: Binding<String>, tag: Int, secure: Bool) -> some View {
        Group {
            if secure { SecureField(title, text: text) } else { TextField(title, text: text) }
        }
        .focused($field, equals: tag)
        .textInputAutocapitalization(.never)
        .autocorrectionDisabled()
        .submitLabel(tag == 0 ? .next : .go)
        .onSubmit { if tag == 0 { field = 1 } else { submit() } }
        .padding(.horizontal, 16).frame(height: 50)
        .background(Theme.cardHi, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
    }

    private func submit() {
        field = nil
        error = nil
        if useKeys {
            guard !userId.isEmpty, !userKey.isEmpty else { error = "Enter both keys."; return }
            ZLibClient.shared.useSessionKeys(userId: userId.trimmingCharacters(in: .whitespaces), userKey: userKey.trimmingCharacters(in: .whitespaces))
            app.didSignIn()
            return
        }
        guard !email.isEmpty, !password.isEmpty else { error = "Enter your email and password."; return }
        busy = true
        Task {
            if ZLibClient.shared.baseURL == nil { _ = await ZLibClient.shared.discoverMirror() }
            do {
                try await ZLibClient.shared.login(email: email.trimmingCharacters(in: .whitespaces), password: password)
                password = ""
                withAnimation { app.didSignIn() }
            } catch {
                self.error = error.localizedDescription
            }
            busy = false
        }
    }
}

struct ServerCard: View {
    @EnvironmentObject var app: AppState
    @State private var finding = false
    @State private var checking: String?
    @State private var editing = false
    @State private var custom = ""
    @State private var note: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Image(systemName: "server.rack").foregroundStyle(Theme.accent)
                Text("Server").font(.headline)
                Spacer()
                Text(app.serverHost).font(.subheadline.monospaced()).foregroundStyle(Theme.text2).lineLimit(1)
            }
            Text(finding ? "Checking \(checking.flatMap { URL(string: $0)?.host } ?? "mirrors")…" :
                    (note ?? "Z-Library moves between mirrors. If searches stop working, find a new one."))
                .font(.caption).foregroundStyle(Theme.text3)
            if editing {
                HStack {
                    TextField("https://z-lib.fm", text: $custom)
                        .textInputAutocapitalization(.never).autocorrectionDisabled().keyboardType(.URL)
                        .padding(.horizontal, 14).frame(height: 44)
                        .background(Theme.cardHi, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                    Button("Use") { useCustom() }.font(.subheadline.weight(.bold)).foregroundStyle(Theme.accent)
                }
            }
            HStack(spacing: 10) {
                Button { find() } label: {
                    HStack { if finding { ProgressView().tint(.black) } else { Image(systemName: "antenna.radiowaves.left.and.right") }; Text("Find a server") }
                }
                .buttonStyle(PrimaryButtonStyle())
                .disabled(finding)
                Button { withAnimation { editing.toggle(); custom = app.server ?? "" } } label: { Image(systemName: "pencil") }
                    .buttonStyle(SecondaryButtonStyle()).frame(width: 64)
            }
        }
        .padding(18)
        .background(Theme.card, in: RoundedRectangle(cornerRadius: 24, style: .continuous))
        .padding(.horizontal, 20)
    }

    private func find() {
        finding = true; note = nil
        Task {
            let found = await ZLibClient.shared.discoverMirror { url in Task { @MainActor in checking = url } }
            app.refreshServer()
            note = found == nil ? "No mirror answered. Check your connection and try again." : "Connected to \(app.serverHost)."
            finding = false
            await app.loadProfile()
        }
    }

    private func useCustom() {
        var s = custom.trimmingCharacters(in: .whitespacesAndNewlines)
        if !s.hasPrefix("http") { s = "https://" + s }
        while s.hasSuffix("/") { s.removeLast() }
        guard let u = URL(string: s), u.host != nil else { note = "That doesn't look like a web address."; return }
        ZLibClient.shared.baseURL = s
        app.refreshServer()
        editing = false
        Task {
            let ok = await ZLibClient.shared.isHealthy(s)
            note = ok ? "Connected to \(u.host ?? s)." : "\(u.host ?? s) didn't answer like a Z-Library server."
        }
    }
}

struct AccountListSheet: View {
    var kind: AccountView.ListKind
    @State private var books: [ZBook] = []
    @State private var page = 1
    @State private var more = true
    @State private var loading = false
    @State private var error: String?
    @State private var selected: ZBook?
    @State private var opening: LocalBook?
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 14) {
                Text(kind.rawValue).font(.system(.title2, design: .serif).bold()).padding(.horizontal, 20).padding(.top, 24)
                if books.isEmpty && !loading {
                    if let error { ErrorCard(text: error) { Task { await load() } } }
                    else { Text("Nothing here yet.").foregroundStyle(Theme.text2).padding(20) }
                }
                ForEach(books) { b in
                    Button { selected = b } label: { ResultRow(book: b, open: openLocal) }
                        .buttonStyle(.plain)
                        .onAppear { if b.id == books.last?.id { Task { await load() } } }
                }
                if loading { ProgressView().frame(maxWidth: .infinity).padding() }
            }
            .padding(.bottom, 30)
        }
        .background(Theme.bg)
        .task { await load() }
        .sheet(item: $selected) { b in BookDetailView(book: b, open: openLocal) }
        .fullScreenCover(item: $opening) { b in ReaderScreen(book: b) }
    }

    private func openLocal(_ b: LocalBook) {
        if b.isReadable { opening = b } else { Share.file(b.fileURL) }
    }

    private func load() async {
        guard more, !loading else { return }
        loading = true
        defer { loading = false }
        do {
            let p = kind == .saved ? try await ZLibClient.shared.saved(page: page) : try await ZLibClient.shared.downloaded(page: page)
            let known = Set(books.map(\.id))
            books += p.items.filter { !known.contains($0.id) }
            more = p.hasMore && !p.items.isEmpty
            page += 1
        } catch {
            self.error = error.localizedDescription
            more = false
        }
    }
}
