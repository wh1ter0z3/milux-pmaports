#!/bin/sh
# SPDX-License-Identifier: GPL-3.0-or-later
# Copyright (C) 2026 psigod
# make-recovery-zip.sh: build MiLux-<version>-mocha-recovery.zip, the installer for Android recoveries (TWRP 3.x,
# TWRP 12.1, OrangeFox R12), from the output of image/build-image.sh. Run it on the build host (OCI), not on the
# laptop: it handles ~15 GB of images. docs/RECOVERY-ZIP.md explains the design.
#
# Usage: VERSION=1.0 BOOT=.../milux-boot-STAMP.img ROOT=.../milux-root-STAMP.img UBOOT=.../u-boot-mocha-upstream.img \
#        [OUT=dir] [WORK=dir] release/make-recovery-zip.sh
#   BOOT, ROOT  raw ext2/ext4 images from build-image.sh (not the .simg)
#   UBOOT       the Android boot image of upstream U-Boot (image/build-uboot.sh)
#   OUT         where the zip, its .sha256 and the payload images go (default ~/milux-recovery-zip/out)
#   WORK        scratch space, at least the size of ROOT free (default ~/milux-recovery-zip/work)
#   BOOT_MIB    size of the /boot filesystem in the zip (default 512: fits the stock 640 MiB APP too)
#   ALLOW_AUDIT_FAIL=1  build even if audit-rootfs.sh fails (test images only; never for a release)
#   TOS_SHA256  extra accepted TOS partition hashes (space separated) besides the tested PSCI 0.2 TLK
#   TOS_IMAGE   the tested TOS partition image (4 MiB, the PSCI 0.2 TLK): the installer writes it when the tablet
#               holds another NVIDIA TLK (stock MIUI's 2015 build has no PSCI 0.2). Must hash to the tested value.
#               Reference: Artem Bambalov (arttttt), TosForPSCI-0.2 (redistribution terms: VERIFY, docs/RECOVERY-ZIP.md)
#   BOOTLOGO=0  leave the boot logo step out of the zip (default 1: milux-bootlogo, armv7 static, built here from
#               release/bootlogo/milux-bootlogo.c, + bootlogo.sh + MiLux's pixels; no Xiaomi bytes)
#   LOGO_ORIG   dir with the stock RBL.img EBT.img boot0.img dumps (private, never in a repository): if set, the
#               armv7 helper is tested against them under qemu-arm-static (test/test-bootlogo.sh) before packing
#
# What it does to the images (file contents are not changed): /boot is shrunk to BOOT_MIB, the root filesystem to
# its minimum rounded up to 128 MiB (the tablet's initramfs grows it to the whole UDA partition at the first boot),
# and both are checked with e2fsck -f last, so that first-boot resize2fs accepts them. The payload images are kept
# in OUT with their hashes (payload.sha256): the offline test and the installer's read-back compare against them.
#
# Tools: e2fsprogs >= 1.47 (orphan_file); if the host's are older, Alpine's armv7 e2fsprogs from pmbootstrap's apk
# cache run under qemu-arm-static. The zip carries Alpine's armv7 busybox + musl loader (same cache) as the
# fallback for any tool a recovery lacks. python3 builds the zip (no zip64: the installer must stay readable by
# TWRP 3.x on Android 5.1; every entry and the whole zip stay below 2 GiB).
set -eu
HERE=$(cd "$(dirname "$0")" && pwd)
: "${VERSION:?set VERSION (e.g. 1.0)}"
: "${BOOT:?set BOOT to milux-boot-STAMP.img}"
: "${ROOT:?set ROOT to milux-root-STAMP.img}"
: "${UBOOT:?set UBOOT to u-boot-mocha-upstream.img}"
BASE=${BASE:-$HOME/milux-recovery-zip}
OUT=${OUT:-$BASE/out}
WORK=${WORK:-$BASE/work}
BOOT_MIB=${BOOT_MIB:-512}
SLICE_MIB=128
LNX_MIB=20                              # LNX (p22) is 20 MiB on every Mi Pad 1
APKCACHE=${APKCACHE:-$HOME/.local/var/pmbootstrap/cache_apk_armv7}
ZIPNAME=MiLux-$VERSION-mocha-recovery.zip
# the eMMC GPT of the Mi Pad 1 (p1..p29), checked by the installer before it writes anything
LAYOUT="NVC RMB EBT RBL DFI TOS EKS FB WB0 MSC USP MDM MLO MRO BKB PST MDA LOG MRW BKC BKD LNX LN1 SOS BKE APP AP1 CAC UDA"
# TOS partition (4 MiB) holding the Feb 2017 PSCI 0.2 TLK the MiLux kernel is tested with (dev tablet, 2026-12-28)
TOS_TESTED=a43f82678f9d8897a27f577b99545c2e9a325c2979cc074ff7df7d6758c7aed4
TOS_KNOWN="$TOS_TESTED ${TOS_SHA256:-}"
TOS_IMAGE=${TOS_IMAGE:-$HOME/milux-recovery-zip/tos/tos-psci-0.2.bin}
BOOTLOGO=${BOOTLOGO:-1}
BL_MILUX_RBL=1362bf4b010e9a22ce87dd372470565871a6c1f6893eb128a35ddef63798220b   # stock RBL + the penguin pictures
BL_DATA_RAW=ac0ad42a5cbb1cbc0b9e71cf11ff9c3465bc461f69efd250092bc6f7decf18dd    # bootlogo.bin
[ -f "$TOS_IMAGE" ] || { echo "make-recovery-zip: TOS_IMAGE $TOS_IMAGE missing" >&2; exit 1; }
[ "$(stat -c %s "$TOS_IMAGE")" = 4194304 ] && [ "$(sha256sum "$TOS_IMAGE" | cut -d ' ' -f 1)" = "$TOS_TESTED" ] ||
	{ echo "make-recovery-zip: TOS_IMAGE is not the tested 4 MiB PSCI 0.2 TLK" >&2; exit 1; }

