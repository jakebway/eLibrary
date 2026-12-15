#!/usr/bin/env python3
"""Writes a small test comic (CBZ) for the simulator UI test: four pages of drawn panels, no outside libraries.
Some pages are deflated and some stored, so both ways of reading a ZIP get exercised."""
import struct, sys, zlib, zipfile

W, H = 900, 1350

def png(rows):
    raw = b"".join(b"\x00" + bytes(r) for r in rows)
    def chunk(t, d): return struct.pack(">I", len(d)) + t + d + struct.pack(">I", zlib.crc32(t + d) & 0xffffffff)
    return b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", struct.pack(">IIBBBBB", W, H, 8, 2, 0, 0, 0)) + chunk(b"IDAT", zlib.compress(raw, 6)) + chunk(b"IEND", b"")

def page(n):
    colors = [(230, 90, 60), (70, 140, 220), (240, 200, 60), (90, 180, 110), (170, 90, 200), (60, 200, 200)]
    # panel layout: rows of (height, [widths]) with 24 px gutters
    layouts = [
        [(400, [1]), (400, [1, 1]), (430, [2, 1])],
        [(600, [1, 1]), (630, [1])],
        [(380, [1, 1, 1]), (380, [1]), (470, [1, 2])],
        [(1230, [1])],
    ]
    rows = [[255, 255, 255] * W for _ in range(H)]
    g, y, k = 30, 30, 0
    for h, parts in layouts[n % 4]:
        total = sum(parts); x = g; avail = W - g * (len(parts) + 1)
        for p in parts:
            w = avail * p // total
            c = colors[(k + n) % len(colors)]; k += 1
            for yy in range(y, min(y + h, H)):
                row = rows[yy]
                for xx in range(x, x + w):
                    edge = yy - y < 6 or y + h - yy <= 6 or xx - x < 6 or x + w - xx <= 6
                    v = (0, 0, 0) if edge else tuple(min(255, int(ch * (0.6 + 0.4 * (xx - x) / w))) for ch in c)
                    row[xx * 3:xx * 3 + 3] = v
            x += w + g
        y += h + g
    return png(rows)

out = sys.argv[1] if len(sys.argv) > 1 else "UITest Comic 001.cbz"
with zipfile.ZipFile(out, "w") as z:
    z.writestr("ComicInfo.xml", "<ComicInfo><Series>UITest Comic</Series><Number>1</Number><Writer>Test Writer</Writer></ComicInfo>",
               compress_type=zipfile.ZIP_DEFLATED)
    for n in range(4):
        z.writestr(f"page{n + 1:02d}.png", page(n), compress_type=zipfile.ZIP_DEFLATED if n % 2 else zipfile.ZIP_STORED)
print("wrote", out)
