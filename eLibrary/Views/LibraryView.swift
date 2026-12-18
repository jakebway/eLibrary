import SwiftUI
import UniformTypeIdentifiers

struct LibraryView: View {
    @EnvironmentObject var library: LibraryStore
    @EnvironmentObject var readest: Readest
    @State private var showReadest = false
    @State private var showZLibrary = false
    let openBook: (LocalBook) -> Void
    let goDiscover: () -> Void

    enum Filter: String, CaseIterable { case all = "All", reading = "Reading", unread = "Unread", finished = "Finished", books = "Books", comics = "Comics" }
    @State private var filter: Filter = .all
    /// The collection being shown, if any (picking one replaces the filter above).
    @State private var collectionID: String?
    @State private var showNameAlert = false
    @State private var nameText = ""
    @State private var nameTarget: NameTarget = .new(nil)
    enum NameTarget { case new(String?), rename(String), newForSelection }
    @State private var selecting = false
    /// Grid of covers, or a list with titles and progress (Apple Books and Kindle offer both).
    @AppStorage("libraryList") private var listLayout = false
    /// The collection whose "Add or remove books" list is open.
    @State private var editingCollection: BookCollection?
    @State private var toast: String?

    private func flash(_ text: String) {
        withAnimation(.snappy) { toast = text }
        Task { try? await Task.sleep(nanoseconds: 2_200_000_000); withAnimation(.snappy) { toast = nil } }
    }
    @State private var selected = Set<String>()
    @State private var confirmDeleteSelected = false
    @Environment(\.sideInset) private var side
    @State private var query = ""
    @Environment(\.stripInset) private var strip

    /// Ways to re-arrange the whole shelf in one go. Picking one rewrites the library's order once; after that the
    /// shelf stays as it is (new downloads on top) until you drag covers or pick another.
    enum Sort: String, CaseIterable { case recent = "Recently Read", added = "Recently Added", title = "Title", author = "Author", progress = "Progress" }

    private func arranged(_ list: [LocalBook], by sort: Sort) -> [LocalBook] {
        switch sort {
        case .recent: return list.sorted { ($0.lastOpened ?? $0.addedAt) > ($1.lastOpened ?? $1.addedAt) }
        case .added: return list.sorted { $0.addedAt > $1.addedAt }
        case .title: return list.sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
        case .author: return list.sorted { $0.author == $1.author ? $0.title.localizedStandardCompare($1.title) == .orderedAscending : $0.author.localizedStandardCompare($1.author) == .orderedAscending }
        case .progress: return list.sorted { $0.progress > $1.progress }
        }
    }

    /// The shelf's order: the saved one, with anything not in it yet (new downloads) on top, newest first.
    private func sorted(_ list: [LocalBook]) -> [LocalBook] {
        let pos = Dictionary(uniqueKeysWithValues: library.manualOrder.enumerated().map { ($1, $0) })
        return list.sorted {
            switch (pos[$0.id], pos[$1.id]) {
            case let (a?, b?): return a < b
            case (nil, _?): return true
            case (_?, nil): return false
            default: return $0.addedAt > $1.addedAt
            }
        }
    }
    @State private var toDelete: LocalBook?
    @State private var dragging: LocalBook?
    /// True only while drag events are actually arriving, so a lift that turned into a menu (or a cancelled drag)
    /// can't leave a cover stuck faded.
    @State private var dragLive = false
    @State private var dragReset: Task<Void, Never>?

    private func dragTick() {
        dragLive = true
        dragReset?.cancel()
        dragReset = Task {
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            if !Task.isCancelled { dragLive = false; dragging = nil }
        }
    }
    private func dragEnd() { dragReset?.cancel(); dragLive = false; dragging = nil }
    @State private var shareItem: URL?
    @State private var notReadable: LocalBook?

    private var alertTitle: String {
        if case .rename = nameTarget { return "Rename collection" }
        return "New collection"
    }

