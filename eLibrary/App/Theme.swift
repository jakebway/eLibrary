import SwiftUI

/// One place for the app's look: OLED black, soft greys and a warm orange accent (the colour of the book icon).
/// Width of the system's trailing strip on the folded iPhone Duo (status widget and camera), or 0 on other screens.
/// Pages draw under it; only what sits near the status widget steps around it.
private struct StripInsetKey: EnvironmentKey { static let defaultValue: CGFloat = 0 }
extension EnvironmentValues {
    var stripInset: CGFloat {
        get { self[StripInsetKey.self] }
        set { self[StripInsetKey.self] = newValue }
    }
}

/// How far the middle of the system's status widget sits from the screen's trailing edge on the folded iPhone Duo
/// (measured from screenshots). The side pill and the browser's control pill centre on this line so all three line up.
let duoWidgetCenter: CGFloat = 48

/// Room the floating side pill (and Settings' stat circles) take on the unfolded Duo, where it sits over the page.
/// Pages that must not run under it (Settings) keep this much clear on the trailing edge. 0 everywhere else.
private struct SideInsetKey: EnvironmentKey { static let defaultValue: CGFloat = 0 }
extension EnvironmentValues {
    var sideInset: CGFloat {
        get { self[SideInsetKey.self] }
        set { self[SideInsetKey.self] = newValue }
    }
}

/// Tabs stay alive while another one shows (like Apple Books and Kindle, so search text and scroll position survive a
/// switch). `tabActive` is false for the ones out of sight, so they don't react to scrolling or layout changes.
private struct TabActiveKey: EnvironmentKey { static let defaultValue = true }
/// Goes up each time the tab you're already on is tapped again: the page scrolls back to the top.
private struct ReselectKey: EnvironmentKey { static let defaultValue = 0 }
extension EnvironmentValues {
    var tabActive: Bool {
        get { self[TabActiveKey.self] }
        set { self[TabActiveKey.self] = newValue }
    }
    var reselect: Int {
        get { self[ReselectKey.self] }
        set { self[ReselectKey.self] = newValue }
    }
}

/// Scrolls the page to its top when its tab is tapped again. The page marks its top with `.id(scrollTopID)`.
let scrollTopID = "page-top"
private struct ScrollsToTopOnReselect: ViewModifier {
    @Environment(\.reselect) private var reselect
    let proxy: ScrollViewProxy
    let id: String
    func body(content: Content) -> some View {
        content.onChange(of: reselect) { _, _ in withAnimation(.snappy) { proxy.scrollTo(id, anchor: .top) } }
    }
}
extension View {
    func scrollsToTopOnReselect(_ proxy: ScrollViewProxy, id: String = scrollTopID) -> some View {
        modifier(ScrollsToTopOnReselect(proxy: proxy, id: id))
    }
}

enum Theme {
    static let accent = Color(red: 1.0, green: 0.42, blue: 0.17)
    /// Height of buttons and text fields. 44pt is Apple's minimum touch target (Human Interface Guidelines), so nothing needs to be bigger.
    static let controlHeight: CGFloat = 44
    /// Small pills that sit inside a row (Get on a search result, Install on a font). Still easy to hit inside a 44pt+ row.
    static let smallControlHeight: CGFloat = 34
    /// Cards and rows on the dark pages.
    static let cardRadius: CGFloat = 20
    /// Small tiles: facts, text fields, banners, theme swatches.
    static let tileRadius: CGFloat = 16
    /// Floating glass panels in the readers.
    static let panelRadius: CGFloat = 28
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
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(.black)
            .frame(maxWidth: .infinity, minHeight: Theme.controlHeight)
            .background(Theme.accent.opacity(configuration.isPressed ? 0.75 : 1), in: Capsule())
    }
}

struct SecondaryButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(.white)
            .frame(maxWidth: .infinity, minHeight: Theme.controlHeight)
            .background(Theme.cardHi.opacity(configuration.isPressed ? 0.7 : 1), in: Capsule())
    }
}

