#!/bin/bash
# SPDX-License-Identifier: GPL-3.0-or-later
# Copyright (C) 2026 psigod
# build.sh: MiLux OrangeFox for mocha, on the build host (OCI). Needs the fox_12.1 sources (OrangeFox sync:
# orangefox_sync.sh --branch 12.1) and the MiLux recovery kernel built (../kernel/build.sh).
#   FOX   fox_12.1 checkout (default ~/mocha/fox/fox_12.1)
#   KSRC  the built kernel tree (default ~/mocha/fox/kernel/src)
#   OUT   where the image goes (default ~/mocha/fox/out)
set -eu
HERE=$(cd "$(dirname "$0")" && pwd)
FOX=${FOX:-$HOME/mocha/fox/fox_12.1}; KSRC=${KSRC:-$HOME/mocha/fox/kernel/src}; OUT=${OUT:-$HOME/mocha/fox/out}
ZIMG=$KSRC/arch/arm/boot/zImage; DTB=$KSRC/arch/arm/boot/dts/nvidia/tegra124-xiaomi-mocha.dtb
[ -f "$ZIMG" ] && [ -f "$DTB" ] || { echo "build the kernel first ($ZIMG, $DTB)" >&2; exit 1; }
D=$FOX/device/xiaomi/mocha
rm -rf "$D"; mkdir -p "$D/prebuilt" "$OUT"
cp -a "$HERE"/AndroidProducts.mk "$HERE"/BoardConfig.mk "$HERE"/twrp_mocha.mk "$HERE"/vendorsetup.sh \
	"$HERE"/recovery.fstab "$HERE"/recovery "$D/"
cp "$ZIMG" "$D/prebuilt/zImage"
cd "$FOX"
export ALLOW_MISSING_DEPENDENCIES=true LC_ALL=C FOX_BUILD_DEVICE=mocha
set +u
. build/envsetup.sh
lunch twrp_mocha-eng
mka -j12 adbd recoveryimage
set -u
P=$FOX/out/target/product/mocha
stamp=$(date -u +%Y%m%d-%H%M)
python3 "$HERE/repack.py" "$ZIMG" "$P/ramdisk-recovery.img" "$DTB" "$OUT/OrangeFox-MiLux-mocha-$stamp.img"
sha256sum "$OUT/OrangeFox-MiLux-mocha-$stamp.img"