for f in "$BOOT" "$ROOT" "$UBOOT"; do [ -f "$f" ] || { echo "missing: $f" >&2; exit 1; }; done
BOOT=$(readlink -f "$BOOT"); ROOT=$(readlink -f "$ROOT"); UBOOT=$(readlink -f "$UBOOT")
mkdir -p "$OUT" "$WORK"
avail=$(df -Pk "$WORK" | awk 'NR == 2 { print int($4 / 1048576) }')
[ "$avail" -ge 20 ] || { echo "only $avail GiB free on $WORK (keep >= 20 GiB free on the shared server)" >&2; exit 1; }

# ---- tools from pmbootstrap's armv7 apk cache: busybox + musl (zip fallback), e2fsprogs 1.47 (qemu) if needed
T=$WORK/tools
apk_x() {	# apk_x NAME: unpack the newest cached NAME-<ver>.apk into $T
	a=$(ls "$APKCACHE" | grep -E "^$1-[0-9]" | sort -V | tail -n 1)
	[ -n "$a" ] || { echo "$1 is not in $APKCACHE (pmbootstrap build/install fetches it)" >&2; exit 1; }
	tar -xzf "$APKCACHE/$a" -C "$T" 2>/dev/null || true
	echo "$a" >> "$T/APKS"
}
if [ ! -x "$T/bin/busybox" ]; then
	mkdir -p "$T"; : > "$T/APKS"
	for p in busybox musl e2fsprogs e2fsprogs-extra e2fsprogs-libs libblkid libuuid libcom_err libeconf libgcc; do apk_x $p; done
fi
host_ok() { command -v "$1" >/dev/null 2>&1 && "$1" -V 2>&1 | grep -qE ' 1\.(4[7-9]|[5-9][0-9])'; }
if host_ok e2fsck && host_ok resize2fs; then
	E2() { "$@"; }
else
	command -v qemu-arm-static >/dev/null || { echo "need e2fsprogs >= 1.47 or qemu-arm-static" >&2; exit 1; }
	E2() { _e2p=$1; shift; for _e2d in sbin usr/sbin; do [ -x "$T/$_e2d/$_e2p" ] && break; done
	       qemu-arm-static -L "$T" "$T/$_e2d/$_e2p" "$@"; }
