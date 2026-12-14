import SwiftUI
import UIKit
import UniformTypeIdentifiers

// MARK: - iPhone Duo layout

/// The iPhone Duo's cover screen has a camera cut-out in the top-right corner. Nothing tappable may sit there.
/// The unfolded inner screen has no cut-out.
enum DuoLayout {
    static let cameraW: CGFloat = 72

    static func onCover(width: CGFloat) -> Bool {
        UIDevice.current.userInterfaceIdiom == .phone && width <= 500
    }

    /// Width to keep free along the top right of the screen.
    static func guardWidth(size: CGSize) -> CGFloat {
        guard UIDevice.current.userInterfaceIdiom == .phone, size.width / max(size.height, 1) > 0.6 else { return 0 }
        return onCover(width: size.width) ? cameraW : 0
    }
}

private struct CameraGuardKey: EnvironmentKey { static let defaultValue: CGFloat = 0 }
extension EnvironmentValues {
    var cameraGuard: CGFloat {
        get { self[CameraGuardKey.self] }
        set { self[CameraGuardKey.self] = newValue }
    }
}

// MARK: - Liquid Glass

struct GlassCapsule: ViewModifier {
    var tint: Color? = nil
    func body(content: Content) -> some View {
        if #available(iOS 26.0, *) {
            content.glassEffect(tint.map { .regular.tint($0).interactive() } ?? .regular.interactive(), in: Capsule())
        } else {
            content.background(.ultraThinMaterial, in: Capsule()).overlay(Capsule().stroke(Color.white.opacity(0.08)))
        }
    }
}

struct GlassCircle: ViewModifier {
    func body(content: Content) -> some View {
        if #available(iOS 26.0, *) {
            content.glassEffect(.regular.interactive(), in: Circle())
        } else {
            content.background(.ultraThinMaterial, in: Circle()).overlay(Circle().stroke(Color.white.opacity(0.08)))
        }
    }
}

struct GlassRect: ViewModifier {
    var radius: CGFloat = 26
    func body(content: Content) -> some View {
        if #available(iOS 26.0, *) {
            content.glassEffect(.regular, in: RoundedRectangle(cornerRadius: radius, style: .continuous))
        } else {
            content.background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: radius, style: .continuous))
        }
    }
}

struct GlassIconButton: View {
    let name: String
    var size: CGFloat = 44
    let action: () -> Void
    init(_ name: String, size: CGFloat = 44, action: @escaping () -> Void) {
        self.name = name; self.size = size; self.action = action
    }
    var body: some View {
        Button(action: action) {
            Image(systemName: name)
                .font(.system(size: size * 0.4, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: size, height: size)
                .contentShape(Circle())
                .modifier(GlassCircle())
        }
        .buttonStyle(.plain)
    }
}

/// Large title row used at the top of every tab. Trailing buttons step around the Duo camera.
struct ScreenHeader<Trailing: View>: View {
    let title: String
    var subtitle: String? = nil
    @ViewBuilder let trailing: () -> Trailing
    @Environment(\.cameraGuard) private var cameraGuard

    var body: some View {
        HStack(alignment: .center, spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.system(size: 34, weight: .bold, design: .serif)).foregroundStyle(.white)
                if let subtitle { Text(subtitle).font(.subheadline).foregroundStyle(Theme.text2) }
            }
            Spacer(minLength: 8)
            trailing()
        }
        .padding(.leading, 20)
        .padding(.trailing, 16 + cameraGuard)
        .padding(.top, 8)
    }
}

// MARK: - Covers

/// A book cover from disk or the web, with a typeset fallback when there is no artwork.
struct CoverView: View {
    var title: String
    var author: String
    var local: URL? = nil
    var remote: URL? = nil
    var radius: CGFloat = 10

    var body: some View {
        ZStack {
            placeholder
            if let local, let img = UIImage(contentsOfFile: local.path) {
                Image(uiImage: img).resizable().scaledToFill()
            } else if let remote {
                AsyncImage(url: remote, transaction: Transaction(animation: .easeOut(duration: 0.25))) { phase in
                    if case .success(let image) = phase { image.resizable().scaledToFill() }
                }
            }
        }
        .aspectRatio(2/3, contentMode: .fit)
        .clipShape(RoundedRectangle(cornerRadius: radius, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: radius, style: .continuous).stroke(Color.white.opacity(0.07)))
        .shadow(color: .black.opacity(0.5), radius: 10, y: 6)
    }

