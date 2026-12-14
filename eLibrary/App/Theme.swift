import SwiftUI

/// One place for the app's look: OLED black, soft greys and a warm amber accent.
enum Theme {
    static let accent = Color(red: 0.96, green: 0.72, blue: 0.29)
    static let bg = Color.black
    static let card = Color(white: 0.09)
    static let cardHi = Color(white: 0.14)
    static let line = Color(white: 0.2)
    static let text2 = Color(white: 0.62)
    static let text3 = Color(white: 0.42)
    static let danger = Color(red: 1.0, green: 0.38, blue: 0.36)

    /// A stable colour per book, used for generated covers when a book has no artwork.
    static func coverTint(for seed: String) -> [Color] {
        let palettes: [[Color]] = [
            [Color(red: 0.36, green: 0.22, blue: 0.14), Color(red: 0.17, green: 0.10, blue: 0.07)],
            [Color(red: 0.14, green: 0.25, blue: 0.36), Color(red: 0.06, green: 0.11, blue: 0.18)],
            [Color(red: 0.20, green: 0.31, blue: 0.20), Color(red: 0.08, green: 0.14, blue: 0.09)],
            [Color(red: 0.34, green: 0.16, blue: 0.24), Color(red: 0.15, green: 0.06, blue: 0.11)],
            [Color(red: 0.29, green: 0.25, blue: 0.13), Color(red: 0.13, green: 0.11, blue: 0.05)],
        ]
        var h = 0
        for u in seed.unicodeScalars { h = (h &* 31 &+ Int(u.value)) & 0x7fffffff }
        return palettes[h % palettes.count]
    }
}

struct PrimaryButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.headline)
            .foregroundStyle(.black)
            .frame(maxWidth: .infinity, minHeight: 52)
            .background(Theme.accent.opacity(configuration.isPressed ? 0.75 : 1), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
    }
}

struct SecondaryButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.headline)
            .foregroundStyle(.white)
            .frame(maxWidth: .infinity, minHeight: 52)
            .background(Theme.cardHi.opacity(configuration.isPressed ? 0.7 : 1), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
    }
}