    private func saveName() {
        switch nameTarget {
        case .new(let bookID):
            if let id = library.createCollection(nameText, with: bookID), bookID == nil { withAnimation(.snappy) { collectionID = id; filter = .all } }
        case .rename(let id): library.renameCollection(id, to: nameText)
        case .newForSelection:
            if let id = library.createCollection(nameText) {
                for b in selected { library.addToCollection(b, id) }
                flash("Added \(selected.count) to \(nameText.trimmingCharacters(in: .whitespaces))")
            }
            toggleSelecting()
        }
    }

    private var searching: Bool { !query.trimmingCharacters(in: .whitespaces).isEmpty }

    private var shown: [LocalBook] {
        let q = query.trimmingCharacters(in: .whitespaces)
        let base = sorted(filtered)
        guard !q.isEmpty else { return base }
        return base.filter { $0.title.localizedCaseInsensitiveContains(q) || $0.author.localizedCaseInsensitiveContains(q) }
    }

    private var currentCollection: BookCollection? { collectionID.flatMap { id in library.collections.first { $0.id == id } } }

    private var filtered: [LocalBook] {
        if let c = currentCollection {
            let ids = Set(c.bookIDs)
            return library.books.filter { ids.contains($0.id) }
        }
        switch filter {
        case .all: return library.books
        case .books: return library.books.filter { !$0.isComic }
        case .reading: return library.books.filter(\.started)
        case .unread: return library.books.filter { !$0.started && !$0.finished }
        case .finished: return library.books.filter(\.finished)
        case .comics: return library.books.filter(\.isComic)
        }
    }

    /// Books you're partway through, most recently opened first.
    private var recent: [LocalBook] {
        library.books.filter { $0.started && !$0.finished && $0.readable && $0.hiddenFromRecents != true }
            .sorted { ($0.lastOpened ?? .distantPast) > ($1.lastOpened ?? .distantPast) }
            .prefix(6).map { $0 }
    }

