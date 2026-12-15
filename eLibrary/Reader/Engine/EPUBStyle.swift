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
            let w = Int(size.width), h = Int(size.height)
            let cols = CGFloat(columns(for: p, width: size.width))
            let gap = margin * 2
            let colW = size.width / cols - gap
            let bodyW = cols * colW + (cols - 1) * gap
            let textH = Int(size.height - topInset - bottomInset)
            s += """
            html{margin:0!important;padding:0!important;width:\(w)px!important;height:\(h)px!important;overflow:hidden!important;\
            background:\(bg)!important;-webkit-text-size-adjust:100%!important;font-size:\(size100)%!important;}
            body{margin:\(Int(topInset))px 0 0 \(Int(margin))px!important;padding:0!important;max-width:none!important;\
            width:\(Int(bodyW))px!important;height:\(textH)px!important;column-width:\(Int(colW))px!important;\
            column-gap:\(Int(gap))px!important;column-fill:auto!important;background:transparent!important;orphans:2;widows:2;}
            img,svg,video,image{max-width:100%!important;max-height:\(textH)px!important;object-fit:contain;break-inside:avoid;}
            h1,h2,h3,h4,h5,h6{break-after:avoid;}\n
            """
        }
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
