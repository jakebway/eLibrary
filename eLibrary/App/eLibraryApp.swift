import SwiftUI
import PDFKit

@main
struct eLibraryApp: App {
    @StateObject private var account = Account()
    @StateObject private var library = LibraryStore()
    @StateObject private var downloads = Downloads()
    @StateObject private var fonts = FontStore()
    @StateObject private var readest = Readest()
    @Environment(\.scenePhase) private var scenePhase
    @State private var selfTest = ""

    var body: some Scene {
        WindowGroup {
            RootView()
                .environmentObject(account)
                .environmentObject(library)
                .environmentObject(downloads)
                .environmentObject(fonts)
                .environmentObject(readest)
                .preferredColorScheme(.dark)
                .tint(Theme.accent)
                .onOpenURL { url in Task { await library.importFiles([url]) } }
                .onChange(of: scenePhase) { _, phase in
                    if phase == .active {
                        Task { await library.rescan() }
                        Task { await account.keepFastest(maxAge: 600) }
                    }
                }
                .task {
                    MLPanelDetector.warmUp()
                    BrowserModel.shared.attach(library)
                    // The server test starts at once, alongside the library scan, so Discover isn't stuck on a dead server.
                    Task { await account.autoPickServer(); await account.refreshQuota() }
                    await library.rescan()
                }
                .overlay(alignment: .center) { if !selfTest.isEmpty { Text(selfTest).font(.caption.monospaced()).padding(12).background(.black.opacity(0.85)).foregroundStyle(.green) } }
                .task {
                    // UI test only: convert the test book and comic every possible way and show what came out.
                    guard ProcessInfo.processInfo.arguments.contains("-convertSelfTest") else { return }
                    try? await Task.sleep(nanoseconds: 3_000_000_000)
                    var lines: [String] = []
                    // The test files, then (one level down) whatever they turned into, so PDF and TXT inputs get covered too.
                    var queue: [(URL, String, String)] = library.books.filter { ["epub", "cbz"].contains($0.format) }
                        .map { (library.fileURL(for: $0), $0.format, $0.title) }
                    var seen = Set(queue.map(\.1))
                    while !queue.isEmpty {
                        let (file, from, title) = queue.removeFirst()
                        for to in Converter.targets(from: from) {
                            let t0 = Date()
                            do {
                                let out = try await Converter.convert(file, from: from, to: to, title: title, author: "Test")
                                if !seen.contains(to) { seen.insert(to); queue.append((out, to, title)) }
                                let kb = ComicCompressor.fileSize(out) / 1024
                                let ok: Bool = { switch to {
                                    case "epub": return (try? EPUBBook(out).spineFiles.count) ?? 0 > 0
                                    case "cbz": return ((try? ComicOpener.open(url: out))?.pageCount ?? 0) > 0
                                    case "pdf": return (PDFKit.PDFDocument(url: out)?.pageCount ?? 0) > 0
                                    default: return kb > 0 } }()
                                let pages = to == "pdf" ? " \(PDFKit.PDFDocument(url: out)?.pageCount ?? 0)p" : ""
                                lines.append("\(ok ? "OK " : "BAD") \(from)→\(to) \(kb)KB\(pages) \(String(format: "%.1fs", Date().timeIntervalSince(t0)))")
                            } catch { lines.append("ERR \(from)→\(to) \(error.localizedDescription)") }
                            selfTest = lines.joined(separator: "\n")
                        }
                    }
                    selfTest = (lines.isEmpty ? ["no books"] : lines).joined(separator: "\n") + "\nDONE"
                }
                .task {
                    // While the app is open, re-check every 15 minutes.
                    while !Task.isCancelled {
                        try? await Task.sleep(nanoseconds: 15 * 60 * 1_000_000_000)
                        await account.keepFastest(maxAge: 14 * 60)
                    }
                }
        }
    }
}
