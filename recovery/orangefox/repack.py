#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
# Copyright (C) 2026 psigod
# repack.py KERNEL RAMDISK DTB OUT: the recovery image as the Mi Pad 1's stock bootloader reads it from SOS.
# An Android boot image v0 whose header field after page_size (header_version in later versions) is the size of
# a device tree section that follows the ramdisk (old NVIDIA/Xiaomi layout; the bootloader passes that DTB to
# the kernel). Load addresses as in Artem's OrangeFox R12.0 for mocha (Reference: Artem Bambalov (arttttt)).
import hashlib, os, struct, sys

import os
# Where the stock bootloader puts things (measured in Artem's TWRP: /sys/kernel/debug/memblock/reserved, and
# /chosen there): it rebases the header's addresses from BASE to DRAM 0x80000000 (kernel 0x80008000, ramdisk
# 0x82000000 for offsets 0x8000 / 0x02000000) and always puts the device tree at +52 MiB (0x83400000).
# A zImage loaded at +32 KiB first moves itself past the end of the unpacked kernel; that move overwrote the
# ramdisk (+32 MiB) and, with the ramdisk built into the kernel, the device tree. So the zImage is loaded high
# (KERNEL_OFFSET, default +80 MiB): it unpacks the kernel to 0x80008000 (AUTO_ZRELADDR) without moving, and
# the checks below keep the unpacked kernel, the zImage, the ramdisk and the device tree apart.
BASE, TOFF, PAGE = 0x10000000, 0x00000100, 2048
TEXT, DT_OFF, DT_MAX = 0x8000, 0x03400000, 0x40000
KOFF = int(os.environ.get("KERNEL_OFFSET", "0x00008000"), 0)   # the bootloader uses 0x8000 / 0x02000000 whatever the
ROFF = int(os.environ.get("RAMDISK_OFFSET", "0x02000000"), 0)  # header says; kept equal so the header tells the truth
KERNEL_END = int(os.environ.get("KERNEL_END", "0"), 0)
CMDLINE = os.environ.get("RECOVERY_CMDLINE", "console=tty0 clk_ignore_unused androidboot.hardware=mocha "
                         "androidboot.selinux=permissive printk.devkmsg=on buildvariant=eng").encode()
LIMIT = 40960 * 512                     # SOS, mmcblk0p24

def pad(b):
    return b + b"\0" * (-len(b) % PAGE)

if len(sys.argv) != 5:
    sys.exit("usage: repack.py KERNEL RAMDISK DTB OUT")
k, r, d = (open(p, "rb").read() for p in sys.argv[1:4])
out = sys.argv[4]
assert d[:4] == b"\xd0\x0d\xfe\xed", "DTB has no FDT magic"
def overlap(a, b):
    return a[0] < b[1] and b[0] < a[1]
regions = {"zImage": (KOFF, KOFF + len(k) + (1 << 20)), "ramdisk": (ROFF, ROFF + len(r)),
           "device tree": (DT_OFF, DT_OFF + DT_MAX)}
if KERNEL_END:
    regions["unpacked kernel"] = (TEXT, TEXT + KERNEL_END)
    if KOFF < TEXT + KERNEL_END:       # loaded inside the unpacked kernel: it moves itself past its end first
        regions["zImage"] = (TEXT + KERNEL_END, TEXT + KERNEL_END + len(k) + (1 << 20))
names = list(regions)
for i, a in enumerate(names):
    for b in names[i + 1:]:
        if overlap(regions[a], regions[b]):
            sys.exit(f"repack: {a} {[hex(x) for x in regions[a]]} overlaps {b} {[hex(x) for x in regions[b]]}")
sha = hashlib.sha1()
for part in (k, r, b"", d):              # the id: mkbootimg's sha1 over each part and its size
    sha.update(part); sha.update(struct.pack("<I", len(part)))
hdr = struct.pack("<8s10I16s512s32s1024s", b"ANDROID!",
                  len(k), BASE + KOFF, len(r), BASE + ROFF, 0, 0, BASE + TOFF, PAGE, len(d), 0,
                  b"", CMDLINE, sha.digest() + b"\0" * 12, b"")
img = pad(hdr) + pad(k) + pad(r) + pad(d)
if len(img) > LIMIT:
    sys.exit(f"repack: {len(img)} bytes, SOS holds {LIMIT}: {len(img) - LIMIT} too many")
open(out, "wb").write(img)
print(f"{out}: {len(img)} bytes ({LIMIT - len(img)} free in SOS), kernel {len(k)}, ramdisk {len(r)}, dtb {len(d)}")