fi
fsck_f() { E2 e2fsck -fy "$1" >/dev/null || [ $? -le 1 ] || { echo "e2fsck failed on $1" >&2; exit 1; }; }
blocks() { E2 dumpe2fs -h "$1" 2>/dev/null | awk -F: '$1 == "Block count" { gsub(/ /, "", $2); print $2 }'; }

# ---- payload images
echo "== /boot (APP)"
cp --sparse=always "$BOOT" "$WORK/app.img"
fsck_f "$WORK/app.img"
want=$((BOOT_MIB * 256))
if [ "$(blocks "$WORK/app.img")" -gt "$want" ]; then
	E2 resize2fs "$WORK/app.img" "$want" >/dev/null
fi
truncate -s $((BOOT_MIB * 1048576)) "$WORK/app.img"
fsck_f "$WORK/app.img"

echo "== root (UDA)"
cp --sparse=always "$ROOT" "$WORK/uda.img"
fsck_f "$WORK/uda.img"
E2 resize2fs -M "$WORK/uda.img" >/dev/null 2>&1
b=$(blocks "$WORK/uda.img")
s=$((SLICE_MIB * 256))
b=$(( (b + s - 1) / s * s ))
E2 resize2fs "$WORK/uda.img" "$b" >/dev/null 2>&1
truncate -s $((b * 4096)) "$WORK/uda.img"
fsck_f "$WORK/uda.img"
echo "root filesystem: $((b / 256)) MiB in the zip (grown to the partition at the first boot)"

echo "== U-Boot (LNX)"
cp "$UBOOT" "$WORK/lnx.img"
truncate -s $((LNX_MIB * 1048576)) "$WORK/lnx.img"
head -c 8 "$WORK/lnx.img" | grep -q 'ANDROID!' || { echo "$UBOOT is not an Android boot image" >&2; exit 1; }

echo "== audit"
if sh "$HERE/audit-rootfs.sh" "$WORK/uda.img" "$WORK/app.img" > "$OUT/audit-$VERSION.txt" 2>&1; then
	echo "audit passed"
else
	cat "$OUT/audit-$VERSION.txt"
	[ "${ALLOW_AUDIT_FAIL:-0}" = 1 ] || { echo "audit failed: not building a release zip from this image" >&2; exit 1; }
	echo "audit FAILED (ALLOW_AUDIT_FAIL=1: test zip only, never publish it)"
fi

# ---- slices
Z=$WORK/zip
rm -rf "$Z"; mkdir -p "$Z/META-INF/com/google/android" "$Z/milux/payload" "$Z/milux/bin"
MAN=$WORK/manifest.slices; : > "$MAN"
mkslices() {	# mkslices PART IMAGE PREFIX
	mib=$(( $(stat -c %s "$2") / 1048576 ))
	o=0; jobs=0
	while [ $o -lt "$mib" ]; do
		l=$SLICE_MIB; [ $((o + l)) -gt "$mib" ] && l=$((mib - o))
		f=$3.$(printf %03d $((o / SLICE_MIB))).gz
		( dd if="$2" bs=1M skip=$o count=$l status=none | gzip -9 -n > "$Z/milux/payload/$f" ) &
		echo "$1 $o $l $f" >> "$MAN.$3"
		o=$((o + l)); jobs=$((jobs + 1))
		[ $((jobs % 6)) = 0 ] && wait
	done
	wait
	while read -r p o l f; do
		raw=$(dd if="$2" bs=1M skip=$o count=$l status=none | sha256sum | cut -d ' ' -f 1)
		gz=$(sha256sum "$Z/milux/payload/$f" | cut -d ' ' -f 1)
		echo "slice $p $o $l $raw $gz $f" >> "$MAN"
	done < "$MAN.$3"
	rm -f "$MAN.$3"
}
# write order: root, then /boot, then U-Boot last (until LNX changes, the stock boot path is untouched)
mkslices UDA "$WORK/uda.img" uda
mkslices APP "$WORK/app.img" app
mkslices LNX "$WORK/lnx.img" lnx
# the trusted OS image (written by the installer only over another NVIDIA TLK, last of all)
gzip -9 -n -c "$TOS_IMAGE" > "$Z/milux/payload/tos.img.gz"

