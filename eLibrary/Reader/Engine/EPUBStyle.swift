import UIKit

/// One installed font file the EPUB pages can use.
struct FontFile {
    let family: String
    let weight: Int
    let weightMax: Int
    let italic: Bool
    let url: URL
    /// Where the page asks for it: `eb://book/__fonts/<n>`
    var route: String { "__fonts/" + url.deletingLastPathComponent().lastPathComponent + "/" + url.lastPathComponent }
}

/// Builds the stylesheet that turns a chapter into fixed pages: CSS columns exactly one screen wide, so page N is just
/// "scroll to N screens across". The reader's settings are layered on top of the book's own styles.
enum EPUBStyle {
    static let topInset: CGFloat = 84
    static let bottomInset: CGFloat = 40

    /// Helpers every script that works with text positions starts with. A position is an index into the chapter's text:
    /// all text nodes in order, leaving out scripts, styles and whitespace-only nodes (the same count the page layout
    /// uses for where pages start), so it stays the same whatever the screen size or text settings.
    static let textJS = """
    const __ebText = () => {
      const nodes = []; let total = 0;
      const w = document.createTreeWalker(document.body, NodeFilter.SHOW_TEXT);
      for (let n = w.nextNode(); n; n = w.nextNode()) {
        const tag = n.parentElement ? n.parentElement.tagName : '';
        if (tag === 'SCRIPT' || tag === 'STYLE' || !n.nodeValue.trim()) continue;
        nodes.push({ n: n, start: total }); total += n.nodeValue.length;
      }
      return { nodes: nodes, total: total };
    };
    const __ebPoint = (i, T) => {
      for (const it of T.nodes) if (i < it.start + it.n.nodeValue.length) return [it.n, Math.max(0, i - it.start)];
      const l = T.nodes[T.nodes.length - 1];
      return l ? [l.n, l.n.nodeValue.length] : null;
    };
    const __ebRange = (a, b, T) => {
      const p = __ebPoint(a, T), q = __ebPoint(Math.max(a, b), T);
      if (!p || !q) return null;
      const r = document.createRange();
      try { r.setStart(p[0], p[1]); r.setEnd(q[0], q[1]); } catch (e) { return null; }
      return r;
    };
    // The text position under a point on the visible page. A point in a gap between paragraphs can resolve to text in
    // another column (off screen, under the page transform), so look a little above and below for text that is really
    // on this page: below first for the start of a selection (dir 1), above first for its end (dir -1).
    const __ebCaret = (x, y, dir) => {
      const w = window.innerWidth;
      for (let k = 0; k <= 72; k += 6) {
        for (const dy of (k === 0 ? [0] : [dir * k, -dir * k])) {
          const c = document.caretRangeFromPoint(x, y + dy);
          if (!c || c.startContainer.nodeType !== 3 || !c.startContainer.nodeValue.trim()) continue;
          const n = c.startContainer, o = Math.min(c.startOffset, n.nodeValue.length);
          const r = document.createRange();
          r.setStart(n, Math.max(0, Math.min(o, n.nodeValue.length - 1))); r.setEnd(n, Math.min(Math.max(o, 1), n.nodeValue.length));
          const rc = r.getClientRects()[0] || r.getBoundingClientRect();
          if (rc && rc.right > 0 && rc.left < w) return c;
        }
      }
      return null;
    };
    // The on-screen boxes of text a...b, line by line (never whole paragraph boxes).
    const __ebRects = (a, b, T) => {
      const w = window.innerWidth, out = [];
      for (const it of T.nodes) {
        const s0 = it.start, len = it.n.nodeValue.length;
        if (s0 + len <= a || s0 >= b) continue;
        const r = document.createRange();
        r.setStart(it.n, Math.max(0, a - s0)); r.setEnd(it.n, Math.min(len, b - s0));
        for (const q of r.getClientRects()) if (q.width > 0.5 && q.right > 0 && q.left < w) out.push({ x: q.left, y: q.top, w: q.width, h: q.height });
      }
      return out;
    };
    const __ebIndexOf = (node, off, T) => {
      for (const it of T.nodes) if (it.n === node) return it.start + Math.min(off, it.n.nodeValue.length);
      if (node.nodeType === 1 && node.childNodes[off]) node = node.childNodes[off];
      for (const it of T.nodes) if (it.n === node || (node.compareDocumentPosition(it.n) & 20)) return it.start;
      return T.total;
    };
    """

    /// Paints the highlights (`marks`: [{s, e, k}]) with the CSS Custom Highlight API, which never touches the page's
    /// layout. iOS 17.0 and 17.1 don't have it; there the highlights are kept but not drawn.
    static let marksJS = textJS + """
    if (!window.CSS || !CSS.highlights || typeof Highlight === 'undefined') return false;
    const T = __ebText();
    const groups = {};
    for (const x of marks) { const r = __ebRange(x.s, x.e, T); if (r) (groups[x.k] = groups[x.k] || new Highlight()).add(r); }
    for (const k of ['eb-yellow', 'eb-green', 'eb-blue', 'eb-pink', 'eb-note', 'eb-search']) {
      if (groups[k]) CSS.highlights.set(k, groups[k]); else CSS.highlights.delete(k);
    }
    return true;
    """