    var body: some View {
        ScrollViewReader { proxy in
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                PageHeader(title: "Library") {
                    if library.importing > 0 { ProgressView().tint(Theme.accent) }
                }
                .id(scrollTopID)
                sourcesRow.padding(.trailing, strip)

                if library.books.isEmpty {
                    emptyState
                } else {
                    searchField.padding(.trailing, strip)       // clear of the status widget; everything below runs full width
                    if !recent.isEmpty, filter == .all, collectionID == nil, !searching { continueShelf }
                    chips
                    if let c = currentCollection, !searching { collectionHeader(c) }
                    if shown.isEmpty {
                        VStack(spacing: 16) {
                            EmptyState(icon: searching ? "text.magnifyingglass" : (currentCollection != nil ? "folder" : "books.vertical"),
                                       title: searching ? "No matches" : (currentCollection != nil ? "This collection is empty" : "Nothing here yet"),
                                       message: searching ? "Nothing on your shelf matches \u{201C}\(query)\u{201D}."
                                           : (currentCollection != nil ? "Pick books from your shelf to put in it." : "Books you add will show up here."))
                            if let c = currentCollection, !searching {
                                Button("Add books") { editingCollection = c }.buttonStyle(PrimaryButtonStyle()).frame(maxWidth: 260)
                            }
                        }
                        .frame(maxWidth: .infinity).padding(.top, 30)
                    } else if listLayout {
                        list
                    } else {
                        grid
                    }
                }
            }
            .padding(.horizontal, 20)
            .padding(.top, 8)
            .padding(.bottom, 30)
        }
        .scrollIndicators(.hidden)
        .scrollsToTopOnReselect(proxy)
        }
        .fullScreenCover(isPresented: $showZLibrary) {
            ZLibraryLibraryView(openBook: openBook).background(Theme.bg.ignoresSafeArea())
        }
        .fullScreenCover(isPresented: $showReadest) {
            ReadestView().background(Theme.bg.ignoresSafeArea())
        }
        .sheet(item: $editingCollection) { c in
            CollectionPicker(collectionID: c.id).environmentObject(library).presentationDetents([.large]).presentationBackground(Theme.bg)
        }
        .overlay(alignment: .bottom) {
            if let t = toast {
                Text(t).font(.subheadline.weight(.semibold)).foregroundStyle(.white)
                    .padding(.horizontal, 16).padding(.vertical, 10)
                    .background(Color(white: 0.16).opacity(0.97), in: Capsule()).glass(Capsule())
                    .padding(.bottom, 24).padding(.trailing, strip + side)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .safeAreaInset(edge: .bottom) { if selecting { selectionBar.transition(.move(edge: .bottom).combined(with: .opacity)) } }
        .confirmationDialog("Delete \(selected.count) book\(selected.count == 1 ? "" : "s")?", isPresented: $confirmDeleteSelected, titleVisibility: .visible) {
            Button("Delete from device", role: .destructive) {
                for b in library.books where selected.contains(b.id) { library.delete(b) }
                toggleSelecting()
            }
        }
        .alert("Readest", isPresented: Binding(get: { readest.uploadNotice != nil }, set: { if !$0 { readest.uploadNotice = nil } })) {
            Button("OK") {}
        } message: { Text(readest.uploadNotice ?? "") }
        .alert(alertTitle, isPresented: $showNameAlert) {
            TextField("Name", text: $nameText)
            Button("Save") { saveName() }
            Button("Cancel", role: .cancel) {}
        }
        .hidesChromeOnScroll()
        .confirmationDialog("Delete this book?", isPresented: Binding(get: { toDelete != nil }, set: { if !$0 { toDelete = nil } }), titleVisibility: .visible) {
            Button("Delete from device", role: .destructive) { if let b = toDelete { library.delete(b) }; toDelete = nil }
        } message: { Text(toDelete?.title ?? "") }
        .alert("Can't open this format", isPresented: Binding(get: { notReadable != nil }, set: { if !$0 { notReadable = nil } })) {
            Button("OK", role: .cancel) {}
        } message: { Text("eLibrary reads EPUB, PDF and comics (CBZ, CBR, CB7). Search for the EPUB version of this book, or share the file to another reader.") }
        .sheet(item: $shareItem) { url in ShareSheet(url: url) }
        .alert("Conversion failed", isPresented: Binding(get: { library.convertError != nil }, set: { if !$0 { library.convertError = nil } })) {
            Button("OK", role: .cancel) {}
        } message: { Text(library.convertError ?? "") }
    }

    private func addFromFiles() {
        FilePicker.present(types: LibraryStore.pickerTypes, multiple: true) { urls in
            Task { await library.importFiles(urls) }
        }
    }

    private func tap(_ b: LocalBook) { b.readable ? openBook(b) : (notReadable = b) }

    private var emptyState: some View {
        VStack(spacing: 22) {
            Spacer(minLength: 60)
            EmptyState(icon: "books.vertical", title: "Your shelf is empty",
                       message: "Add books and comics from Files, or find books on Discover and download them straight to this shelf.")
            VStack(spacing: 10) {
                Button("Find books online", action: goDiscover).buttonStyle(PrimaryButtonStyle())
                Button("Add from Files", action: addFromFiles).buttonStyle(SecondaryButtonStyle())
            }
            .frame(maxWidth: 340)
        }
        .frame(maxWidth: .infinity)
    }

    private var continueShelf: some View {
        VStack(alignment: .leading, spacing: 12) {
            SectionTitle(text: "Continue reading")
            ScrollView(.horizontal) {
                HStack(spacing: 12) {
                    ForEach(recent) { b in
                        continueCard(b)
                            .containerRelativeFrame(.horizontal) { w, _ in recent.count == 1 ? w : w * 0.86 }
                    }
                }
                .scrollTargetLayout()
            }
            .scrollIndicators(.hidden)
            .scrollTargetBehavior(.viewAligned)
        }
    }

    private func continueCard(_ b: LocalBook) -> some View {
        Button { tap(b) } label: {
            HStack(spacing: 16) {
                LocalCover(book: b).frame(width: 84)
                VStack(alignment: .leading, spacing: 6) {
                    Text(b.title).font(.headline).foregroundStyle(.white).lineLimit(2).multilineTextAlignment(.leading)
                    if !b.author.isEmpty { Text(b.author).font(.subheadline).foregroundStyle(Theme.text2).lineLimit(1) }
                    Spacer(minLength: 4)
                    ProgressView(value: b.progress).tint(Theme.accent)
                    Text(cardStatus(b)).font(.caption).foregroundStyle(Theme.text3).lineLimit(1)
                }
                Spacer(minLength: 0)
            }
            .padding(14)
            .frame(maxWidth: .infinity, minHeight: 140, alignment: .leading)
            .background(Theme.card, in: RoundedRectangle(cornerRadius: Theme.cardRadius, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: Theme.cardRadius, style: .continuous).stroke(Theme.line, lineWidth: 0.5))
        }
        .buttonStyle(.plain)
        .contextMenu {
            Button { withAnimation(.snappy) { library.hideFromRecents(b.id) } } label: { Label("Remove from Continue Reading", systemImage: "minus.circle") }
        }
    }

    /// "42% · 35 min read" once you have some reading time on it.
    private func cardStatus(_ b: LocalBook) -> String {
        var parts = ["\(Int(b.progress * 100))%"]
        if let read = b.readSeconds, read >= 60 { parts.append(ReadTime.text(read) + " read") }
        return parts.joined(separator: " · ")
    }

    private var searchField: some View {
        HStack(spacing: 10) {
            SearchField(prompt: "Search your library", text: $query)
            Button { toggleSelecting() } label: {
                FieldIconButton(active: selecting) { Image(systemName: selecting ? "xmark" : "checkmark.circle") }
            }
            .buttonStyle(.plain)
            .accessibilityLabel(selecting ? "Done selecting" : "Select books")
        }
    }

    /// Where books come from: this device's Files, your Z-Library account, and (if connected) your Readest cloud.
    private var sourcesRow: some View {
        HStack(spacing: 10) {
            Button { addFromFiles() } label: { chipLabel("Files", icon: "doc.badge.plus") }
                .buttonStyle(.plain).accessibilityLabel("Add from Files")
            // One cloud button: choose where to get books from.
            Menu {
                Button { showZLibrary = true } label: { Label("Z-Library", systemImage: "books.vertical") }
                if readest.signedIn { Button { showReadest = true } label: { Label("Readest", systemImage: "arrow.down.circle") } }
            } label: { chipLabel("Cloud", icon: "icloud.and.arrow.down") }
            .buttonStyle(.plain).accessibilityLabel("Get books from the cloud")
        }
    }

    private func chipLabel(_ title: String, icon: String) -> some View {
        HStack(spacing: 6) {
            Image(systemName: icon).font(.system(size: 13, weight: .bold)).foregroundStyle(Theme.accent)
            Text(title).font(.footnote.weight(.semibold)).foregroundStyle(.white).lineLimit(1).minimumScaleFactor(0.8)
        }
        .frame(maxWidth: .infinity).frame(height: Theme.controlHeight)
        .background(Theme.card, in: Capsule())
        .contentShape(Capsule())
    }

    /// "Books" and "Comics" only show up once there are comics on the shelf.
    private var chips: some View {
        VStack(alignment: .leading, spacing: 10) {
            ScrollView(.horizontal) {
                HStack(spacing: 8) {
                    Menu {
                        Section("Show as") {
                            Picker("Show as", selection: Binding(get: { listLayout }, set: { v in withAnimation(.snappy) { listLayout = v } })) {
                                Label("Grid", systemImage: "square.grid.2x2").tag(false)
                                Label("List", systemImage: "list.bullet").tag(true)
                            }
                        }
                        Section("Arrange the shelf by") {
                            ForEach(Sort.allCases, id: \.self) { opt in
                                Button(opt.rawValue) { withAnimation(.spring(response: 0.4, dampingFraction: 0.85)) { library.setOrder(arranged(library.books, by: opt).map(\.id)) } }
                            }
                        }
                    } label: {
                        Image(systemName: "arrow.up.arrow.down").font(.system(size: 14, weight: .bold)).foregroundStyle(.white)
                            .padding(.horizontal, 14).padding(.vertical, 9).background(Theme.cardHi, in: Capsule())
                    }
                    .accessibilityLabel("Arrange and view")
                    ForEach(Filter.allCases.filter { ($0 != .comics && $0 != .books) || library.books.contains(where: \.isComic) }, id: \.self) { f in
                        Button { withAnimation(.snappy) { filter = f; collectionID = nil } } label: { Chip(text: f.rawValue, selected: collectionID == nil && filter == f) }.buttonStyle(.plain)
                    }
                }
            }
            .scrollIndicators(.hidden)
            collectionsRow
        }
    }

    /// Your collections get a row of their own so they are always one tap away.
    private var collectionsRow: some View {
        ScrollView(.horizontal) {
            HStack(spacing: 8) {
                Image(systemName: "folder").font(.system(size: 14, weight: .semibold)).foregroundStyle(Theme.text3)
                ForEach(library.collections) { c in
                    Button { withAnimation(.snappy) { collectionID = collectionID == c.id ? nil : c.id; filter = .all } } label: {
                        Chip(text: c.name, selected: collectionID == c.id)
                    }
                    .buttonStyle(.plain)
                    .contextMenu {
                        Button { editingCollection = c } label: { Label("Add or remove books", systemImage: "checklist") }
                        Button { nameTarget = .rename(c.id); nameText = c.name; showNameAlert = true } label: { Label("Rename", systemImage: "pencil") }
                        Button(role: .destructive) {
                            if collectionID == c.id { collectionID = nil }
                            library.deleteCollection(c.id)
                        } label: { Label("Delete collection", systemImage: "trash") }
                    }
                    // Drop a book you are dragging onto a collection to put it in.
                    .onDrop(of: [.text], isTargeted: nil) { providers, _ in
                        guard let p = providers.first else { return false }
                        _ = p.loadObject(ofClass: NSString.self) { obj, _ in
                            guard let ns = obj as? NSString else { return }
                            let id = ns as String
                            DispatchQueue.main.async { library.addToCollection(id, c.id); dragEnd() }
                        }
                        return true
                    }
                }
                Button { nameTarget = .new(nil); nameText = ""; showNameAlert = true } label: { Chip(text: library.collections.isEmpty ? "New collection" : "New", icon: "plus") }
                    .buttonStyle(.plain).accessibilityLabel("New collection")
            }
        }
        .scrollIndicators(.hidden)
    }

    // MARK: Selecting

    private func toggleSelecting() {
        withAnimation(.snappy) { selecting.toggle(); selected = [] }
    }

    private func toggleSelect(_ b: LocalBook) {
        if selected.contains(b.id) { selected.remove(b.id) } else { selected.insert(b.id) }
    }

    private var selectionBar: some View {
        let ids = selected
        return HStack(spacing: 8) {
            Text(ids.isEmpty ? "Select books" : "\(ids.count) selected").font(.subheadline.weight(.semibold)).foregroundStyle(.white).lineLimit(1)
            Spacer(minLength: 4)
            Button { selected = Set(shown.map(\.id)) } label: { barLabel("checkmark.circle") }.accessibilityLabel("Select all")
            Menu {
                ForEach(library.collections) { c in
                    let all = !ids.isEmpty && ids.allSatisfy { c.bookIDs.contains($0) }
                    Button {
                        for id in ids { all ? library.removeFromCollection(id, c.id) : library.addToCollection(id, c.id) }
                        flash(all ? "Removed \(ids.count) from \(c.name)" : "Added \(ids.count) to \(c.name)")
                        toggleSelecting()
                    } label: { Label(c.name, systemImage: all ? "checkmark" : "folder") }
                }
                Button { nameTarget = .newForSelection; nameText = ""; showNameAlert = true } label: { Label("New collection\u{2026}", systemImage: "plus") }
            } label: { barLabel("folder.badge.plus") }
                .disabled(ids.isEmpty).accessibilityLabel("Add to collection")
            let allDone = !ids.isEmpty && library.books.filter { ids.contains($0.id) }.allSatisfy(\.finished)
            Button {
                for id in ids { library.setFinished(id, !allDone) }
                flash(allDone ? "Marked \(ids.count) as unread" : "Marked \(ids.count) as finished")
            } label: { barLabel(allDone ? "arrow.uturn.backward.circle" : "checkmark.seal") }
                .disabled(ids.isEmpty).accessibilityLabel(allDone ? "Mark as unread" : "Mark finished")
            Button { confirmDeleteSelected = true } label: { barLabel("trash", tint: Theme.danger) }
                .disabled(ids.isEmpty).accessibilityLabel("Delete")
            Button { toggleSelecting() } label: { Text("Done").font(.subheadline.weight(.bold)).foregroundStyle(.black).padding(.horizontal, 14).frame(height: 36).background(Theme.accent, in: Capsule()) }
        }
        .padding(.horizontal, 14).padding(.vertical, 8)
        .background(Color(white: 0.12).opacity(0.96), in: Capsule())
        .glass(Capsule())
        .padding(.leading, 12).padding(.trailing, 12 + strip + side).padding(.bottom, 8)
    }

    private func barLabel(_ icon: String, tint: Color = .white) -> some View {
        Image(systemName: icon).font(.system(size: 16, weight: .semibold)).foregroundStyle(tint).frame(width: 36, height: 36).background(Theme.cardHi, in: Circle())
    }

    private var grid: some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 88, maximum: 150), spacing: 14, alignment: .top)], spacing: 20) {
            ForEach(shown) { b in
                Button { selecting ? toggleSelect(b) : tap(b) } label: {
                    VStack(alignment: .leading, spacing: 8) {
                        cover(b)
                        Text(b.title).font(.footnote.weight(.semibold)).foregroundStyle(.white).lineLimit(2).multilineTextAlignment(.leading)
                        if !b.author.isEmpty { Text(b.author).font(.caption).foregroundStyle(Theme.text3).lineLimit(1) }
                    }
                }
                .buttonStyle(.plain)
                .modifier(BookInteractions(b: b, view: self))
            }
        }
        .animation(.spring(response: 0.35, dampingFraction: 0.85), value: library.manualOrder)
        .onDrop(of: [.text], delegate: EndDrag(tick: dragTick, end: dragEnd))
    }

    /// Rows with the cover, title, author and where you are: easier to scan in a big library.
    private var list: some View {
        LazyVStack(spacing: 0) {
            ForEach(shown) { b in
                Button { selecting ? toggleSelect(b) : tap(b) } label: {
                    HStack(spacing: 14) {
                        cover(b, small: true).frame(width: 52)
                        VStack(alignment: .leading, spacing: 4) {
                            Text(b.title).font(.subheadline.weight(.semibold)).foregroundStyle(.white).lineLimit(2).multilineTextAlignment(.leading)
                            if !b.author.isEmpty { Text(b.author).font(.caption).foregroundStyle(Theme.text2).lineLimit(1) }
                            Text(rowStatus(b)).font(.caption2.weight(.semibold)).foregroundStyle(b.finished ? Theme.accent : Theme.text3)
                        }
                        Spacer(minLength: 8)
                        if selecting {
                            Image(systemName: selected.contains(b.id) ? "checkmark.circle.fill" : "circle")
                                .font(.system(size: 22)).foregroundStyle(selected.contains(b.id) ? Theme.accent : Theme.text3)
                        }
                    }
                    .padding(.vertical, 10)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .modifier(BookInteractions(b: b, view: self))
                Divider().overlay(Theme.line)
            }
        }
        .animation(.spring(response: 0.35, dampingFraction: 0.85), value: library.manualOrder)
        .onDrop(of: [.text], delegate: EndDrag(tick: dragTick, end: dragEnd))
    }

    private func rowStatus(_ b: LocalBook) -> String {
        if b.finished { return "Finished" }
        if !b.readable { return b.format.uppercased() }
        if b.started { return "\(Int(b.progress * 100))%" + (b.isComic ? "" : " read") }
        return b.isComic ? "Comic \u{00B7} New" : "New"
    }

    /// The cover with everything drawn over it: progress, conversion, upload, selection, finished.
    @ViewBuilder fileprivate func cover(_ b: LocalBook, small: Bool = false) -> some View {
        LocalCover(book: b)
            .overlay(alignment: .bottom) {
                if b.started, !small { ProgressView(value: b.progress).tint(Theme.accent).padding(8) }
            }
            .overlay {
                if small, library.converting[b.id] != nil || readest.uploading.contains(b.id) {
                    ProgressView().tint(.white).padding(8).background(.black.opacity(0.5), in: Circle())
                } else if let f = library.converting[b.id] {
                    VStack(spacing: 6) {
                        ProgressView().tint(.white)
                        Text("To \(f.uppercased())…").font(.caption2.weight(.bold)).foregroundStyle(.white)
                    }
                    .padding(10).glass(RoundedRectangle(cornerRadius: Theme.tileRadius, style: .continuous))
                }
            }
            .overlay {
                if !small, readest.uploading.contains(b.id) {
                    VStack(spacing: 6) {
                        ProgressView().tint(.white)
                        Text("Uploading\u{2026}").font(.caption2.weight(.bold)).foregroundStyle(.white)
                    }
                    .padding(10).glass(RoundedRectangle(cornerRadius: Theme.tileRadius, style: .continuous))
                }
            }
            .overlay(alignment: .topLeading) {
                if selecting, !small {
                    Image(systemName: selected.contains(b.id) ? "checkmark.circle.fill" : "circle")
                        .font(.system(size: 22)).foregroundStyle(selected.contains(b.id) ? Theme.accent : .white)
                        .background(Circle().fill(.black.opacity(0.35))).padding(6)
                }
            }
            .overlay { if selecting && !small && selected.contains(b.id) { RoundedRectangle(cornerRadius: 8, style: .continuous).stroke(Theme.accent, lineWidth: 3) } }
            .overlay(alignment: .topTrailing) {
                if b.finished { Image(systemName: "checkmark.circle.fill").foregroundStyle(Theme.accent).padding(6).shadow(radius: 3) }
                else if !b.readable { Text(b.format.uppercased()).font(.system(size: 9, weight: .heavy)).padding(.horizontal, 5).padding(.vertical, 2).background(.black.opacity(0.7), in: Capsule()).padding(6) }
            }
    }

    /// The menu you get by holding a book.
    @ViewBuilder fileprivate func bookMenu(_ b: LocalBook) -> some View {
        
            Button { tap(b) } label: { Label("Open", systemImage: "book") }
            Button { withAnimation(.snappy) { selecting = true; selected = [b.id] } } label: { Label("Select", systemImage: "checkmark.circle") }
            Button { library.setFinished(b.id, !b.finished) } label: {
                Label(b.finished ? "Mark as unread" : "Mark as finished", systemImage: b.finished ? "arrow.uturn.backward" : "checkmark.circle")
            }
            if b.format.lowercased() == "pdf" {
                Button { library.setReadAsComic(b.id, !(b.readAsComic ?? false)) } label: {
                    Label(b.readAsComic == true ? "Read as Book" : "Read as Comic", systemImage: b.readAsComic == true ? "book" : "rectangle.split.2x2")
                }
            }
            let targets = Converter.targets(from: b.format)
            if !targets.isEmpty, library.converting[b.id] == nil {
                Menu {
                    ForEach(targets, id: \.self) { f in
                        Button(f.uppercased()) { library.convert(b, to: f) }
                    }
                } label: { Label("Convert", systemImage: "arrow.triangle.2.circlepath") }
            }
            Menu {
                ForEach(library.collections) { c in
                    Button { library.toggleInCollection(b.id, c.id) } label: {
                        Label(c.name, systemImage: c.bookIDs.contains(b.id) ? "checkmark" : "folder")
                    }
                }
                Button { nameTarget = .new(b.id); nameText = ""; showNameAlert = true } label: { Label("New collection\u{2026}", systemImage: "plus") }
            } label: { Label("Collections", systemImage: "folder.badge.plus") }
            if let c = currentCollection {
                Button { library.removeFromCollection(b.id, c.id) } label: { Label("Remove from \(c.name)", systemImage: "folder.badge.minus") }
            }
            if readest.signedIn, Readest.uploadable.contains(b.format.lowercased()), !readest.uploading.contains(b.id) {
                Button { readest.upload(b, file: library.fileURL(for: b), cover: library.cover(for: b)) } label: {
                    Label("Upload to Readest", systemImage: "icloud.and.arrow.up")
                }
            }
            Button { shareItem = library.fileURL(for: b) } label: { Label("Share file", systemImage: "square.and.arrow.up") }
            Divider()
            Button(role: .destructive) { toDelete = b } label: { Label("Delete", systemImage: "trash") }
        
    }

    /// Hold a cover and move: it lifts, fades, and the others slide aside. Holding still opens the menu.
    fileprivate struct BookInteractions: ViewModifier {
        let b: LocalBook
        let view: LibraryView
        func body(content: Content) -> some View {
            content
                .contextMenu { view.bookMenu(b) }
                .opacity(view.dragLive && view.dragging?.id == b.id ? 0.3 : 1)
                .scaleEffect(view.dragLive && view.dragging?.id == b.id ? 0.96 : 1)
                .onDrag {
                    view.dragging = b
                    view.dragTick()
                    return NSItemProvider(object: b.id as NSString)
                } preview: {
                    LocalCover(book: b).frame(width: 110).environmentObject(view.library)
                }
                .onDrop(of: [.text], delegate: ReorderDrop(target: b, dragging: view.$dragging, library: view.library, tick: view.dragTick, end: view.dragEnd,
                                                           visible: { view.sorted(view.library.books).map(\.id) }))
        }
    }

    /// Shown above the books while a collection is open: its name, size and what you can do with it.
    private func collectionHeader(_ c: BookCollection) -> some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text(c.name).font(.title3.weight(.bold)).foregroundStyle(.white).lineLimit(1)
                Text("\(shown.count) \(shown.count == 1 ? "book" : "books")").font(.caption).foregroundStyle(Theme.text3)
            }
            Spacer(minLength: 8)
            Button { editingCollection = c } label: {
                Label("Add books", systemImage: "plus").font(.subheadline.weight(.semibold)).foregroundStyle(.black)
                    .padding(.horizontal, 14).frame(height: 36).background(Theme.accent, in: Capsule())
            }
            .buttonStyle(.plain)
            Menu {
                Button { nameTarget = .rename(c.id); nameText = c.name; showNameAlert = true } label: { Label("Rename", systemImage: "pencil") }
                Button(role: .destructive) { withAnimation(.snappy) { collectionID = nil }; library.deleteCollection(c.id) } label: {
                    Label("Delete collection", systemImage: "trash")
                }
            } label: {
                Image(systemName: "ellipsis").font(.system(size: 16, weight: .bold)).foregroundStyle(.white)
                    .frame(width: 36, height: 36).background(Theme.cardHi, in: Circle())
            }
            .accessibilityLabel("Collection options")
        }
        .padding(.trailing, side)
    }
}

