import UIKit
import WebKit

/// Z-Library's website search, read in a hidden browser view.
///
/// Why a browser view: the website sits behind a "Checking your browser…" page that runs a script and reloads, so a
/// plain request only ever gets HTTP 503. A WKWebView passes it exactly like the in-app browser does, and shares its
/// cookies (the account's sign-in included).
///
/// Why its own host: the API server and the website don't have to be the same server, and some API servers only serve
/// a small stub page to browsers. The engine remembers the host whose website really showed results and tries that
/// first, then the host you last used in the in-app browser, then the API server, then a couple of others.
///
/// Results are read from the live page with a script (the same elements you see), not by pattern-matching the HTML.
@MainActor
final class WebsiteFetcher: NSObject {
    static let shared = WebsiteFetcher()

    struct Found { var books: [ZBook]; var host: String }
    enum Failure: LocalizedError {
        case notLoaded(String), signedOut(String), notResults(String)
        var errorDescription: String? {
            switch self {
            case .notLoaded(let s): return "The website didn't finish loading (\(s))."
            case .signedOut(let s): return "The website asked to sign in (\(s))."
            case .notResults(let s): return "The website showed a different page: \(s)."
            }
        }
    }

    private var web: WKWebView?
    private var busy = false
    /// The last page the view ended on, for Check connection.
    private(set) var lastPage = ""
    private static let goodHostKey = "zlib.webhost"

