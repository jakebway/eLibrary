import UIKit
import UniformTypeIdentifiers

/// Shows the system file browser straight from UIKit (not inside a SwiftUI sheet or fileImporter), so Open/Cancel always work.
/// Identical to the picker that works in iOXcode, PanelSnap and FlashDown: presented from the top view controller after a
/// short delay, with asCopy true so iOS hands us a private copy and no security-scoped access is involved.
enum FilePicker {
    private static var holder: Delegate?

    static func present(types: [UTType], multiple: Bool, onPick: @escaping ([URL]) -> Void) {
        // Wait a moment so a closing menu or sheet can't block the presentation.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
            let vc = UIDocumentPickerViewController(forOpeningContentTypes: types, asCopy: true)
            vc.allowsMultipleSelection = multiple
            let d = Delegate(onPick)
            holder = d
            vc.delegate = d
            top()?.present(vc, animated: true)
        }
    }

    /// Pick a whole folder. A folder can't be copied by the picker, so this one opens it in place (the app then keeps
    /// access with a saved bookmark). Same presenter, same short delay and top view controller as the file picker above.
    static func presentFolder(onPick: @escaping (URL) -> Void) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
            let vc = UIDocumentPickerViewController(forOpeningContentTypes: [.folder], asCopy: false)
            vc.allowsMultipleSelection = false
            let d = Delegate({ urls in if let u = urls.first { onPick(u) } })
            holder = d
            vc.delegate = d
            top()?.present(vc, animated: true)
        }
    }

    private static func top() -> UIViewController? {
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
}
