#!/bin/bash
# SPDX-License-Identifier: GPL-3.0-or-later
# Copyright (C) 2026 psigod
# build.sh: MiLux OrangeFox for mocha, on the build host (OCI). Needs the fox_12.1 sources (OrangeFox sync:
# orangefox_sync.sh --branch 12.1) and the MiLux recovery kernel built (../kernel/build.sh).
#   FOX   fox_12.1 checkout (default ~/mocha/fox/fox_12.1)
#   ZIMG, DTB  the recovery kernel and the mainline device tree (default: ~/mocha/fox/kernel/out, from
#              ../kernel: the MiLux kernel config + recovery.config, built with Alpine clang as MiLux is)
#   NOREPACK=1 build the ramdisk only
#   OUT   where the image goes (default ~/mocha/fox/out)
set -eu
HERE=$(cd "$(dirname "$0")" && pwd)
FOX=${FOX:-$HOME/mocha/fox/fox_12.1}; OUT=${OUT:-$HOME/mocha/fox/out}
ZIMG=${ZIMG:-$HOME/mocha/fox/kernel/out/zImage}; DTB=${DTB:-$HOME/mocha/fox/kernel/out/tegra124-xiaomi-mocha.dtb}
[ -f "$ZIMG" ] || [ "${NOREPACK:-0}" = 1 ] || { echo "build the kernel first ($ZIMG)" >&2; exit 1; }
D=$FOX/device/xiaomi/mocha
rm -rf "$D"; mkdir -p "$D/prebuilt" "$OUT"
cp -a "$HERE"/AndroidProducts.mk "$HERE"/BoardConfig.mk "$HERE"/twrp_mocha.mk "$HERE"/vendorsetup.sh \
	"$HERE"/recovery.fstab "$HERE"/recovery "$D/"
if [ -f "$ZIMG" ]; then cp "$ZIMG" "$D/prebuilt/zImage"; else : > "$D/prebuilt/zImage"; fi   # only packed by repack.py
cd "$FOX"
export ALLOW_MISSING_DEPENDENCIES=true LC_ALL=C FOX_BUILD_DEVICE=mocha
set +u
. build/envsetup.sh
lunch twrp_mocha-eng
mka -j12 adbd recoveryimage
set -u
P=$FOX/out/target/product/mocha
[ "${NOREPACK:-0}" = 1 ] && { ls -la "$P/ramdisk-recovery.img"; exit 0; }
stamp=$(date -u +%Y%m%d-%H%M)
python3 "$HERE/repack.py" "$ZIMG" "$P/ramdisk-recovery.img" "$DTB" "$OUT/OrangeFox-MiLux-mocha-$stamp.img"
sha256sum "$OUT/OrangeFox-MiLux-mocha-$stamp.img"
