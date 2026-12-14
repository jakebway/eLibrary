#!/usr/bin/env python3
"""Regenerates the eLibrary app icon: a glowing amber open book on OLED black.
Needs cairocffi: pip install cairocffi"""
import math, os
import cairocffi as cairo

HERE = os.path.dirname(os.path.abspath(__file__))
OUT = os.path.join(HERE, "..", "eLibrary", "Resources", "Assets.xcassets", "AppIcon.appiconset", "AppIcon.png")
DOC = os.path.join(HERE, "..", "docs", "icon.png")
S = 1024

surf = cairo.ImageSurface(cairo.FORMAT_ARGB32, S, S)
c = cairo.Context(surf)

# background: black with a soft warm glow behind the book
c.set_source_rgb(0.02, 0.02, 0.025)
c.paint()
g = cairo.RadialGradient(S / 2, S * 0.56, 20, S / 2, S * 0.56, S * 0.62)
g.add_color_stop_rgba(0, 0.96, 0.62, 0.20, 0.42)
g.add_color_stop_rgba(0.45, 0.55, 0.28, 0.06, 0.16)
g.add_color_stop_rgba(1, 0, 0, 0, 0)
c.set_source(g)
c.paint()

cx, spine_top, spine_bot = S / 2, S * 0.36, S * 0.74
W = S * 0.33  # page width

def page(side, inset, color_top, color_bot, sag=0.0):
    """One page (or the stack edge) curving away from the spine."""
    s = side
    c.new_path()
    c.move_to(cx, spine_top + inset)
    c.curve_to(cx + s * W * 0.35, spine_top - S * 0.07 + inset + sag, cx + s * W * 0.75, spine_top - S * 0.05 + inset + sag,
               cx + s * W, spine_top - S * 0.01 + inset + sag)
    c.line_to(cx + s * W, spine_bot - S * 0.04 + inset + sag)
    c.curve_to(cx + s * W * 0.75, spine_bot - S * 0.08 + inset + sag, cx + s * W * 0.35, spine_bot - S * 0.08 + inset + sag,
               cx, spine_bot + inset)
    c.close_path()
    lg = cairo.LinearGradient(0, spine_top, 0, spine_bot)
    lg.add_color_stop_rgb(0, *color_top)
    lg.add_color_stop_rgb(1, *color_bot)
    c.set_source(lg)
    c.fill()

# page stack (darker, offset down), then the top pages
for side in (-1, 1):
    page(side, S * 0.035, (0.55, 0.30, 0.08), (0.36, 0.18, 0.04))
    page(side, S * 0.018, (0.80, 0.50, 0.15), (0.60, 0.34, 0.08))
    page(side, 0, (1.0, 0.86, 0.52), (0.96, 0.66, 0.24))

# text lines on each page
c.set_line_cap(cairo.LINE_CAP_ROUND)
c.set_line_width(S * 0.012)
for side in (-1, 1):
    for i in range(5):
        y0 = spine_top + S * 0.06 + i * S * 0.052
        x0 = cx + side * W * 0.18
        x1 = cx + side * W * (0.84 if i != 4 else 0.55)
        c.new_path()
        c.move_to(x0, y0 - S * 0.012)
        c.curve_to(x0 + (x1 - x0) * 0.4, y0 - S * 0.03, x0 + (x1 - x0) * 0.75, y0 - S * 0.025, x1, y0 - S * 0.012)
        c.set_source_rgba(0.45, 0.25, 0.06, 0.45)
        c.stroke()

# spine shadow
lg = cairo.LinearGradient(cx - 18, 0, cx + 18, 0)
lg.add_color_stop_rgba(0, 0, 0, 0, 0)
lg.add_color_stop_rgba(0.5, 0.25, 0.12, 0.02, 0.55)
lg.add_color_stop_rgba(1, 0, 0, 0, 0)
c.rectangle(cx - 18, spine_top, 36, spine_bot - spine_top + S * 0.03)
c.set_source(lg)
c.fill()

# bookmark ribbon
rx, rw = cx + W * 0.55, S * 0.055
c.new_path()
c.move_to(rx, spine_top - S * 0.085)
c.line_to(rx + rw, spine_top - S * 0.085)
c.line_to(rx + rw, spine_top + S * 0.17)
c.line_to(rx + rw / 2, spine_top + S * 0.13)
c.line_to(rx, spine_top + S * 0.17)
c.close_path()
c.set_source_rgb(0.86, 0.20, 0.17)
c.fill()

os.makedirs(os.path.dirname(OUT), exist_ok=True)
os.makedirs(os.path.dirname(DOC), exist_ok=True)
surf.write_to_png(OUT)
surf.write_to_png(DOC)
print("wrote", OUT)
