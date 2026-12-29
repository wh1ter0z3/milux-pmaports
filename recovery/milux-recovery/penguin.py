#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
# Copyright (C) 2026 psigod
# penguin.py: the MiLux penguin (an original drawing), as RGBA images: the plain icon and the "plugged into USB"
# picture (recovery's Install from PC, the bootloader's fastboot screen). Drawn 4x and scaled down (anti-aliased).
from PIL import Image, ImageDraw
SS = 4
BODY, BODY_RIM, BELLY, BEAK, EYE = (36, 44, 58), (92, 140, 230), (244, 246, 250), (255, 168, 38), (20, 24, 32)

def _penguin(d, cx, top, h, wave=0):
    s = lambda v: int(v * h / 100)
    w = s(78)
    # body with a soft rim light, belly
    d.ellipse([cx - w // 2 - s(2), top - s(2), cx + w // 2 + s(2), top + s(94)], fill=BODY_RIM)
    d.ellipse([cx - w // 2, top, cx + w // 2, top + s(92)], fill=BODY)
    d.ellipse([cx - s(26), top + s(30), cx + s(26), top + s(90)], fill=BELLY)
    # flippers: angled wings low on the body (the right one can lift: wave)
    d.polygon([(cx - w // 2 + s(4), top + s(42)), (cx - w // 2 - s(14), top + s(74)), (cx - w // 2 - s(6), top + s(80)),
               (cx - w // 2 + s(10), top + s(66))], fill=BODY_RIM)
    d.polygon([(cx - w // 2 + s(5), top + s(44)), (cx - w // 2 - s(11), top + s(73)), (cx - w // 2 - s(5), top + s(77)),
               (cx - w // 2 + s(10), top + s(64))], fill=BODY)
    d.polygon([(cx + w // 2 - s(4), top + s(42)), (cx + w // 2 + s(14), top + s(74 - wave)), (cx + w // 2 + s(6), top + s(80 - wave)),
               (cx + w // 2 - s(10), top + s(66))], fill=BODY_RIM)
    d.polygon([(cx + w // 2 - s(5), top + s(44)), (cx + w // 2 + s(11), top + s(73 - wave)), (cx + w // 2 + s(5), top + s(77 - wave)),
               (cx + w // 2 - s(10), top + s(64))], fill=BODY)
    # face: eyes, beak
    for ex in (-s(13), s(13)):
        d.ellipse([cx + ex - s(9), top + s(17), cx + ex + s(9), top + s(37)], fill=BELLY)
        d.ellipse([cx + ex - s(4), top + s(23), cx + ex + s(5), top + s(33)], fill=EYE)
        d.ellipse([cx + ex - s(1), top + s(24), cx + ex + s(2), top + s(27)], fill=BELLY)
    d.polygon([(cx - s(10), top + s(38)), (cx + s(10), top + s(38)), (cx, top + s(50))], fill=BEAK)
    # feet
    d.ellipse([cx - s(30), top + s(88), cx - s(4), top + s(100)], fill=BEAK)
    d.ellipse([cx + s(4), top + s(88), cx + s(30), top + s(100)], fill=BEAK)

def icon(size, bg=None, wave=0):
    W = H = size * SS
    im = Image.new("RGBA", (W, H), bg or (0, 0, 0, 0)); d = ImageDraw.Draw(im)
    _penguin(d, W // 2, int(H * 0.02), int(H * 0.95), wave)
    return im.resize((size, size), Image.LANCZOS)

def usb(w, h, bg=None, plug_gap=0, label=None, plug=True):
    """the penguin holding a USB cable that runs down to a plug (plug_gap: how far the plug is from the port)"""
    W, H = w * SS, h * SS
    im = Image.new("RGBA", (W, H), bg or (0, 0, 0, 0)); d = ImageDraw.Draw(im)
    ph = int(H * 0.56)
    _penguin(d, W // 2 - int(W * 0.08), int(H * 0.04), ph, wave=6)
    # cable from the right flipper down, then the plug and the port
    lw = max(6, W // 60); cx = W // 2 + int(W * 0.24)
    fx = W // 2 - int(W * 0.08) + int(ph * 0.39) + int(ph * 0.12); fy = int(H * 0.04) + int(ph * 0.70)
    pts = [(fx, fy), (cx, fy + int(H * 0.06)), (cx, int(H * 0.70))]
    d.line(pts, fill=(170, 180, 196), width=lw, joint="curve")
    py = int(H * 0.70) + plug_gap * SS
    if not plug:
        return im.resize((w, h), Image.LANCZOS)
    d.rounded_rectangle([cx - W // 22, py, cx + W // 22, py + H // 14], radius=W // 80, fill=(200, 208, 220))
    d.rectangle([cx - W // 40, py + H // 14, cx + W // 40, py + H // 14 + H // 34], fill=(150, 160, 176))
    port_y = int(H * 0.70) + H // 14 + H // 34 + int(H * 0.035)
    d.rounded_rectangle([cx - W // 12, port_y, cx + W // 12, port_y + H // 28], radius=W // 60, fill=(59, 130, 246))
    im = im.resize((w, h), Image.LANCZOS)
    if label:
        from PIL import ImageFont
        dd = ImageDraw.Draw(im); f = ImageFont.truetype("/usr/share/fonts/truetype/dejavu/DejaVuSans-Bold.ttf", max(12, h // 14))
        tw = dd.textlength(label, font=f); dd.text(((w - tw) / 2, h * 0.86), label, font=f, fill=(241, 243, 245))
    return im

if __name__ == "__main__":
    icon(256).save("/tmp/claude-1000/penguin-icon.png"); usb(600, 600).save("/tmp/claude-1000/penguin-usb.png")
    usb(506, 656, bg=(0, 0, 0, 255), label="FASTBOOT").save("/tmp/claude-1000/penguin-fastboot.png")
    icon(128, bg=(0, 0, 0, 255)).resize((128, 120)).save("/tmp/claude-1000/penguin-logo.png")