    private func view() -> WKWebView {
        if let web, web.superview != nil { return web }
        let cfg = WKWebViewConfiguration()
        cfg.websiteDataStore = .default()
        let w = web ?? WKWebView(frame: .zero, configuration: cfg)
        w.customUserAgent = nil
        w.isUserInteractionEnabled = false
        w.accessibilityElementsHidden = true
        // Behind the app's (opaque) screens: never seen, but on screen, so its scripts and timers run at full speed.
        if let window = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene })
            .flatMap(\.windows).first(where: \.isKeyWindow) ?? UIApplication.shared.connectedScenes
            .compactMap({ $0 as? UIWindowScene }).flatMap(\.windows).first {
            w.frame = window.bounds
            window.insertSubview(w, at: 0)
        }
        web = w
        return w
    }

    /// Hosts to try, best first, without repeats.
    private func hosts() -> [String] {
        var list: [String] = []
        if let h = UserDefaults.standard.string(forKey: Self.goodHostKey) { list.append(h) }
        if let h = BrowserModel.shared.currentURL?.host, ZAPI.shared.isZLibraryHost(h) { list.append(h) }
        if let h = ZAPI.shared.base?.host { list.append(h) }
        list += ZAPI.shared.preferredHosts(limit: 3)
        var seen = Set<String>()
        return list.map { $0.lowercased() }.filter { seen.insert($0).inserted }.prefix(4).map { $0 }
    }

    /// Searches the website for `path` ("/s/<query>?…"). Tries up to three hosts; remembers the one that worked.
    func search(path: String) async throws -> Found {
        while busy { try await Task.sleep(nanoseconds: 150_000_000) }
        busy = true; defer { busy = false }
        var firstError: Error?
        for (i, host) in hosts().prefix(3).enumerated() {
            try Task.checkCancellation()
            guard let url = URL(string: "https://\(host)\(path)") else { continue }
            do {
                let books = try await load(url, host: host, budget: i == 0 ? 25 : 15)
                UserDefaults.standard.set(host, forKey: Self.goodHostKey)
                return Found(books: books, host: host)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                if firstError == nil { firstError = error }
                if UserDefaults.standard.string(forKey: Self.goodHostKey) == host {
                    UserDefaults.standard.removeObject(forKey: Self.goodHostKey)
                }
            }
        }
        throw firstError ?? Failure.notLoaded("no Z-Library website to try")
    }

    private func load(_ url: URL, host: String, budget: TimeInterval) async throws -> [ZBook] {
        let w = view()
        let store = w.configuration.websiteDataStore.httpCookieStore
        for c in ZAPI.shared.websiteCookies(for: host) { await store.setCookie(c) }
        w.stopLoading()
        w.load(URLRequest(url: url, timeoutInterval: budget))
        let start = Date(), deadline = start.addingTimeInterval(budget)
        var lastCount = -1, sameCount = 0
        var last: [String: Any] = [:]
        while Date() < deadline {
            try await Task.sleep(nanoseconds: 350_000_000)
            if Task.isCancelled { w.stopLoading(); throw CancellationError() }
            guard let s = try? await w.evaluateJavaScript(Self.readScript) as? String,
                  let d = try? JSONSerialization.jsonObject(with: Data(s.utf8)) as? [String: Any] else { continue }
            last = d
            let title = d["title"] as? String ?? "", at = d["url"] as? String ?? ""
            lastPage = "“\(title)” at \(URL(string: at).map { ($0.host ?? "") + $0.path } ?? at)"
            if d["check"] as? Bool == true { sameCount = 0; lastCount = -1; continue }   // still on the browser check
            let books = (d["books"] as? [[String: Any]] ?? []).compactMap(ZBook.init(json:))
            if !books.isEmpty {
                // Wait for the list to stop growing (it renders in steps) before taking it.
                if books.count == lastCount { sameCount += 1 } else { sameCount = 0; lastCount = books.count }
                if sameCount >= 1 || (d["state"] as? String == "complete" && Date().timeIntervalSince(start) > 6) {
                    return books
                }
                continue
            }
            guard d["state"] as? String == "complete" else { continue }
            if d["none"] as? Bool == true { return [] }
            if d["login"] as? Bool == true { throw Failure.signedOut(lastPage) }
            // A finished page that isn't a results page: give a script redirect a moment, then move on.
            if Date().timeIntervalSince(start) > 8, d["results"] as? Bool != true { throw Failure.notResults(lastPage) }
        }
        w.stopLoading()
        if last["check"] as? Bool == true { throw Failure.notLoaded("stuck on the browser check") }
        throw Failure.notLoaded(lastPage.isEmpty ? "no page" : lastPage)
    }

    /// Reads the page as it is now: its state, and every book on it (current card layout, then any book link).
    private static let readScript = #"""
    (function(){
      function t(e){return e?(e.textContent||'').replace(/\s+/g,' ').trim():''}
      function abs(u){try{return u?new URL(u,location.href).href:''}catch(e){return ''}}
      function ref(h){var m=(h||'').match(/\/book\/(\d+)\/([A-Za-z0-9]+)/);return m?[m[1],m[2]]:null}
      var out=[],seen={};
      document.querySelectorAll('z-bookcard').forEach(function(c){
        var r=ref(c.getAttribute('href'));if(!r||seen[r[0]])return;seen[r[0]]=1;
        var img=c.querySelector('img');
        out.push({id:r[0],hash:r[1],
          title:t(c.querySelector('[slot=title]'))||c.getAttribute('title')||'',
          author:t(c.querySelector('[slot=author]'))||c.getAttribute('author')||'',
          year:c.getAttribute('year')||'',language:c.getAttribute('language')||'',
          extension:c.getAttribute('extension')||'',filesizeString:c.getAttribute('filesize')||'',
          publisher:c.getAttribute('publisher')||'',
          cover:abs(img&&(img.getAttribute('data-src')||img.getAttribute('src')))});
      });
      if(!out.length){
        document.querySelectorAll('a[href*="/book/"]').forEach(function(a){
          var r=ref(a.getAttribute('href'));if(!r||seen[r[0]])return;var title=t(a);if(!title)return;seen[r[0]]=1;
          var box=a.closest('.resItemBox,.book-item,tr,li')||a.parentElement;
          var img=box&&box.querySelector('img');var au=box&&box.querySelector('.authors,[class*=author]');
          var ext=box&&t(box.querySelector('.property__file .property_value,[class*=extension]'));
          out.push({id:r[0],hash:r[1],title:title,author:t(au),
            extension:(ext||'').split(',')[0].trim().toLowerCase(),
            cover:abs(img&&(img.getAttribute('data-src')||img.getAttribute('src')))});
        });
      }
      var head=(document.title+' '+t(document.body).slice(0,400)).toLowerCase();
      var body=t(document.body).toLowerCase();
      return JSON.stringify({
        state:document.readyState,books:out,title:document.title,url:location.href,
        check:/checking your browser|verifying your browser|just a moment/.test(head),
        none:/nothing (has been )?found|no results found|books\s*\(0\)/.test(body),
        results:/books\s*\(\d|search options|general search/.test(body),
        login:!out.length&&!!document.querySelector('input[type=password]')
      });
    })()
    """#
}
