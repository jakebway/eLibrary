import SwiftUI
import ReadiumNavigator

/// How the reader looks. One shared setting for all books, saved between launches.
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

    var look: Look = .oled
    var fontSize: Double = 1.0
    var font: String = "Original"
    var scroll = false
    var lineHeight: Double = 1.5
    var margins: Double = 1.0

    static let fonts = ["Original", "Georgia", "Palatino", "Athelas", "Iowan Old Style", "Helvetica Neue"]

    static func load() -> ReaderPrefs {
        if let d = UserDefaults.standard.data(forKey: "readerPrefs"), let p = try? JSONDecoder().decode(ReaderPrefs.self, from: d) { return p }
        return ReaderPrefs()
    }
    func save() { if let d = try? JSONEncoder().encode(self) { UserDefaults.standard.set(d, forKey: "readerPrefs") } }

    func epub() -> EPUBPreferences {
        var p = EPUBPreferences.empty
        let t: ReadiumNavigator.Theme = look.isDark ? .dark : (look == .sepia ? .sepia : .light)
        p.theme = t
        p.backgroundColor = ReadiumNavigator.Color(hex: look.bg.hex)
        p.textColor = ReadiumNavigator.Color(hex: look.fg.hex)
        p.fontSize = fontSize
        p.scroll = scroll
        p.pageMargins = margins
        if font != "Original" {
            p.fontFamily = FontFamily(rawValue: font)
            p.publisherStyles = false
            p.lineHeight = lineHeight
        }
        return p
    }
}

extension UIColor {
    /// "#RRGGBB" for the reader engine.
    var hex: String {
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        getRed(&r, green: &g, blue: &b, alpha: &a)
        return String(format: "#%02X%02X%02X", Int(round(r * 255)), Int(round(g * 255)), Int(round(b * 255)))
    }
}
