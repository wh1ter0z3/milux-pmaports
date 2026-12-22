#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
# Copyright (C) 2026 psigod
# make-assets.py THEME_SRC OUTDIR: U-Boot splash (splash.bmp, Tux) and the mocha Plymouth charger theme's images.
# THEME_SRC: pmos-spin theme directory (top/left/right.png, the postmarketOS logo in three layers).
import sys, os, subprocess
from PIL import Image, ImageDraw

src, out = sys.argv[1], sys.argv[2]
os.makedirs(out, exist_ok=True)

# --- U-Boot splash: the MiLux logo (bootlogo/milux-logo-src.png, the user's penguin face) on a white badge, with
# the name below, 480x480 on black; U-Boot centres splash.bmp on the panel.
from PIL import ImageOps, ImageDraw, ImageFont
size = (480, 480)
src = Image.open(os.path.join(os.path.dirname(os.path.abspath(__file__)), "../../../bootlogo/milux-logo-src.png")).convert("L")
logo = src.crop(ImageOps.invert(src).getbbox())
k = 280 / max(logo.size)
logo = logo.resize((int(logo.width * k), int(logo.height * k)), Image.LANCZOS)
spl = Image.new("RGB", size, "black")
badge = Image.new("L", size, 0)
ImageDraw.Draw(badge).ellipse((240 - 190, 200 - 190, 240 + 190, 200 + 190), fill=255)
spl.paste(Image.new("RGB", size, "white"), (0, 0), badge)
spl.paste(logo.convert("RGB"), (240 - logo.width // 2, 200 - logo.height // 2))
d = ImageDraw.Draw(spl)
font = ImageFont.load_default()
for p in ("/usr/share/fonts/truetype/dejavu/DejaVuSans-Bold.ttf", "/usr/share/fonts/TTF/DejaVuSans-Bold.ttf",
          "/usr/share/fonts/dejavu/DejaVuSans-Bold.ttf"):
    if os.path.exists(p):
        font = ImageFont.truetype(p, 52)
        break
d.text((240 - d.textlength("MiLux", font=font) // 2, 405), "MiLux", fill="white", font=font)
spl.save(os.path.join(out, "splash.bmp"))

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
