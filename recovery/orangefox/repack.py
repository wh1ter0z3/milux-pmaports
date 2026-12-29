#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
# Copyright (C) 2026 psigod
# repack.py KERNEL RAMDISK DTB OUT: the recovery image as the Mi Pad 1's stock bootloader reads it from SOS.
# An Android boot image v0 whose header field after page_size (header_version in later versions) is the size of
# a device tree section that follows the ramdisk (old NVIDIA/Xiaomi layout; the bootloader passes that DTB to
# the kernel). Load addresses as in Artem's OrangeFox R12.0 for mocha (Reference: Artem Bambalov (arttttt)).
import hashlib, struct, sys

BASE, KOFF, ROFF, TOFF, PAGE = 0x10000000, 0x00008000, 0x02000000, 0x00000100, 2048
CMDLINE = (b"console=tty0 clk_ignore_unused androidboot.hardware=mocha androidboot.selinux=permissive "
           b"printk.devkmsg=on buildvariant=eng")
LIMIT = 40960 * 512                     # SOS, mmcblk0p24

def pad(b):
    return b + b"\0" * (-len(b) % PAGE)

if len(sys.argv) != 5:
    sys.exit("usage: repack.py KERNEL RAMDISK DTB OUT")
k, r, d = (open(p, "rb").read() for p in sys.argv[1:4])
out = sys.argv[4]
assert d[:4] == b"\xd0\x0d\xfe\xed", "DTB has no FDT magic"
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
