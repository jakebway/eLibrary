import SwiftUI

struct SettingsView: View {
    @EnvironmentObject var account: Account
    @EnvironmentObject var library: LibraryStore
    @State private var showSignIn = false
    @State private var showFilters = false
    @State private var prefs = ReaderPrefs.load()
    @State private var serverText = ""
    @State private var serverError = false
    @State private var showOwn = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                PageHeader(title: "Settings") { EmptyView() }

                card("Z-Library account") {
                    if account.signedIn {
                        row("Signed in", account.email.isEmpty ? "Yes" : account.email)
                        if let q = account.quota {
                            VStack(alignment: .leading, spacing: 8) {
                                HStack { Text("Downloads today").foregroundStyle(.white); Spacer(); Text("\(q.today) of \(q.limit)").foregroundStyle(Theme.text2) }
                                ProgressView(value: Double(q.today), total: Double(max(q.limit, 1))).tint(Theme.accent)
                            }
                        }
                        button("Sign out", role: .destructive) { account.signOut() }
                    } else {
                        Text("Sign in to search and download books.").font(.subheadline).foregroundStyle(Theme.text2)
                        Button("Sign in") { showSignIn = true }.buttonStyle(PrimaryButtonStyle())
                    }
                }

                card("Server") {
                    row("Current", account.customServer.isEmpty ? account.host : "\(account.host) (yours)")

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

                    Text("Tests every server in the list and switches to the quickest one. eLibrary also moves on by itself if a server stops working.")
                        .font(.caption).foregroundStyle(Theme.text3)

                    DisclosureGroup(isExpanded: $showOwn) {
                        VStack(alignment: .leading, spacing: 10) {
                            TextField("Your own address, e.g. z-lib.fo", text: $serverText)
                                .keyboardType(.URL).textInputAutocapitalization(.never).autocorrectionDisabled()
                                .submitLabel(.done).onSubmit { saveServer() }
                                .padding(.horizontal, 16).frame(height: 50)
                                .background(Theme.cardHi, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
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

                card("Search") {
                    Button { showFilters = true } label: {
                        HStack {
                            Text("Formats, languages and sorting").foregroundStyle(.white)
                            Spacer()
                            Text(account.filters.formats.joined(separator: ", ")).foregroundStyle(Theme.text2).lineLimit(1)
                            Image(systemName: "chevron.right").foregroundStyle(Theme.text3)
                        }
                    }.buttonStyle(.plain)
                }

                card("Reading") {
                    HStack(spacing: 12) {
                        ForEach(ReaderPrefs.Look.allCases) { l in
                            Button { prefs.look = l; prefs.save() } label: {
                                Text("Aa").font(.system(size: 18, weight: .semibold, design: .serif)).foregroundStyle(Color(l.fg))
                                    .frame(maxWidth: .infinity, minHeight: 50)
                                    .background(Color(l.bg), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                                    .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).stroke(prefs.look == l ? Theme.accent : Theme.line, lineWidth: prefs.look == l ? 2.5 : 1))
                            }.buttonStyle(.plain)
                        }
                    }
                    Picker("Layout", selection: Binding(get: { prefs.scroll }, set: { prefs.scroll = $0; prefs.save() })) {
                        Text("Pages").tag(false); Text("Scroll").tag(true)
                    }.pickerStyle(.segmented)
                    Text("Tap the Aa button while reading for fonts, size and margins.").font(.caption).foregroundStyle(Theme.text3)
                }

                card("Library") {
                    row("Books", "\(library.books.count)")
                    Text("Books live in the eLibrary folder in the Files app (On My iPhone → eLibrary → Books). Drop EPUB or PDF files there and they show up on your shelf.")
                        .font(.caption).foregroundStyle(Theme.text3)
                    button("Rescan folder") { Task { await library.rescan() } }
                }

                card("About") {
                    row("Version", Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.0")
                    Text("eLibrary is an unofficial iPhone client inspired by the zlibrary.koplugin KOReader plugin, using Z-Library's undocumented app API, which can change or stop working at any time. For educational purposes: please respect copyright and use it responsibly. Reading is powered by the Readium toolkit.")
                        .font(.caption).foregroundStyle(Theme.text3)
                }
            }
            .padding(.horizontal, 20).padding(.top, 8).padding(.bottom, 110)
        }
        .scrollIndicators(.hidden)
        .sheet(isPresented: $showSignIn) { SignInView().presentationDetents([.medium, .large]).presentationBackground(Theme.bg) }
        .sheet(isPresented: $showFilters) { FiltersView().presentationDetents([.large]).presentationBackground(Theme.bg) }
        .task { await account.refreshQuota(); serverText = account.customServer }
    }

    /// Fastest answers first; unreachable ones are summarised in one line.
    private var results: some View {
        let ok = account.serverResults.filter { $0.ms != nil }
        let down = account.serverResults.count - ok.count
        return VStack(spacing: 0) {
            ForEach(ok.prefix(6)) { r in
                Button { account.use(server: r.host) } label: {
                    HStack {
                        Image(systemName: r.host == account.host && account.customServer.isEmpty ? "checkmark.circle.fill" : "circle")
                            .foregroundStyle(r.host == account.host && account.customServer.isEmpty ? Theme.accent : Theme.text3)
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

    private func card<C: View>(_ title: String, @ViewBuilder _ content: () -> C) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(title.uppercased()).font(.caption.weight(.bold)).tracking(1).foregroundStyle(Theme.text3)
            content()
        }
        .padding(18).frame(maxWidth: .infinity, alignment: .leading)
        .background(Theme.card, in: RoundedRectangle(cornerRadius: 24, style: .continuous))
    }

    private func row(_ k: String, _ v: String) -> some View {
        HStack { Text(k).foregroundStyle(.white); Spacer(); Text(v).foregroundStyle(Theme.text2).lineLimit(1) }
    }

    private func button(_ title: String, role: ButtonRole? = nil, action: @escaping () -> Void) -> some View {
        Button(role: role, action: action) {
            Text(title).font(.headline).foregroundStyle(role == .destructive ? Theme.danger : Theme.accent).frame(maxWidth: .infinity, minHeight: 44)
        }.buttonStyle(.plain)
    }
}
