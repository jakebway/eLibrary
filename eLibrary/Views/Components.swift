import SwiftUI

/// A generated cover for books without artwork: a tinted gradient with the title set like a jacket.
struct GeneratedCover: View {
    let title: String
    let author: String
    var body: some View {
        GeometryReader { g in
            ZStack(alignment: .topLeading) {
                LinearGradient(colors: Theme.coverTint(for: title), startPoint: .topLeading, endPoint: .bottomTrailing)
                VStack(alignment: .leading, spacing: 4) {
                    Text(title)
                        .font(.system(size: max(11, g.size.width * 0.115), weight: .bold, design: .serif))
                        .foregroundStyle(.white.opacity(0.95))
                        .lineLimit(5)
                    Spacer(minLength: 0)
                    Rectangle().fill(Theme.accent).frame(width: g.size.width * 0.18, height: 2)
                    Text(author)
                        .font(.system(size: max(9, g.size.width * 0.075), weight: .medium))
                        .foregroundStyle(.white.opacity(0.7))
                        .lineLimit(2)
                }
                .padding(g.size.width * 0.1)
            }
        }
    }
}

struct CoverFrame: ViewModifier {
    func body(content: Content) -> some View {
        // An exact 2:3 box with the whole artwork fitted inside it, never cropped. (Sizing the artwork itself made
        // wide covers push their own width out, so some covers came out wider than others.)
        Theme.card
            .aspectRatio(2.0 / 3.0, contentMode: .fit)
            .overlay { content }
            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).stroke(Color.white.opacity(0.10), lineWidth: 0.5))
            .shadow(color: .black.opacity(0.6), radius: 10, y: 6)
    }
}

/// A cover from the web, with the generated one as placeholder and fallback.
struct RemoteCover: View {
    let book: ZBook
    var body: some View {
        Group {
            if let url = book.cover {
                CachedImage(url: url) { GeneratedCover(title: book.title, author: book.author) }
            } else {
                GeneratedCover(title: book.title, author: book.author)
            }
        }
        .modifier(CoverFrame())
    }
}

/// A cover from the library.
struct LocalCover: View {
    @EnvironmentObject var library: LibraryStore
    let book: LocalBook
    var body: some View {
        Group {
            if let img = library.cover(for: book) {
                Image(uiImage: img).resizable().scaledToFit()
            } else {
                GeneratedCover(title: book.title, author: book.author)
            }
        }
        .modifier(CoverFrame())
    }
}

struct SectionTitle: View {
    let text: String
    var body: some View {
        Text(text).font(.title3.weight(.bold)).foregroundStyle(.white)
    }
}

struct Chip: View {
    let text: String
    var selected = false
    var icon: String? = nil
    var body: some View {
        HStack(spacing: 6) {
            if let icon { Image(systemName: icon).font(.system(size: 12, weight: .bold)) }
            Text(text)
        }
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(selected ? Color.black : Color.white)
            .padding(.horizontal, 14).padding(.vertical, 8)
            .background(selected ? Theme.accent : Theme.cardHi, in: Capsule())
    }
}

struct EmptyState: View {
    let icon: String
    let title: String
    let message: String
    var body: some View {
        VStack(spacing: 10) {
            Image(systemName: icon).font(.system(size: 44, weight: .light)).foregroundStyle(Theme.accent)
            Text(title).font(.title3.weight(.bold)).foregroundStyle(.white)
            Text(message).font(.subheadline).foregroundStyle(Theme.text2).multilineTextAlignment(.center)
        }
        .padding(.horizontal, 32)
        .frame(maxWidth: 420)
    }
}

/// Large left-aligned page title. Controls always sit on the leading side: on the folded iPhone Duo the
/// camera cut-out occupies the top-right corner, so nothing tappable goes there.
struct PageHeader<Trailing: View>: View {
    let title: String
    @ViewBuilder var accessory: () -> Trailing
    var body: some View {
        HStack(spacing: 12) {
            Text(title).font(.system(size: 34, weight: .bold, design: .rounded)).foregroundStyle(.white)
            accessory()
            Spacer(minLength: 0)
        }
    }
}

/// Download / Read button state machine shared by the detail sheet and result rows.
struct GetButton: View {
    @EnvironmentObject var library: LibraryStore
    @EnvironmentObject var downloads: Downloads
    @EnvironmentObject var account: Account
    let book: ZBook
    var compact = false
    /// Convert to this format after downloading (nil = keep the book's own format).
    var convertTo: String? = nil
    var onRead: (LocalBook) -> Void
    var onNeedSignIn: () -> Void