    /// The highlight list as the marks script wants it (a note also gets an underline).
    static func marks(_ list: [BookHighlight], search: (start: Int, end: Int)? = nil) -> [[String: Any]] {
        var out: [[String: Any]] = []
        for h in list {
            out.append(["s": h.start, "e": h.end, "k": "eb-" + h.color])
            if let n = h.note, !n.isEmpty { out.append(["s": h.start, "e": h.end, "k": "eb-note"]) }
        }
        if let search { out.append(["s": search.start, "e": search.end, "k": "eb-search"]) }
        return out
    }

    static let highlightCSS = """
    ::highlight(eb-yellow){background-color:rgba(255,204,0,0.42);}
    ::highlight(eb-green){background-color:rgba(52,199,89,0.38);}
    ::highlight(eb-blue){background-color:rgba(10,132,255,0.36);}
    ::highlight(eb-pink){background-color:rgba(255,55,95,0.34);}
    ::highlight(eb-note){text-decoration:underline;text-decoration-color:#FF6B2B;text-decoration-thickness:2px;}
    ::highlight(eb-search){background-color:rgba(255,107,43,0.5);}\n
    """

    static func columns(for p: ReaderPrefs, width: CGFloat) -> Int {
        switch p.columns {
        case .one?: return 1
        case .two?: return 2
        default: return width >= 700 ? 2 : 1
        }
    }

    /// `scrolling` is the continuous-scroll layout (one long column); otherwise fixed pages made of columns.
    static func css(prefs p: ReaderPrefs, size: CGSize, fonts: [FontFile], scrolling: Bool = false) -> String {
        let bg = p.look.bg.hex, fg = p.look.fg.hex
        let margin = max(8, 26 * p.margins)
        var s = ""
        for f in fonts {
            s += "@font-face{font-family:\"\(f.family)\";src:url(\"eb://book/\(f.route)\");font-weight:\(f.weight) \(f.weightMax);font-style:\(f.italic ? "italic" : "normal");}\n"
        }
        let size100 = Int((p.fontSize * 100).rounded())
        if scrolling {
            s += """
            html{margin:0!important;padding:0!important;background:\(bg)!important;-webkit-text-size-adjust:100%!important;font-size:\(size100)%!important;}
            body{margin:0!important;padding:\(Int(topInset))px \(Int(margin))px 90px \(Int(margin))px!important;max-width:none!important;\
            background:transparent!important;box-sizing:border-box!important;}
            img,svg,video,image{max-width:100%!important;height:auto;object-fit:contain;}\n
            """
        } else {
            // Every number here is whole points, so page N starts at exactly N screens across. (Rounding the margin and
            // column width separately used to make each page a point or so short, and the error grew through a chapter
            // until pages showed up off centre with the next page peeking in.) The columns stretch to fill the body, so
            // with the body exactly one gap narrower than the screen, every page is exactly one screen wide.
            let w = Int(size.width), h = Int(size.height)
            let cols = columns(for: p, width: size.width)
            let m = Int(margin.rounded())
            let gap = 2 * m
            let bodyW = w - gap
            let colW = max(40, (bodyW - (cols - 1) * gap) / cols)
            let textH = Int(size.height - topInset - bottomInset)
            s += """
            html{margin:0!important;padding:0!important;width:\(w)px!important;height:\(h)px!important;overflow:hidden!important;\
            background:\(bg)!important;-webkit-text-size-adjust:100%!important;font-size:\(size100)%!important;\
            -webkit-line-box-contain:block glyphs replaced;}
            body{margin:\(Int(topInset))px 0 0 \(m)px!important;padding:0!important;max-width:none!important;min-width:0!important;\
            width:\(bodyW)px!important;height:\(textH)px!important;column-count:\(cols)!important;column-width:\(colW)px!important;\
            column-gap:\(gap)px!important;column-fill:auto!important;background:transparent!important;orphans:2;widows:2;\
            overflow-wrap:break-word;box-sizing:content-box!important;position:static!important;}
            img,svg,video,image{max-width:100%!important;max-height:\(textH)px!important;object-fit:contain;break-inside:avoid;}
            table{max-width:100%!important;} pre{white-space:pre-wrap!important;}
            h1,h2,h3,h4,h5,h6{break-after:avoid;}\n
            """
        }
        s += highlightCSS
        s += """
        body,body *{color:\(fg)!important;background-color:transparent!important;}
        a,a *{color:#F5B84A!important;}\n
        """
        // The reader's own typography, only where the user has changed something.
        if p.font != "Original" {
            s += "body,body *{font-family:\"\(p.font)\",Georgia,serif!important;}\n"
        }
        if let v = p.weight { s += "body *:not(h1):not(h2):not(h3):not(h4):not(h5):not(h6):not(b):not(strong):not(th){font-weight:\(Int(min(900, max(100, 400 * v))))!important;}\n" }
        if let v = p.line { s += "body,body *{line-height:\(v)!important;}\n" }
        if let v = p.paragraphSpacing { s += "p{margin-top:0!important;margin-bottom:\(v)em!important;}\n" }
        if let v = p.paragraphIndent { s += "p{text-indent:\(v)em!important;}\n" }
        if let v = p.letterSpacing { s += "body,body *{letter-spacing:\(v / 4)em!important;}\n" }
        if let v = p.wordSpacing { s += "body,body *{word-spacing:\(v / 2)em!important;}\n" }
        if let a = p.align {
            let css = a == .justify ? "justify" : (a == .center ? "center" : "left")
            s += "p,li,blockquote,div{text-align:\(css)!important;}\n"
        }
        if let hy = p.hyphens { s += "body{-webkit-hyphens:\(hy ? "auto" : "manual")!important;hyphens:\(hy ? "auto" : "manual")!important;}\n" }
        return s
    }
}
