#!/usr/bin/env python3
"""Regenerates the eLibrary app icon: an open book emitting a glow upward (technology meeting the physical book),
with data-like specks rising in the light. Needs Pillow, numpy and OpenCV."""
import os, random, math
import numpy as np, cv2
from PIL import Image, ImageDraw

HERE = os.path.dirname(os.path.abspath(__file__))
OUT = os.path.join(HERE, "..", "eLibrary", "Resources", "Assets.xcassets", "AppIcon.appiconset", "AppIcon.png")
DOC = os.path.join(HERE, "..", "docs", "icon.png")
S = 1024
cx = S // 2
random.seed(7)

def bez(p0, p1, p2, n=50):
    return [((1-t)**2*p0[0]+2*(1-t)*t*p1[0]+t*t*p2[0], (1-t)**2*p0[1]+2*(1-t)*t*p1[1]+t*t*p2[1]) for t in [i/n for i in range(n+1)]]

def blur(a, r):   # wide blurs at quarter size, then scale back up
    k = max(1, int(r / 4) | 1)
    small = cv2.resize(a, (S // 4, S // 4), interpolation=cv2.INTER_AREA)
    small = cv2.GaussianBlur(small, (0, 0), r / 4)
    return cv2.resize(small, (S, S), interpolation=cv2.INTER_LINEAR)

# background: near-black with a faint cool top
yy = np.linspace(0, 1, S, dtype=np.float32)[:, None, None]
bg = np.concatenate([np.full((S, S, 1), 14, np.float32), np.full((S, S, 1), 13, np.float32), np.full((S, S, 1), 20, np.float32)], axis=2) * (1 - yy * 0.9)
img = bg.copy()                                  # RGB float

def add(layer_gray, color, gain=1.0):
    global img
    img += layer_gray[:, :, None] * np.array(color, np.float32)[None, None, :] * gain

# the glow: a tall column of light rising out of the pages, widening as it fades, plus a halo around the book
Y, X = np.mgrid[0:S, 0:S].astype(np.float32)
base_y = 600.0
up = np.clip((base_y - Y) / base_y, 0, 1)                      # 0 at the book, 1 at the top edge
width = 120 + 330 * up
col = np.exp(-((X - cx) ** 2) / (2 * width ** 2)) * (1 - up) ** 1.3 * (Y < base_y + 40)
add(col, (255, 190, 90), 0.95)
core = np.exp(-((X - cx) ** 2) / (2 * (50 + 120 * up) ** 2)) * (1 - up) ** 1.8 * (Y < base_y + 40)
add(core, (255, 236, 190), 0.75)
halo = np.exp(-(((X - cx) / 520) ** 2 + ((Y - 700) / 230) ** 2))
add(halo, (255, 150, 40), 0.55)

# soft light shafts fanning upward
rays = np.zeros((S, S), np.float32)
for ang, w, a in [(-26, 22, .7), (-13, 26, 1), (0, 30, 1), (13, 26, 1), (26, 22, .7), (-38, 16, .4), (38, 16, .4)]:
    r = math.radians(ang); tipx = cx + math.sin(r) * 760; tipy = base_y - math.cos(r) * 760
    nx, ny = math.cos(r), math.sin(r)
    poly = [(cx - nx * 8, base_y + ny * 8), (cx + nx * 8, base_y - ny * 8), (tipx + nx * w, tipy - ny * w), (tipx - nx * w, tipy + ny * w)]
    m = Image.new("L", (S, S), 0); ImageDraw.Draw(m).polygon(poly, fill=int(255 * a))
    rays += np.asarray(m, np.float32) / 255
rays = blur(rays, 22) * (1 - np.clip((base_y - Y) / 700, 0, 1)) * 0.55
add(rays, (255, 214, 140), 0.8)

# rising specks: small squares (a digital feel) and dots, brighter near the book, fading and scattering upward
specks = np.zeros((S, S), np.float32)
sp = Image.new("L", (S, S), 0); sd = ImageDraw.Draw(sp)
for _ in range(120):
    t = random.random() ** 1.4
    y = base_y - 30 - t * 560
    spread = 90 + 300 * t
    x = cx + random.gauss(0, spread * 0.55)
    size = random.choice([4, 5, 6, 8, 10]) * (1.1 - 0.5 * t)
    v = int(255 * (1 - t) ** 0.8)
    if random.random() < 0.5: sd.rectangle((x, y, x + size, y + size), fill=v)
    else: sd.ellipse((x, y, x + size, y + size), fill=v)
specks = np.asarray(sp, np.float32) / 255
add(blur(specks, 6), (255, 190, 90), 1.2)
add(specks, (255, 244, 220), 0.9)

img = np.clip(img, 0, 255)
pil = Image.fromarray(img.astype(np.uint8))
d = ImageDraw.Draw(pil, "RGBA")

# the book, wide so it fills the square: amber cover underneath, cream pages, faint text lines, glowing seam
top, bot, W = 600, 905, 470
for s in (-1, 1):
    x0 = cx + s * 4
    p = bez((x0, top + 22), (cx + s * W * 0.55, top - 55), (cx + s * (W + 40), top + 40))
    p += [(cx + s * (W + 40), bot + 50)]
    p += bez((cx + s * (W + 40), bot + 50), (cx + s * W * 0.55, bot + 6), (x0, bot + 36))
    d.polygon(p, fill=(204, 128, 24))
for s in (-1, 1):
    x0 = cx + s * 12
    p = bez((x0, top), (cx + s * W * 0.55, top - 80), (cx + s * W, top + 14))
    p += [(cx + s * W, bot + 14)]
    p += bez((cx + s * W, bot + 14), (cx + s * W * 0.55, bot - 50), (x0, bot))
    d.polygon(p, fill=(250, 241, 222))
for s in (-1, 1):
    for i in range(4):
        y = top + 60 + i * 56
        d.line([(cx + s * 70, y + 4), (cx + s * (W - 70 - (i % 2) * 50), y + 8)], fill=(222, 208, 182), width=9)
d.rectangle((cx - 5, top - 40, cx + 5, bot + 10), fill=(255, 226, 160, 235))     # bright seam where the light leaves

pil.resize((1024, 1024), Image.LANCZOS)
os.makedirs(os.path.dirname(OUT), exist_ok=True); os.makedirs(os.path.dirname(DOC), exist_ok=True)
pil.save(OUT)
pil.resize((512, 512), Image.LANCZOS).save(DOC)
print("wrote", OUT)
