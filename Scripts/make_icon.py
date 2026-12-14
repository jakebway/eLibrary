#!/usr/bin/env python3
"""Regenerates the eLibrary app icon: an open book with an amber ribbon on an OLED-dark background. Needs Pillow."""
from PIL import Image, ImageDraw, ImageFilter
import os

HERE = os.path.dirname(os.path.abspath(__file__))
OUT = os.path.join(HERE, "..", "eLibrary", "Resources", "Assets.xcassets", "AppIcon.appiconset", "AppIcon.png")
DOC = os.path.join(HERE, "..", "docs", "icon.png")
S = 2048
cx = S // 2

def lerp(a, b, t): return tuple(int(a[i] + (b[i] - a[i]) * t) for i in range(3))
def bez(p0, p1, p2, n=60):
    return [((1-t)**2*p0[0] + 2*(1-t)*t*p1[0] + t*t*p2[0], (1-t)**2*p0[1] + 2*(1-t)*t*p1[1] + t*t*p2[1]) for t in [i/n for i in range(n+1)]]

img = Image.new("RGB", (S, S))
d = ImageDraw.Draw(img)
for y in range(S):
    d.line([(0, y), (S, y)], fill=lerp((24, 22, 30), (0, 0, 0), y / S))

# warm glow behind the book
glow = Image.new("RGB", (S, S), (0, 0, 0))
ImageDraw.Draw(glow).ellipse((cx-620, 700, cx+620, 1700), fill=(120, 74, 12))
glow = glow.filter(ImageFilter.GaussianBlur(260))
img = Image.blend(img, Image.composite(glow, img, glow.convert("L")), 0.55)
d = ImageDraw.Draw(img)

top, bot, W = 640, 1380, 640

def page(side, inset, color):
    s = side
    x0 = cx + s * inset
    p = bez((x0, top), (cx + s * W * 0.55, top - 120), (cx + s * W, top + 30))
    p += [(cx + s * W, bot + 30)]
    p += bez((cx + s * W, bot + 30), (cx + s * W * 0.55, bot - 90), (x0, bot))
    d.polygon(p, fill=color)

# amber cover peeking out underneath, then cream pages with a slight shade toward the spine
for s in (-1, 1):
    x0 = cx + s * 6
    p = bez((x0, top + 40), (cx + s * W * 0.55, top - 80), (cx + s * (W + 70), top + 90))
    p += [(cx + s * (W + 70), bot + 110)]
    p += bez((cx + s * (W + 70), bot + 110), (cx + s * W * 0.55, bot + 10), (x0, bot + 80))
    d.polygon(p, fill=(214, 140, 28))
for s in (-1, 1):
    page(s, 22, (246, 238, 222))
# subtle text lines
for s in (-1, 1):
    for i in range(6):
        y = top + 150 + i * 105
        x1 = cx + s * 120
        x2 = cx + s * (W - 120 - (i % 2) * 70)
        d.line([(x1, y), (x2, y + 18)], fill=(214, 205, 188), width=14)
# ribbon
d.polygon([(cx - 46, top - 20), (cx + 46, top - 20), (cx + 46, top + 360), (cx, top + 290), (cx - 46, top + 360)], fill=(245, 184, 74))

img = img.resize((1024, 1024), Image.LANCZOS)
os.makedirs(os.path.dirname(OUT), exist_ok=True)
os.makedirs(os.path.dirname(DOC), exist_ok=True)
img.save(OUT)
img.resize((512, 512), Image.LANCZOS).save(DOC)
print("wrote", OUT)
