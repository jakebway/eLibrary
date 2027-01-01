import SwiftUI

/// Where the user is moving the library to, waiting for the "move my books?" answer.
private enum StorageChange: Identifiable {
    case folder(URL)
    case standard
    var id: String { switch self { case .folder(let u): return u.absoluteString; case .standard: return "default" } }
}

struct SettingsView: View {
    @EnvironmentObject var account: Account
    @EnvironmentObject var library: LibraryStore
    @EnvironmentObject var fonts: FontStore
    @EnvironmentObject var readest: Readest
    @Environment(\.stripInset) private var strip
    @Environment(\.sideInset) private var sideInset
    @Environment(\.tabActive) private var active
    @State private var showReadestSignIn = false
    @State private var showSignIn = false
    @State private var showFonts = false
    @State private var prefs = ReaderPrefs.load()
    @State private var serverText = ""
    @State private var serverError = false
    @State private var showOwn = false
    @State private var showFilters = false
    @State private var pendingStorage: StorageChange?
    @AppStorage("comicSnapPanels") private var snapPanels = true

    var body: some View {
        ScrollViewReader { proxy in
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                PageHeader(title: "Settings") { EmptyView() }.id(scrollTopID)

                accountCard
                searchFiltersCard
                readingCard
                comicsCard
                fontsCard
                libraryCard
                serverCard
                aboutCard
            }
            .padding(.leading, 20).padding(.trailing, 20 + strip + sideInset).padding(.top, 8).padding(.bottom, 30)
        }
        .scrollIndicators(.hidden)
        .scrollsToTopOnReselect(proxy)
        }
        .sheet(isPresented: $showSignIn) { SignInView().presentationDetents([.medium, .large]).presentationBackground(Theme.bg) }
        .sheet(isPresented: $showReadestSignIn) { ReadestSignInView().presentationDetents([.medium, .large]).presentationBackground(Theme.bg) }
        .sheet(isPresented: $showFonts) { FontsView().presentationDetents([.large]).presentationBackground(Theme.bg) }
        .task { await account.refreshQuota(); serverText = account.customServer }
        .onChange(of: active) { _, on in if on { prefs = ReaderPrefs.load() } }
        .confirmationDialog(storageTitle, isPresented: Binding(get: { pendingStorage != nil }, set: { if !$0 { pendingStorage = nil } }), titleVisibility: .visible) {
            Button("Move my books") { apply(moveBooks: true) }
            Button("Leave them where they are") { apply(moveBooks: false) }
            Button("Cancel", role: .cancel) { pendingStorage = nil }
        } message: {
            Text("Moving copies every book to the new place and removes it from the old one, keeping your reading progress. Leaving them behind starts with an empty shelf there (books already in that folder are added).")
        }
    }

    // MARK: Account

    /// Every sign-in lives here.
    private var accountCard: some View {
        card("Accounts") {
            VStack(alignment: .leading, spacing: 12) {
                Label("Z-Library", systemImage: "books.vertical").font(.headline).foregroundStyle(.white)
                if account.signedIn {
                    row("Signed in as", account.email.isEmpty ? "Your Z-Library account" : account.email)
                    if let q = account.quota {
                        VStack(alignment: .leading, spacing: 8) {
                            HStack { Text("Downloads today").foregroundStyle(.white); Spacer(); Text("\(q.today) of \(q.limit)").foregroundStyle(Theme.text2) }
                            ProgressView(value: Double(q.today), total: Double(max(q.limit, 1))).tint(Theme.accent)
                        }
                    }
                    textButton("Sign out", destructive: true) { account.signOut() }
                } else {
                    Text("Sign in to search and download books.").font(.subheadline).foregroundStyle(Theme.text2)
                    Button("Sign in") { showSignIn = true }.buttonStyle(PrimaryButtonStyle())
                }
            }
            Divider().overlay(Theme.line)
            VStack(alignment: .leading, spacing: 12) {
                Label("Readest", systemImage: "book").font(.headline).foregroundStyle(.white)
                if readest.signedIn {
                    row("Connected as", readest.email.isEmpty ? "Your Readest account" : readest.email)
                    textButton("Disconnect", destructive: true) { readest.signOut() }
                } else {
                    Text("A second place to get books: the ones you've uploaded to your Readest cloud.").font(.subheadline).foregroundStyle(Theme.text2)
                    Button("Connect Readest") { showReadestSignIn = true }.buttonStyle(PrimaryButtonStyle())
                }
            }
        }
    }

    // MARK: Search filters

    private var searchFiltersCard: some View {
        card("Search Filters") {
            DisclosureGroup(isExpanded: $showFilters) {
                VStack(alignment: .leading, spacing: 14) {
                    FilterOptions()
                    if account.filters != SearchFilters() {
                        textButton("Reset filters") { account.filters = SearchFilters() }
                    }
                }
                .padding(.top, 12)
            } label: {
                HStack {
                    Label("Filters", systemImage: "line.3.horizontal.decrease.circle")
                        .font(.headline).foregroundStyle(.white)
                    Spacer()
                    if !showFilters { Text(filterSummary).font(.footnote).foregroundStyle(Theme.text2).lineLimit(1) }
                }
            }
            .tint(Theme.text2)
        }
    }

    private var filterSummary: String {
        account.filters == SearchFilters() ? "Default" : "Customised"
    }

    // MARK: Reading and fonts

    /// Changes one reader setting. The rest is read again first: the reader's Aa sheet may have changed it since this page
    /// was made, and saving an old copy would undo that.
    private func editPrefs(_ change: (inout ReaderPrefs) -> Void) {
        var p = ReaderPrefs.load()
        change(&p)
        p.save()
        prefs = p
    }

    private var readingCard: some View {
        card("Reading") {
            HStack(spacing: 12) {
                ForEach(ReaderPrefs.Look.allCases) { l in
                    Button { editPrefs { $0.look = l } } label: {
                        VStack(spacing: 6) {
                            Text("Aa").font(.system(size: 18, weight: .semibold, design: .serif)).foregroundStyle(Color(l.fg))
                                .frame(maxWidth: .infinity, minHeight: Theme.controlHeight)
                                .background(Color(l.bg), in: RoundedRectangle(cornerRadius: Theme.tileRadius, style: .continuous))
                                .overlay(RoundedRectangle(cornerRadius: Theme.tileRadius, style: .continuous).stroke(prefs.look == l ? Theme.accent : Theme.line, lineWidth: prefs.look == l ? 2.5 : 1))
                            Text(l.name).font(.caption2).foregroundStyle(Theme.text3)
                        }
                    }.buttonStyle(.plain)
                }
            }
            Picker("Page turn", selection: Binding(get: { prefs.pageTurn }, set: { v in editPrefs { $0.turn = v } })) {
                ForEach(ReaderPrefs.Turn.allCases, id: \.self) { Text($0.label).tag($0) }
            }.pickerStyle(.segmented)
            Text("Open a book and tap the Aa button for size, fonts, spacing, margins and more.").font(.caption).foregroundStyle(Theme.text3)
        }
    }

    private var comicsCard: some View {
        card("Comics") {
            Toggle("Panel Zoom", isOn: $snapPanels).tint(Theme.accent).foregroundStyle(.white)
            Text("Tap the edges to move panel by panel. Each comic can change this from its own menu.")
                .font(.caption).foregroundStyle(Theme.text3)
            Text("Space Saver: every comic is stored with pages sized for this device's biggest screen, usually a third of the size with no visible loss.")
                .font(.caption).foregroundStyle(Theme.text3)
        }
    }

    private var fontsCard: some View {
        card("Fonts") {
            row("Installed", fonts.installed.isEmpty ? "None yet" : "\(fonts.installed.count)")
            if !fonts.installed.isEmpty {
                Text(fonts.installed.map(\.family).joined(separator: ", ")).font(.footnote).foregroundStyle(Theme.text2)
            }
            Button { showFonts = true } label: { Label("Find and install fonts", systemImage: "textformat") }
                .buttonStyle(SecondaryButtonStyle())
        }
    }

    // MARK: Library and storage

    private var libraryCard: some View {
        card("Library") {
            if strip == 0 && sideInset == 0 {         // on the Duo these are the circles above the tab pill
                row("Books", "\(library.books.count)")
                row("Finished", "\(library.books.filter(\.finished).count)")
                let read = library.books.compactMap(\.readSeconds).reduce(0, +)
                if read >= 60 { row("Time reading", ReadTime.text(read)) }
            }
            row("Saved in", library.storageName ?? "eLibrary (default)")
            Text(library.storageName == nil
                 ? "In the Files app: On My iPhone → eLibrary → Books. Drop books or comics there and they show up on your shelf."
                 : "Your own folder. New downloads and imports are saved there, and any book or comic already inside it is added to your shelf.")
                .font(.caption).foregroundStyle(Theme.text3)
            if let note = library.storageNote { Text(note).font(.caption).foregroundStyle(Theme.danger) }

            Button { chooseFolder() } label: { Label(library.storageName == nil ? "Choose a folder…" : "Choose a different folder…", systemImage: "folder.badge.gearshape") }
                .buttonStyle(SecondaryButtonStyle())
            if library.storageName != nil {
                textButton("Use the default folder") { requestStorage(.standard) }
            }
            Button { Task { await library.rescan() } } label: { Label("Scan folder", systemImage: "arrow.clockwise") }
                .buttonStyle(SecondaryButtonStyle())
        }
    }

    private func chooseFolder() {
        FilePicker.presentFolder { url in
            DispatchQueue.main.async { requestStorage(.folder(url)) }
        }
    }

    private func requestStorage(_ change: StorageChange) {
        if library.books.isEmpty { pendingStorage = change; apply(moveBooks: true) } else { pendingStorage = change }
    }

    private var storageTitle: String {
        let n = library.books.count
        return "Move your \(n) book\(n == 1 ? "" : "s")?"
    }

    private func apply(moveBooks: Bool) {
        guard let change = pendingStorage else { return }
        pendingStorage = nil
        Task {
            switch change {
            case .folder(let url): _ = await library.useFolder(url, moveBooks: moveBooks)
            case .standard: await library.useDefaultStorage(moveBooks: moveBooks)
            }
        }
    }

    // MARK: About and server

    private var aboutCard: some View {
        card("About") {
            row("Version", "\(Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.0") (\(Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "1"))")
            Link(destination: URL(string: "https://github.com/jakebway/elibrary")!) {
                HStack { Text("github.com/jakebway/elibrary"); Spacer(); Image(systemName: "arrow.up.right") }
                    .foregroundStyle(Theme.accent)
            }
        }
    }

    private var serverCard: some View {
        card("Server") {
            row("Current", account.customServer.isEmpty ? account.host : "\(account.host) (yours)")
            if account.serverList.count > 0 {
                row("Server list", "\(account.serverList.count) servers, updated \(account.serverList.updated.formatted(.relative(presentation: .named)))")
            }

            Button { Task { await account.findFastestServer() } } label: {
                HStack(spacing: 10) {
                    if account.testing { ProgressView().tint(.black) } else { Image(systemName: "bolt.fill") }
                    Text(account.testing ? "Testing \(account.serverResults.count) of \(account.testTotal)…" : "Find fastest server")
                }
            }
            .buttonStyle(PrimaryButtonStyle())
            .disabled(account.testing)

            if let note = account.testNote { Text(note).font(.caption).foregroundStyle(Theme.danger) }
            if !account.serverResults.isEmpty { results }

            Button { Task { await account.runDiagnosis() } } label: {
                Text(account.diagnosing ? "Checking…" : "Check connection").frame(maxWidth: .infinity)
            }.buttonStyle(SecondaryButtonStyle()).disabled(account.diagnosing)
            if !account.diagnosis.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(account.diagnosis, id: \.self) { Text($0).font(.caption.monospaced()).foregroundStyle(Theme.text2) }
                }.frame(maxWidth: .infinity, alignment: .leading)
            }

            Text("eLibrary picks the fastest server when it opens, and checks the current one when you open Discover, changing only if it has stopped working. This button tests every server and picks one of the fastest.")
                .font(.caption).foregroundStyle(Theme.text3)

            DisclosureGroup(isExpanded: $showOwn) {
                VStack(alignment: .leading, spacing: 10) {
                    TextField("Your own address, e.g. z-lib.fo", text: $serverText)
                        .keyboardType(.URL).textInputAutocapitalization(.never).autocorrectionDisabled()
                        .submitLabel(.done).onSubmit { saveServer() }
                        .fieldStyle()
                    if serverError { Text("That doesn't look like a web address.").font(.caption).foregroundStyle(Theme.danger) }
                    HStack(spacing: 10) {
                        Button("Use this address") { saveServer() }.buttonStyle(SecondaryButtonStyle())
                            .disabled(serverText.trimmingCharacters(in: .whitespaces).isEmpty)
                        if !account.customServer.isEmpty {
                            Button("Back to automatic") { serverText = ""; saveServer() }.buttonStyle(SecondaryButtonStyle())
                        }
                    }
                    Text("Only your address is used while it's set.").font(.caption).foregroundStyle(Theme.text3)
                }
                .padding(.top, 10)
            } label: {
                Text("Use my own address").font(.subheadline.weight(.semibold)).foregroundStyle(Theme.text2)
            }
            .tint(Theme.text2)
        }
    }

    /// Fastest answers first; unreachable ones are summarised in one line.
    private var results: some View {
        let ok = account.serverResults.filter { $0.ms != nil }
        let down = account.serverResults.count - ok.count
        return VStack(spacing: 0) {
            ForEach(ok.prefix(6)) { r in
                let current = r.host == account.host && account.customServer.isEmpty
                Button { account.use(server: r.host) } label: {
                    HStack {
                        Image(systemName: current ? "checkmark.circle.fill" : "circle").foregroundStyle(current ? Theme.accent : Theme.text3)
                        Text(r.host).foregroundStyle(.white).lineLimit(1)
                        Spacer()
                        Text("\(r.ms ?? 0) ms").font(.footnote.monospacedDigit()).foregroundStyle(Theme.text2)
                    }
                    .padding(.vertical, 10).contentShape(Rectangle())
                }.buttonStyle(.plain)
                Divider().overlay(Theme.line)
            }
            if !account.testing && down > 0 {
                Text("\(down) of \(account.serverResults.count) servers didn't answer")
                    .font(.caption).foregroundStyle(Theme.text3).frame(maxWidth: .infinity, alignment: .leading).padding(.top, 8)
            }
        }
    }

    private func saveServer() {
        serverError = !account.applyCustomServer(serverText)
        if !serverError { serverText = account.customServer; UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil) }
    }

    // MARK: Building blocks

    private func card<C: View>(_ title: String, @ViewBuilder _ content: () -> C) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(title).font(.footnote.weight(.semibold)).foregroundStyle(Theme.text3)
            content()
            Divider().overlay(Theme.line).padding(.top, 6)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func row(_ k: String, _ v: String) -> some View {
        HStack { Text(k).foregroundStyle(.white); Spacer(); Text(v).foregroundStyle(Theme.text2).lineLimit(1) }
    }

    private func textButton(_ title: String, destructive: Bool = false, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title).font(.headline).foregroundStyle(destructive ? Theme.danger : Theme.accent).frame(maxWidth: .infinity, minHeight: Theme.controlHeight)
        }.buttonStyle(.plain)
    }
}
