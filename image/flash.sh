#!/bin/sh
# SPDX-License-Identifier: GPL-3.0-or-later
# Copyright (C) 2026 psigod
# Flash Nura to a Mi Pad 1 in stock fastboot: U-Boot to LNX, Nura's boot partition to APP, its root to UDA.
# Usage: ./flash.sh [image dir]   (u-boot-mocha-upstream.img, boot.simg, root.simg)
set -e
D=${1:-.}
fastboot getvar product 2>&1 | grep -q "product: Mocha" || { echo "no Mi Pad 1 (product Mocha) in fastboot"; exit 1; }
fastboot flash boot "$D/u-boot-mocha-upstream.img"
fastboot flash system "$D/boot.simg"
fastboot flash userdata "$D/root.simg"
fastboot reboot
echo "first boot: grow the root filesystem on the tablet: sudo resize2fs /dev/mmcblk0p29"
