#!/bin/sh
# SPDX-License-Identifier: GPL-3.0-or-later
# Copyright (C) 2026 psigod
# Flash MiLux to a Mi Pad 1 in stock fastboot: U-Boot to LNX (fastboot "boot"), the MiLux boot partition to APP
# ("system") and its root to UDA ("userdata"). This ERASES Android and everything on the tablet's user data.
# Usage: ./flash.sh [image dir]
#   the dir holds u-boot-mocha-upstream.img and milux-boot-*.simg / milux-root-*.simg (or boot.simg / root.simg)
# Set SERIAL=<fastboot serial> when more than one device is in fastboot.
set -e
D=${1:-.}
FB="fastboot ${SERIAL:+-s $SERIAL}"
pick() {    # pick NEW OLD: the newest milux-NEW-*.simg, else OLD
	f=$(ls "$D"/milux-"$1"-*.simg 2>/dev/null | sort | tail -1)
	[ -n "$f" ] || f=$D/$2
	[ -f "$f" ] || { echo "missing: $f" >&2; exit 1; }
	echo "$f"
}
UB=$D/u-boot-mocha-upstream.img
[ -f "$UB" ] || { echo "missing: $UB" >&2; exit 1; }
BOOT=$(pick boot boot.simg)
ROOT=$(pick root root.simg)
$FB getvar product 2>&1 | grep -q "product: Mocha" || { echo "no Mi Pad 1 (product Mocha) in fastboot" >&2; exit 1; }
echo "About to write:"
echo "  boot (LNX)      <- $UB"
echo "  system (APP)    <- $BOOT"
echo "  userdata (UDA)  <- $ROOT"
echo "Android and all data on the tablet will be erased. Did you take a full backup (TWRP)?"
printf 'Type "yes" to flash: '
read -r ans
[ "$ans" = yes ] || { echo "nothing written"; exit 1; }
$FB flash boot "$UB"
$FB flash system "$BOOT"
$FB flash userdata "$ROOT"
$FB reboot
echo "Done. First boot takes a minute; the MiLux setup opens after the login (PIN 147147 for the public image)."
echo "64 GB model: grow the root filesystem once: sudo resize2fs /dev/mmcblk0p29"
