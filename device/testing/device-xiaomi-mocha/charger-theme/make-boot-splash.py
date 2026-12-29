#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
# Copyright (C) 2026 psigod
# make-boot-splash.py [OUTDIR]: the MiLux boot splash files from assets/logo.png, the 128x120 boot logo that the
# patched stock bootloader shows (release/bootlogo/logo-penguin-128x120.png: the MiLux penguin). Every later stage draws the
# same pixels at the same place (native size, centred on the 1536x2048 panel, black), so the logo never moves:
#  - splash.bmp        U-Boot: "bmp display ... m m" (24 bpp, centred by U-Boot)
#  - bootlogo.xr24     milux-init: rows 964..1083 of the console framebuffer (XRGB8888, 6144 bytes per row)
#  - spinner.png       Plymouth: the loading arc under the logo (the theme rotates it)
import math, os, sys
from PIL import Image, ImageDraw

here = os.path.dirname(os.path.abspath(__file__))
out = sys.argv[1] if len(sys.argv) > 1 else os.path.join(here, "assets")
W, H = 1536, 2048
logo = Image.open(os.path.join(here, "assets/logo.png")).convert("RGB")
lw, lh = logo.size
x0, y0 = (W - lw) // 2, (H - lh) // 2

logo.save(os.path.join(out, "splash.bmp"))

band = Image.new("RGB", (W, lh), "black")
band.paste(logo, (x0, 0))
rgb = band.tobytes()
raw = bytearray(len(rgb) // 3 * 4)
raw[0::4], raw[1::4], raw[2::4] = rgb[2::3], rgb[1::3], rgb[0::3]
open(os.path.join(out, "bootlogo.xr24"), "wb").write(raw)

# spinner: 48x48, a 4 px ring of 40 px that fades from transparent (tail) to white (round head), 300 degrees;
# drawn at 8x and downsampled
S, N, R, T = 8, 48, 18, 4
big = Image.new("RGBA", (N * S, N * S), (0, 0, 0, 0))
d = ImageDraw.Draw(big)
c = N * S / 2
steps = 600
for i in range(steps):
    a0 = -90 + 300 * i / steps            # tail at the top, head 300 degrees clockwise
    alpha = int(235 * (i / steps) ** 1.6)
    d.arc([c - (R + T / 2) * S, c - (R + T / 2) * S, c + (R + T / 2) * S, c + (R + T / 2) * S],
          a0, a0 + 300 / steps + 0.6, fill=(255, 255, 255, alpha), width=T * S)
ha = math.radians(-90 + 300)
hx, hy = c + R * S * math.cos(ha), c + R * S * math.sin(ha)
d.ellipse([hx - T * S / 2, hy - T * S / 2, hx + T * S / 2, hy + T * S / 2], fill=(255, 255, 255, 235))
big.resize((N, N), Image.LANCZOS).save(os.path.join(out, "spinner.png"))
print("logo at", x0, y0, "size", lw, lh)