extension URL: @retroactive Identifiable { public var id: String { absoluteString } }

struct ShareSheet: UIViewControllerRepresentable {
    let url: URL
    func makeUIViewController(context: Context) -> UIActivityViewController { UIActivityViewController(activityItems: [url], applicationActivities: nil) }
    func updateUIViewController(_ vc: UIActivityViewController, context: Context) {}
}


/// Moves the dragged book into the slot it is held over, so the others slide out of the way as you go.
private struct ReorderDrop: DropDelegate {
    let target: LocalBook
    @Binding var dragging: LocalBook?
    let library: LibraryStore
    let tick: () -> Void
    let end: () -> Void
    let visible: () -> [String]

    func dropEntered(info: DropInfo) {
        tick()
        guard let d = dragging, d.id != target.id else { return }
        library.seedManualOrder(visible())
        withAnimation(.spring(response: 0.35, dampingFraction: 0.85)) { library.moveInOrder(d.id, to: target.id) }
    }
    func dropUpdated(info: DropInfo) -> DropProposal? { tick(); return DropProposal(operation: .move) }
    func performDrop(info: DropInfo) -> Bool { end(); return true }
}

/// Dropping in a gap (or anywhere else on the shelf) just ends the drag.
private struct EndDrag: DropDelegate {
    let tick: () -> Void
    let end: () -> Void
    func dropUpdated(info: DropInfo) -> DropProposal? { tick(); return DropProposal(operation: .move) }
    func dropExited(info: DropInfo) { end() }
    func performDrop(info: DropInfo) -> Bool { end(); return true }
}
