import Foundation

/// Reading look, shared by every book. Kept free of Readium types so SwiftUI files can use it.
struct ReaderPrefs: Codable, Equatable {
    enum Look: String, Codable, CaseIterable {
        case paper, sepia, dusk, black
        var name: String { ["paper": "Paper", "sepia": "Sepia", "dusk": "Dusk", "black": "Black"][rawValue]! }
        var bg: UInt32 { [.paper: 0xFFFFFF, .sepia: 0xF4ECD8, .dusk: 0x1C1C1E, .black: 0x000000][self]! }
        var fg: UInt32 { [.paper: 0x1A1A1A, .sepia: 0x5B4636, .dusk: 0xE6E6E6, .black: 0xC9C9C9][self]! }
        var isDark: Bool { self == .dusk || self == .black }
    }

    static let fonts: [(String?, String)] = [
        (nil, "Original"), ("Iowan Old Style", "Iowan"), ("Georgia", "Georgia"), ("Palatino", "Palatino"),
        ("Athelas", "Athelas"), ("Charter", "Charter"), ("Helvetica Neue", "Helvetica"), ("Seravek", "Seravek"),
    ]

    var look: Look = .black
    var fontSize: Double = 1.0        // 1.0 = 100%
    var font: String? = nil           // nil = the book's own font
    var lineHeight: Double = 1.5
    var margins: Double = 1.0
    var scroll: Bool = false
    var justify: Bool = true
    var publisherStyles: Bool = true  // the book's own layout; turned off as soon as spacing or fonts are customised

    static var saved: ReaderPrefs {
        get {
            guard let d = UserDefaults.standard.data(forKey: "readerPrefs"), let p = try? JSONDecoder().decode(ReaderPrefs.self, from: d) else { return ReaderPrefs() }
            return p
        }
        set { if let d = try? JSONEncoder().encode(newValue) { UserDefaults.standard.set(d, forKey: "readerPrefs") } }
    }
}

struct TOCEntry: Identifiable, Hashable {
    let id: Int
    let title: String
    let level: Int
}
