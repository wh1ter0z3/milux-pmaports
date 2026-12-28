#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
# Copyright (C) 2026 psigod
# make-assets.py THEME_SRC OUTDIR: the images of the Plymouth theme's charger view.
# THEME_SRC: pmos-spin theme directory (top/left/right.png, the postmarketOS logo in three layers).
import sys, os, subprocess
from PIL import Image, ImageDraw

src, out = sys.argv[1], sys.argv[2]
os.makedirs(out, exist_ok=True)

# U-Boot splash.bmp: make-boot-splash.py (the 128x120 boot logo, same as the bootloader)

# --- charger theme (drawn at 4x and downsampled for smooth edges)
S = 4
def smooth(img, w, h):
    return img.resize((w, h), Image.LANCZOS)

# battery body outline 640x300 + terminal nub 34x120, landscape
W, H, R, T = 640, 300, 46, 14
nub_w, nub_h = 34, 120
img = Image.new("RGBA", ((W + nub_w + 8) * S, H * S), (0, 0, 0, 0))
d = ImageDraw.Draw(img)
d.rounded_rectangle([T * S // 2, T * S // 2, (W - T // 2) * S, (H - T // 2) * S], radius=R * S,
                    outline=(255, 255, 255, 235), width=T * S)
d.rounded_rectangle([(W + 8) * S, (H - nub_h) // 2 * S, (W + 8 + nub_w) * S, (H + nub_h) // 2 * S],
                    radius=14 * S, fill=(255, 255, 255, 200))
smooth(img, W + nub_w + 8, H).save(os.path.join(out, "battery.png"))

# fill: the inner area at full charge (scaled horizontally by the script); rounded like the body
IN = 30                                   # inset from the outer edge: stroke + gap
fw, fh, fr = W - 2 * IN, H - 2 * IN, R - IN + 8
for name, rgb in (("fill-green", (52, 199, 89)), ("fill-orange", (255, 159, 10)), ("fill-red", (255, 69, 58)),
                  ("fill-pulse", (255, 255, 255))):
    img = Image.new("RGBA", (fw * S, fh * S), (0, 0, 0, 0))
    ImageDraw.Draw(img).rounded_rectangle([0, 0, fw * S - 1, fh * S - 1], radius=fr * S, fill=rgb + (255,))
    smooth(img, fw, fh).save(os.path.join(out, name + ".png"))
# a narrow solid segment for the pulse and the partial fill (no rounded ends, so it can be stretched)
for name, rgb in (("bar-green", (52, 199, 89)), ("bar-orange", (255, 159, 10)), ("bar-red", (255, 69, 58)),
                  ("bar-pulse", (255, 255, 255))):
    Image.new("RGBA", (8, fh), rgb + (255,)).save(os.path.join(out, name + ".png"))

# lightning bolt, white with a soft dark edge so it reads on green and on black
bw, bh = 150, 230
img = Image.new("RGBA", (bw * S, bh * S), (0, 0, 0, 0))
pts = [(0.60, 0.00), (0.08, 0.56), (0.44, 0.56), (0.32, 1.00), (0.92, 0.40), (0.55, 0.40), (0.72, 0.00)]
poly = [(x * bw * S, y * bh * S) for x, y in pts]
d = ImageDraw.Draw(img)
d.polygon(poly, fill=(0, 0, 0, 90))
d.polygon([(x - 6 * S * 0, y) for x, y in poly], fill=(255, 255, 255, 255))
smooth(img, bw, bh).save(os.path.join(out, "bolt.png"))

print("assets in", out, "splash", size, "fill", (fw, fh))