# the boot logo step: the tool, the script, MiLux's own pixels
if [ "$BOOTLOGO" = 1 ]; then
	echo "== boot logo"
	mkdir -p "$Z/milux/bootlogo"
	sh "$HERE/bootlogo/build-helper.sh" "$WORK/milux-bootlogo" armv7
	[ "$(gunzip -c "$HERE/bootlogo/bootlogo.bin.gz" | sha256sum | cut -d ' ' -f 1)" = "$BL_DATA_RAW" ] ||
		{ echo "bootlogo.bin.gz is not the tested picture data" >&2; exit 1; }
	if [ -n "${LOGO_ORIG:-}" ]; then
		HELPER=$WORK/milux-bootlogo HELPER_QEMU=qemu-arm-static BLTEST=$WORK/bootlogo-test LOGO_ORIG=$LOGO_ORIG \
			bash "$HERE/test/test-bootlogo.sh" > "$OUT/bootlogo-test-$VERSION.txt" 2>&1 ||
			{ tail -n 20 "$OUT/bootlogo-test-$VERSION.txt"; echo "the boot logo test failed" >&2; exit 1; }
		tail -n 1 "$OUT/bootlogo-test-$VERSION.txt"
		rm -rf "$WORK/bootlogo-test"
	fi
	install -m 755 "$WORK/milux-bootlogo" "$Z/milux/bootlogo/milux-bootlogo"
	install -m 644 "$HERE/recovery/bootlogo.sh" "$Z/milux/bootlogo/bootlogo.sh"
	install -m 644 "$HERE/bootlogo/bootlogo.bin.gz" "$Z/milux/bootlogo/bootlogo.bin.gz"
	{
		echo "milux-bootlogo: built from release/bootlogo/milux-bootlogo.c (GPL-3.0-or-later, MiLux),"
		echo "  linked statically with musl ($(cat "$WORK/milux-bootlogo.musl"), MIT, https://musl.libc.org)"
		echo "bootlogo.sh: release/recovery/bootlogo.sh (GPL-3.0-or-later)"
		echo "bootlogo.bin.gz: the MiLux penguin boot logo (128x120) and fastboot picture (506x656) as raw B G R 0 pixels,"
		echo "  = release/bootlogo/*.png. No Xiaomi code or data is in this zip: the tool patches the tablet's own"
		echo "  bootloader copy (RBL) and re-signs the tablet's own BCT."
	} > "$Z/milux/bootlogo/SOURCES.txt"
	rm -f "$WORK/milux-bootlogo" "$WORK/milux-bootlogo.musl"
fi

{
	echo "format 1"
	echo "version $VERSION"
	echo "device mocha"
	echo "layout $LAYOUT"
	for h in $TOS_KNOWN; do echo "tos-sha256 $h"; done
	echo "tos-image $TOS_TESTED $(sha256sum "$Z/milux/payload/tos.img.gz" | cut -d ' ' -f 1) tos.img.gz"
	if [ "$BOOTLOGO" = 1 ]; then
		for f in milux-bootlogo bootlogo.sh bootlogo.bin.gz; do
			echo "bootlogo-file $f $(sha256sum "$Z/milux/bootlogo/$f" | cut -d ' ' -f 1)"
		done
		echo "bootlogo-data $BL_DATA_RAW"
		echo "bootlogo-rbl $BL_MILUX_RBL"
	fi
	echo "part LNX 22 $(( $(stat -c %s "$WORK/lnx.img") / 512 ))"
	echo "part APP 26 $(( $(stat -c %s "$WORK/app.img") / 512 ))"
	echo "part UDA 29 $(( $(stat -c %s "$WORK/uda.img") / 512 ))"
	cat "$MAN"
} > "$Z/milux/manifest"

