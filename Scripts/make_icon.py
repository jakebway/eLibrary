#!/usr/bin/env python3
"""Regenerates the eLibrary app icon: a simple, bold open book with a subtle magic glow rising from its pages.
Needs Pillow, numpy and OpenCV."""
import os
import numpy as np, cv2
from PIL import Image, ImageDraw

HERE = os.path.dirname(os.path.abspath(__file__))
OUT = os.path.join(HERE, "..", "eLibrary", "Resources", "Assets.xcassets", "AppIcon.appiconset", "AppIcon.png")
DOC = os.path.join(HERE, "..", "docs", "icon.png")
S = 1024; cx = S // 2

def bez(p0, p1, p2, n=60):
    return [((1-t)**2*p0[0]+2*(1-t)*t*p1[0]+t*t*p2[0], (1-t)**2*p0[1]+2*(1-t)*t*p1[1]+t*t*p2[1]) for t in [i/n for i in range(n+1)]]

Y, X = np.mgrid[0:S, 0:S].astype(np.float32)
img = np.zeros((S, S, 3), np.float32)
img[:] = (18, 16, 22)
img *= (1 - Y / S * 0.6)[:, :, None]

# subtle glow: a soft warm haze rising above the open pages
glow = np.exp(-(((X - cx) / 300) ** 2 + ((Y - 430) / 260) ** 2))
img += glow[:, :, None] * np.array((255, 160, 60), np.float32) * 0.32
inner = np.exp(-(((X - cx) / 150) ** 2 + ((Y - 470) / 120) ** 2))
img += inner[:, :, None] * np.array((255, 214, 150), np.float32) * 0.22

pil = Image.fromarray(np.clip(img, 0, 255).astype(np.uint8))
d = ImageDraw.Draw(pil)

# a few faint sparkles in the glow
def sparkle(x, y, r, a):
    c = (255, 226, 170)
    layer = Image.new("L", (S, S), 0); ld = ImageDraw.Draw(layer)
    ld.polygon([(x, y - r), (x + r * .22, y - r * .22), (x + r, y), (x + r * .22, y + r * .22),
                (x, y + r), (x - r * .22, y + r * .22), (x - r, y), (x - r * .22, y - r * .22)], fill=int(255 * a))
    pil.paste(Image.new("RGB", (S, S), c), (0, 0), layer)
sparkle(cx - 120, 300, 26, .75); sparkle(cx + 105, 250, 18, .6); sparkle(cx + 10, 190, 12, .45)

# the book: one clean, bold open book in cream, on an amber cover
top, bot, W, mid = 430, 790, 380, 560
for s in (-1, 1):   # cover
    p = bez((cx, top + 50), (cx + s * W * .5, top - 10), (cx + s * (W + 34), top + 40))
    p += [(cx + s * (W + 34), bot + 34)]
    p += bez((cx + s * (W + 34), bot + 34), (cx + s * W * .5, bot - 6), (cx, bot + 40))
    d.polygon(p, fill=(232, 122, 40))
for s in (-1, 1):   # pages
    p = bez((cx + s * 8, top + 20), (cx + s * W * .5, top - 50), (cx + s * W, top + 6))
    p += [(cx + s * W, bot + 6)]
    p += bez((cx + s * W, bot + 6), (cx + s * W * .5, bot - 48), (cx + s * 8, bot + 10))
    d.polygon(p, fill=(250, 242, 226))

os.makedirs(os.path.dirname(OUT), exist_ok=True); os.makedirs(os.path.dirname(DOC), exist_ok=True)
pil.save(OUT); pil.resize((512, 512), Image.LANCZOS).save(DOC)
print("wrote", OUT)
