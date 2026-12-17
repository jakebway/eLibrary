import SwiftUI

/// How the reader looks. One shared setting for all books, saved between launches.
/// Optional values mean "use the book's own formatting"; once you touch a control it becomes your value.
struct ReaderPrefs: Codable, Equatable {
    enum Look: String, Codable, CaseIterable, Identifiable {
        case oled, slate, sepia, paper
        var id: String { rawValue }
        var name: String { ["oled": "OLED", "slate": "Slate", "sepia": "Sepia", "paper": "Paper"][rawValue] ?? rawValue }
        var bg: UIColor {
            switch self {
            case .oled: return .black
            case .slate: return UIColor(white: 0.11, alpha: 1)
            case .sepia: return UIColor(red: 0.96, green: 0.92, blue: 0.82, alpha: 1)
            case .paper: return .white
            }
        }
        var fg: UIColor {
            switch self {
            case .oled: return UIColor(white: 0.86, alpha: 1)
            case .slate: return UIColor(white: 0.88, alpha: 1)
            case .sepia: return UIColor(red: 0.24, green: 0.18, blue: 0.11, alpha: 1)
            case .paper: return UIColor(white: 0.1, alpha: 1)
            }
        }
        var isDark: Bool { self == .oled || self == .slate }
    }

    enum Turn: String, Codable, CaseIterable {
        case curl = "Page curl", slide = "Slide", fade = "Fade", scroll = "Scroll"
        /// Short name for the pickers (the raw value is what's saved, so it stays as it was).
        var label: String { self == .curl ? "Curl" : rawValue }
    }
    enum Align: String, Codable, CaseIterable { case start, justify, center }
    enum Columns: String, Codable, CaseIterable { case auto, one, two }

    var look: Look = .oled
    var fontSize: Double = 1.0
    var font: String = "Original"
    var turn: Turn?              // nil = the default, page curl
    var margins: Double = 1.0

    var weight: Double?
    var line: Double?
    var paragraphSpacing: Double?
    var paragraphIndent: Double?
    var letterSpacing: Double?
    var wordSpacing: Double?
    var align: Align?
    var hyphens: Bool?
    var columns: Columns?

    static let defaultLine = 1.4
    static let defaultWeight = 1.0
    static let defaultParagraphSpacing = 0.5

    /// Fonts that ship with iOS or the reader engine. Installed Google fonts are added to this list in the picker.
    static let builtInFonts = ["Original", "Georgia", "Palatino", "Athelas", "Iowan Old Style", "Seravek", "Helvetica Neue"]

    var pageTurn: Turn { turn ?? .curl }

    /// True when any text setting differs from the book's own styling.
    var overridesBook: Bool {
        font != "Original" || weight != nil || line != nil || paragraphSpacing != nil || paragraphIndent != nil
            || letterSpacing != nil || wordSpacing != nil || align != nil || hyphens != nil
    }

    /// Back to the book's own formatting (keeps theme, size and layout mode).
    mutating func resetText() {
        font = "Original"; weight = nil; line = nil; paragraphSpacing = nil; paragraphIndent = nil
        letterSpacing = nil; wordSpacing = nil; align = nil; hyphens = nil; margins = 1.0; columns = nil
    }

    static func load() -> ReaderPrefs {
        if ProcessInfo.processInfo.arguments.contains("-unevenMargins") {
            // UI test for page alignment: a margin that isn't a whole number of points, and big text for long chapters.
            var p = ReaderPrefs(); p.margins = 0.93; p.fontSize = 1.6; return p
        }
        if ProcessInfo.processInfo.arguments.contains("-freshReaderPrefs") { return ReaderPrefs() }   // UI tests start from defaults
        if let d = UserDefaults.standard.data(forKey: "readerPrefs2"), let p = try? JSONDecoder().decode(ReaderPrefs.self, from: d) { return p }
        // Carry over the theme and size from the first version of the settings.
        var p = ReaderPrefs()
        if let d = UserDefaults.standard.data(forKey: "readerPrefs"), let old = try? JSONDecoder().decode(ReaderPrefs.self, from: d) {
            p.look = old.look; p.fontSize = old.fontSize
        }
        return p
    }
    func save() { if let d = try? JSONEncoder().encode(self) { UserDefaults.standard.set(d, forKey: "readerPrefs2") } }
}

extension UIColor {
    /// "#RRGGBB" for the reader engine.
    var hex: String {
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        getRed(&r, green: &g, blue: &b, alpha: &a)
        return String(format: "#%02X%02X%02X", Int(round(r * 255)), Int(round(g * 255)), Int(round(b * 255)))
    }
}
