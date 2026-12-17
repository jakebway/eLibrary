import UIKit
import WebKit

/// Loads a Z-Library website page in a hidden browser view and hands back its HTML.
///
/// The website sits behind a "Checking your browser…" page that only a real browser gets through (it runs a script and
/// reloads the page). A plain request gets HTTP 503 there. A web view is a real browser, so it passes that check the
/// same way the in-app browser does, with the same account cookies, and the real page is read once it has loaded.
@MainActor
final class WebsiteFetcher {
    static let shared = WebsiteFetcher()
    private var web: WKWebView?
    private var busy = false
    /// What the last page looked like, so a failure can be explained (title, where it ended up, readiness).
    private(set) var lastPage = ""

    private func view() -> WKWebView {
        if let web { return web }
        let cfg = WKWebViewConfiguration()
        cfg.websiteDataStore = .default()           // the browser's cookies, so the check passed once stays passed
        let w = WKWebView(frame: CGRect(x: 0, y: 0, width: 390, height: 800), configuration: cfg)
        w.isUserInteractionEnabled = false
        w.isOpaque = false
        w.accessibilityElementsHidden = true
        // Behind the app's own screens (they are opaque), so it is never seen but still counts as on screen and runs.
        if let window = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene })
            .flatMap(\.windows).first(where: \.isKeyWindow) {
            w.frame = window.bounds
            window.insertSubview(w, at: 0)
        }
        web = w
        return w
    }

    /// The page's HTML, or nil if it didn't load in time. `cookies` are the account's sign-in cookies for the site.
    func html(for url: URL, cookies: [HTTPCookie]) async -> String? {
        while busy { try? await Task.sleep(nanoseconds: 200_000_000); if Task.isCancelled { return nil } }
        busy = true; defer { busy = false }
        let w = view()
        let store = w.configuration.websiteDataStore.httpCookieStore
        for c in cookies { await store.setCookie(c) }
        w.load(URLRequest(url: url, timeoutInterval: 25))
        let deadline = Date().addingTimeInterval(35)
        var settled = 0
        while Date() < deadline {
            try? await Task.sleep(nanoseconds: 500_000_000)
            if Task.isCancelled { w.stopLoading(); return nil }
            // "ready|number of book cards|title" (the title last, since it can hold anything).
            let js = "document.readyState + '|' + document.querySelectorAll('z-bookcard').length + '|' + document.title"
            guard let s = try? await w.evaluateJavaScript(js) as? String else { continue }
            let p = s.split(separator: "|", maxSplits: 2, omittingEmptySubsequences: false).map(String.init)
            guard p.count == 3 else { continue }
            let title = p[2].lowercased()
            lastPage = "\"\(p[2])\" at \(w.url?.host ?? "?")\(w.url?.path ?? ""), \(p[0]), \(p[1]) cards"
            if title.contains("checking your browser") || title.contains("just a moment") { settled = 0; continue }
            if p[0] == "complete" { settled += 1 }
            if (Int(p[1]) ?? 0) > 0 || settled >= 4 {
                return try? await w.evaluateJavaScript("document.documentElement.outerHTML") as? String
            }
        }
        w.stopLoading()
        return nil
    }
}