// MARK: - Liquid Glass

extension View {
    /// iOS 26+/27 Liquid Glass, with a frosted-material fallback on older systems.
    @ViewBuilder
    func glass<S: Shape>(_ shape: S, tint: Color? = nil, interactive: Bool = false) -> some View {
        if #available(iOS 26.0, *) {
            let base: Glass = {
                var g = Glass.regular
                if let tint { g = g.tint(tint) }
                if interactive { g = g.interactive() }
                return g
            }()
            self.glassEffect(base, in: shape)
        } else {
            self.background(.ultraThinMaterial, in: shape)
                .overlay(shape.stroke(Color.white.opacity(0.10), lineWidth: 0.5))
        }
    }
}

/// Round glass icon button, the building block of every header.
struct GlassIconButton: View {
    let icon: String
    var tint: Color? = nil
    var size: CGFloat = Theme.controlHeight
    let action: () -> Void
    var body: some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: size * 0.4, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: size, height: size)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .glass(Circle(), tint: tint, interactive: true)
    }
}

/// A text field on a dark page: same height and shape everywhere (sign-in forms, server address).
struct FieldBackground: ViewModifier {
    func body(content: Content) -> some View {
        content
            .padding(.horizontal, 16).frame(height: Theme.controlHeight)
            .background(Theme.card, in: RoundedRectangle(cornerRadius: Theme.tileRadius, style: .continuous))
    }
}

extension View {
    func fieldStyle() -> some View { modifier(FieldBackground()) }
}

/// The one search field: Library, Discover, Readest, Fonts and search inside a book.
struct SearchField: View {
    let prompt: String
    @Binding var text: String
    var focused: FocusState<Bool>.Binding? = nil
    var onSubmit: () -> Void = {}
    var onClear: () -> Void = {}

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "magnifyingglass").foregroundStyle(Theme.text2)
            field
                .submitLabel(.search)
                .autocorrectionDisabled()
                .textInputAutocapitalization(.never)
                .onSubmit(onSubmit)
            if !text.isEmpty {
                Button { text = ""; onClear() } label: { Image(systemName: "xmark.circle.fill").foregroundStyle(Theme.text3) }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Clear")
            }
        }
        .padding(.horizontal, 16).frame(height: Theme.controlHeight)
        .background(Theme.card, in: Capsule())
    }

    @ViewBuilder private var field: some View {
        if let focused { TextField(prompt, text: $text).focused(focused) } else { TextField(prompt, text: $text) }
    }
}

/// A round button that sits beside a search field (filters, sort).
struct FieldIconButton<Content: View>: View {
    var active = false
    @ViewBuilder var label: () -> Content
    var body: some View {
        label()
            .font(.system(size: 17, weight: .semibold)).foregroundStyle(.white)
            .frame(width: Theme.controlHeight, height: Theme.controlHeight)
            .background(Theme.card, in: Circle())
            .overlay(alignment: .topTrailing) {
                if active { Circle().fill(Theme.accent).frame(width: 9, height: 9).offset(x: -6, y: 6) }
            }
            .contentShape(Circle())
    }
}

/// Top of every sheet: close on the leading side, then the title. Nothing goes in the top-right corner (the Duo's camera).
struct SheetHeader<Accessory: View>: View {
    let title: String
    let close: () -> Void
    @ViewBuilder var accessory: () -> Accessory
    var body: some View {
        HStack(spacing: 12) {
            GlassIconButton(icon: "xmark", action: close).accessibilityLabel("Close")
            Text(title).font(.title2.weight(.bold)).foregroundStyle(.white).lineLimit(1)
            accessory()
            Spacer(minLength: 0)
        }
    }
}

extension SheetHeader where Accessory == EmptyView {
    init(title: String, close: @escaping () -> Void) { self.init(title: title, close: close) { EmptyView() } }
}