    private var placeholder: some View {
        let c = Theme.coverTint(for: title)
        return LinearGradient(colors: c, startPoint: .topLeading, endPoint: .bottomTrailing)
            .overlay(alignment: .topLeading) {
                VStack(alignment: .leading, spacing: 6) {
                    Text(title).font(.system(size: 15, weight: .semibold, design: .serif)).foregroundStyle(.white.opacity(0.92))
                        .lineLimit(4).minimumScaleFactor(0.6)
                    Rectangle().fill(Theme.accent.opacity(0.8)).frame(width: 22, height: 2)
                    Text(author).font(.system(size: 11, weight: .medium)).foregroundStyle(.white.opacity(0.6)).lineLimit(2)
                }
                .padding(12)
            }
    }
}

struct ProgressBar: View {
    var value: Double
    var body: some View {
        GeometryReader { g in
            ZStack(alignment: .leading) {
                Capsule().fill(Color.white.opacity(0.12))
                Capsule().fill(Theme.accent).frame(width: max(3, g.size.width * value))
            }
        }
        .frame(height: 3)
    }
}

/// A short banner that slides in from the bottom.
struct Toast: View {
    var icon: String
    var text: String
    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: icon).foregroundStyle(Theme.accent)
            Text(text).font(.subheadline.weight(.medium)).foregroundStyle(.white).lineLimit(2)
        }
        .padding(.horizontal, 18).padding(.vertical, 13)
        .modifier(GlassCapsule())
    }
}

struct Chip: View {
    var text: String
    var on: Bool
    var body: some View {
        Text(text)
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(on ? .black : .white)
            .padding(.horizontal, 14).padding(.vertical, 8)
            .background(on ? Theme.accent : Theme.cardHi, in: Capsule())
    }
}

// MARK: - File picker

/// Shows the system file browser straight from UIKit (not inside a SwiftUI sheet), so Open/Cancel always work.
/// The same picker that works in iOXcode and PanelSnap: presented from the top view controller after a short delay,
/// asCopy true, so iOS hands us a private copy and no security-scoped access is involved.
enum FilePicker {
    private static var holder: Delegate?

    static func present(types: [UTType], multiple: Bool, onPick: @escaping ([URL]) -> Void) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
            let vc = UIDocumentPickerViewController(forOpeningContentTypes: types, asCopy: true)
            vc.allowsMultipleSelection = multiple
            let d = Delegate(onPick)
            holder = d
            vc.delegate = d
            top()?.present(vc, animated: true)
        }
    }

    static func top() -> UIViewController? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let windows = scenes.flatMap { $0.windows }
        var vc = windows.first(where: { $0.isKeyWindow })?.rootViewController ?? windows.first?.rootViewController
        while let next = vc?.presentedViewController { vc = next }
        return vc
    }

    private final class Delegate: NSObject, UIDocumentPickerDelegate {
        let onPick: ([URL]) -> Void
        init(_ onPick: @escaping ([URL]) -> Void) { self.onPick = onPick }
        func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
            FilePicker.holder = nil
            if !urls.isEmpty { onPick(urls) }
        }
        func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
            FilePicker.holder = nil
        }
    }

    static var bookTypes: [UTType] {
        var t: [UTType] = [.epub, .pdf, .plainText]
        for ext in ["cbz", "mobi", "azw3", "azw", "fb2", "djvu"] {
            if let u = UTType(filenameExtension: ext) { t.append(u) }
        }
        return t
    }
}

/// Hands a file to another app with the system share sheet (for formats the reader can't open).
enum Share {
    static func file(_ url: URL) {
        DispatchQueue.main.async {
            let vc = UIActivityViewController(activityItems: [url], applicationActivities: nil)
            if let top = FilePicker.top() {
                vc.popoverPresentationController?.sourceView = top.view
                vc.popoverPresentationController?.sourceRect = CGRect(x: top.view.bounds.midX, y: top.view.bounds.maxY - 80, width: 1, height: 1)
                top.present(vc, animated: true)
            }
        }
    }
}

extension ScreenHeader where Trailing == EmptyView {
    init(title: String, subtitle: String? = nil) {
        self.init(title: title, subtitle: subtitle, trailing: { EmptyView() })
    }
}