install -m 755 "$HERE/recovery/update-binary" "$Z/META-INF/com/google/android/update-binary"
install -m 644 "$HERE/recovery/updater-script" "$Z/META-INF/com/google/android/updater-script"
printf 'milux\n' | gzip -9 -n > "$Z/milux/selftest.gz"
install -m 755 "$T/bin/busybox" "$Z/milux/bin/busybox"
install -m 755 "$T/lib/ld-musl-armhf.so.1" "$Z/milux/bin/ld-musl-armhf.so.1"
{
	echo "Fallback tools for recoveries that lack one (Alpine Linux armv7 packages, unmodified):"
	grep -E '^(busybox|musl)-[0-9]' "$T/APKS"
	echo "busybox: GPL-2.0-only, source https://busybox.net and Alpine aports main/busybox"
	echo "musl: MIT, source https://musl.libc.org and Alpine aports main/musl"
} > "$Z/milux/bin/SOURCES.txt"
cat > "$Z/README.txt" <<EOF
MiLux $VERSION for the Xiaomi Mi Pad 1 (mocha): installer for TWRP / OrangeFox.

THIS ERASES ANDROID AND ALL DATA ON THE TABLET. Back up all partitions in the recovery first.
Put this zip on a microSD card or USB stick (not internal storage) or use adb sideload, then
Install it from the recovery. It writes UDA (MiLux root), APP (MiLux /boot) and LNX (U-Boot),
and TOS when needed, after checking the device, the partition layout, the trusted OS, the
battery and every checksum. Last, on the stock bootloader only, it puts the MiLux logo into the
bootloader (RBL and the BCT in boot0; backups go next to the zip). To keep the Mi logo, put an
empty file named milux-keep-mi-logo next to the zip.
Guide: https://github.com/wh1ter0z3/milux-pmaports/blob/main/docs/INSTALL.md
EOF
(cd "$Z" && find . -type f ! -name SHA256SUMS | sort | sed 's|^\./||' | xargs sha256sum > milux/SHA256SUMS)

# ---- the zip: payload stored (already gzip), the rest deflated; fixed timestamps; no zip64
rm -f "$OUT/$ZIPNAME"
python3 - "$Z" "$OUT/$ZIPNAME" <<'PY'
import os, sys, zipfile
src, dst = sys.argv[1], sys.argv[2]
files = []
for root, _, names in os.walk(src):
    for n in names:
        p = os.path.join(root, n)
        files.append(os.path.relpath(p, src))
# META-INF first (recoveries look for update-binary), payload last
files.sort(key=lambda f: (not f.startswith("META-INF/"), f.startswith("milux/payload/"), f))
with zipfile.ZipFile(dst, "w", allowZip64=False) as z:
    for f in files:
        p = os.path.join(src, f)
        if os.path.getsize(p) >= 2**31:
            sys.exit("entry over 2 GiB: " + f)
        zi = zipfile.ZipInfo(f, date_time=(2026, 1, 1, 0, 0, 0))
        zi.external_attr = (os.stat(p).st_mode & 0o777 | 0o100000) << 16
        zi.compress_type = zipfile.ZIP_STORED if f.startswith("milux/payload/") else zipfile.ZIP_DEFLATED
        with open(p, "rb") as fh:
            z.writestr(zi, fh.read())
if os.path.getsize(dst) >= 2**31:
    os.unlink(dst)
    sys.exit("the zip is over 2 GiB: TWRP 3.x cannot read it")
PY
(cd "$OUT" && sha256sum "$ZIPNAME" > "$ZIPNAME.sha256")
for p in uda app lnx; do mv -f "$WORK/$p.img" "$OUT/milux-$p-$VERSION.img"; done
(cd "$OUT" && sha256sum milux-uda-$VERSION.img milux-app-$VERSION.img milux-lnx-$VERSION.img > payload-$VERSION.sha256
 { echo "source images:"; sha256sum "$BOOT" "$ROOT" "$UBOOT"; } >> payload-$VERSION.sha256)
rm -rf "$Z" "$MAN"
ls -l "$OUT/$ZIPNAME"; cat "$OUT/$ZIPNAME.sha256"