    var body: some View {
        if let local = library.localCopy(ofRemote: book.id, format: convertTo ?? book.format) {
            pill(label: "Read", icon: "book.fill", filled: true) { onRead(local) }
        } else {
            switch downloads.state(for: book) {
            case .none:
                pill(label: convertTo.map { "Get as \($0.uppercased())" } ?? "Get", icon: "arrow.down", filled: false) {
                    if account.signedIn {
                        downloads.start(book, library: library, account: account, convertTo: convertTo)
                    } else { onNeedSignIn() }
                }
            case .preparing:
                progressPill(value: nil)
            case .downloading(let p):
                progressPill(value: p)
            case .converting(let f):
                progressPill(value: nil, text: "Converting to \(f.uppercased())…")
            case .failed(let msg):
                VStack(alignment: .trailing, spacing: 4) {
                    pill(label: "Retry", icon: "arrow.clockwise", filled: false) {
                        downloads.dismissError(book)
                        downloads.start(book, library: library, account: account, convertTo: convertTo)
                    }
                    if !compact { Text(msg).font(.caption).foregroundStyle(Theme.danger).multilineTextAlignment(.trailing) }
                }
            }
        }
    }

    private func pill(label: String, icon: String, filled: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(label, systemImage: icon)
                .font(.system(size: compact ? 14 : 16, weight: .bold))
                .foregroundStyle(filled ? Color.black : Theme.accent)
                .padding(.horizontal, compact ? 14 : 22)
                .frame(height: compact ? Theme.smallControlHeight : Theme.controlHeight)
                .frame(minWidth: compact ? 0 : 160)
                .background(filled ? Theme.accent : Theme.accent.opacity(0.16), in: Capsule())
        }
        .buttonStyle(.plain)
    }

    private func progressPill(value: Double?, text: String? = nil) -> some View {
        Button { downloads.cancel(book) } label: {
            HStack(spacing: 8) {
                ZStack {
                    if let value {
                        Circle().stroke(Theme.accent.opacity(0.25), lineWidth: 3)
                        Circle().trim(from: 0, to: max(0.03, value)).stroke(Theme.accent, style: StrokeStyle(lineWidth: 3, lineCap: .round)).rotationEffect(.degrees(-90))
                    } else { ProgressView().tint(Theme.accent) }
                }
                .frame(width: compact ? 18 : 22, height: compact ? 18 : 22)
                if !compact { Text(text ?? value.map { "\(Int($0 * 100))%" } ?? "Preparing…").font(.headline).foregroundStyle(Theme.accent) }
            }
            .padding(.horizontal, compact ? 14 : 22)
            .frame(height: compact ? Theme.smallControlHeight : Theme.controlHeight)
            .frame(minWidth: compact ? 0 : 160)
            .background(Theme.accent.opacity(0.16), in: Capsule())
        }
        .buttonStyle(.plain)
    }
}


/// Whether the tab bar / pill and the status bar are tucked away. Scrolling down puts them away, scrolling up (or
/// reaching the top) brings them back, the same way PanelSnap's reader does it.
final class ChromeState: ObservableObject {
    @Published var hidden = false
    @Published var keyboard = false
    /// The tab bar / pill also gets out of the way while the keyboard is up.
    var menuHidden: Bool { hidden || keyboard }
    /// One curve for the status bar, the pill and the bottom bar, so they move away together.
    static let animation = Animation.easeInOut(duration: 0.3)
}

private struct HidesChromeOnScroll: ViewModifier {
    @EnvironmentObject var chrome: ChromeState
    @Environment(\.tabActive) private var active
    func body(content: Content) -> some View {
        if #available(iOS 18.0, *) {
            content.onScrollGeometryChange(for: CGFloat.self, of: { $0.contentOffset.y + $0.contentInsets.top }) { _, new in
                guard active else { return }       // a tab out of sight never moves the menu
                // Shown only at the very top; any scroll away from it tucks both away, so the page gets the whole screen.
                let away = new > 12
                if chrome.hidden != away { withAnimation(ChromeState.animation) { chrome.hidden = away } }
            }
        } else {
            content
        }
    }
}

extension View {
    func hidesChromeOnScroll() -> some View { modifier(HidesChromeOnScroll()) }
}
