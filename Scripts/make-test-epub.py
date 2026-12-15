"""Makes a small EPUB for the simulator UI test: several chapters of plain text, a footnote link, an external link."""
import sys, zipfile

out = sys.argv[1]
SENT = ("The quiet harbour woke slowly, one lamp after another, while the fishermen argued about weather and nets. "
        "Somewhere behind the market a clock struck the hour twice, which nobody trusted. ")

def chapter(n):
    paras = []
    for i in range(1, 46):
        text = f"<b>Chapter {n}, paragraph {i}.</b> " + SENT * (1 + i % 3)
        if n == 1 and i == 3:
            text += 'A small note follows<a epub:type="noteref" href="ch6.xhtml#note1">[1]</a>. '
        if n == 1 and i == 5:
            text += 'Read more at <a href="https://example.com/">example.com</a>. '
        paras.append(f"<p>{text}</p>")
    extra = '<aside id="note1"><p>Footnote 1: this is the note you jumped to.</p></aside>' if n == 6 else ""
    return (f'<?xml version="1.0" encoding="utf-8"?><html xmlns="http://www.w3.org/1999/xhtml" '
            f'xmlns:epub="http://www.idpf.org/2007/ops"><head><title>Chapter {n}</title></head><body>'
            f'<h1>Chapter {n}</h1>{"".join(paras)}{extra}</body></html>')

items = "".join(f'<item id="c{n}" href="ch{n}.xhtml" media-type="application/xhtml+xml"/>' for n in range(1, 7))
spine = "".join(f'<itemref idref="c{n}"/>' for n in range(1, 7))
opf = f'''<?xml version="1.0" encoding="utf-8"?>
<package xmlns="http://www.idpf.org/2007/opf" version="3.0" unique-identifier="id">
<metadata xmlns:dc="http://purl.org/dc/elements/1.1/"><dc:identifier id="id">uitest-book</dc:identifier>
<dc:title>UITest Book</dc:title><dc:creator>Test Author</dc:creator><dc:language>en</dc:language>
<meta property="dcterms:modified">2026-01-01T00:00:00Z</meta></metadata>
<manifest><item id="nav" href="nav.xhtml" media-type="application/xhtml+xml" properties="nav"/>{items}</manifest>
<spine>{spine}</spine></package>'''
nav = ('<?xml version="1.0" encoding="utf-8"?><html xmlns="http://www.w3.org/1999/xhtml" xmlns:epub="http://www.idpf.org/2007/ops">'
       '<head><title>Contents</title></head><body><nav epub:type="toc"><ol>'
       + "".join(f'<li><a href="ch{n}.xhtml">Chapter {n}</a></li>' for n in range(1, 7)) + "</ol></nav></body></html>")
container = ('<?xml version="1.0"?><container version="1.0" xmlns="urn:oasis:names:tc:opendocument:xmlns:container">'
             '<rootfiles><rootfile full-path="OEBPS/content.opf" media-type="application/oebps-package+xml"/></rootfiles></container>')

with zipfile.ZipFile(out, "w") as z:
    z.writestr("mimetype", "application/epub+zip", compress_type=zipfile.ZIP_STORED)
    z.writestr("META-INF/container.xml", container)
    z.writestr("OEBPS/content.opf", opf)
    z.writestr("OEBPS/nav.xhtml", nav)
    for n in range(1, 7):
        z.writestr(f"OEBPS/ch{n}.xhtml", chapter(n))
