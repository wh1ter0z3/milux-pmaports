#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
# Copyright (C) 2026 psigod
# make-assets.py OUTDIR: the images of the Plymouth theme's charger view (milux.script).
#   seg-{white,red,amber,green}.png  one ring segment (12x46, pointing up); the script rotates it into 72 places
#   glow-{red,amber,green}.png       the soft glow behind the ring, at half size (the script scales it up 2x)
# The boot logo files (logo.png, splash.bmp, bootlogo.xr24) come from make-boot-splash.py.
import sys, os
from PIL import Image, ImageDraw, ImageFilter

out = sys.argv[1]
os.makedirs(out, exist_ok=True)

S = 4                                   # drawn at 4x and downsampled for smooth edges
SEG_W, SEG_L = 12, 46
RING_R = 470                            # ring radius on the 1536 px wide panel (milux.script: 0.306 x width)
COLOURS = {"white": (255, 255, 255), "red": (255, 69, 58), "amber": (255, 159, 10), "green": (48, 209, 88)}

for name, rgb in COLOURS.items():
    img = Image.new("RGBA", (SEG_W * S, SEG_L * S), (0, 0, 0, 0))
    ImageDraw.Draw(img).rounded_rectangle([0, 0, SEG_W * S - 1, SEG_L * S - 1], radius=SEG_W * S // 2,
                                          fill=rgb + (255,))
    img.resize((SEG_W, SEG_L), Image.LANCZOS).save(os.path.join(out, "seg-%s.png" % name), optimize=True)

# glow: a blurred ring just outside the segments, half size
h = 2
size = (RING_R + 200) * 2 // h
for name in ("red", "amber", "green"):
    img = Image.new("RGBA", (size, size), COLOURS[name] + (0,))
    d = ImageDraw.Draw(img)
    c, r, w = size // 2, (RING_R + 40) // h, 70 // h
    d.ellipse([c - r, c - r, c + r, c + r], outline=COLOURS[name] + (90,), width=w)
    img = img.filter(ImageFilter.GaussianBlur(60 // h))
    img.save(os.path.join(out, "glow-%s.png" % name), optimize=True)
