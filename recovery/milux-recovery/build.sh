#!/bin/sh
# SPDX-License-Identifier: GPL-3.0-or-later
# Copyright (C) 2026 psigod
# build.sh: the MiLux recovery initramfs (armv7) on the build host (OCI): busybox, musl and OpenSSL from the
# pmbootstrap apk cache, milux-recovery-ui built static against Alpine's musl, packed as an XZ cpio.
#   APKCACHE  (default ~/.local/var/pmbootstrap/cache_apk_armv7)   OUT (default ~/mocha/milux-recovery)
#   REL       milux-pmaports release/ (the boot logo tool, script and pixels; default ../../release)
set -eu
HERE=$(cd "$(dirname "$0")" && pwd)
APK=${APKCACHE:-$HOME/.local/var/pmbootstrap/cache_apk_armv7}
OUT=${OUT:-$HOME/mocha/milux-recovery}
R=$OUT/rootfs
rm -rf "$OUT"; mkdir -p "$R"
pick() { ls "$APK" | grep -E "^$1-[0-9]" | sort -V | tail -n 1; }
for p in musl busybox libcrypto3 libssl3 openssl; do
	a=$(pick $p); [ -n "$a" ] || { echo "no $p in $APK" >&2; exit 1; }
	tar -xzf "$APK/$a" -C "$R" 2>/dev/null || true
	echo "$a" >> "$OUT/APKS"
done
rm -f "$R"/.PKGINFO "$R"/.SIGN.* "$R"/.pre-* "$R"/.post-* "$R"/.trigger
SYS=$(mktemp -d "${TMPDIR:-$HOME}/milux-recovery-sysroot.XXXXXX"); trap 'rm -rf "$SYS"' EXIT
for p in musl-dev linux-headers; do tar -xzf "$APK/$(pick $p)" -C "$SYS" 2>/dev/null || true; done
CC=${CC:-arm-linux-gnueabihf-gcc}; L=$SYS/usr/lib
$CC -O2 -Wall -Wextra -march=armv7-a -mfpu=vfpv3-d16 -mfloat-abi=hard -static -nostdinc -nostdlib \
	-isystem "$SYS/usr/include" -isystem "$($CC -print-file-name=include)" -I"$HERE" \
	-o "$R/bin/milux-recovery-ui" "$L/crt1.o" "$L/crti.o" "$($CC -print-file-name=crtbeginT.o)" "$HERE/milux-recovery-ui.c" \
	-Wl,--start-group "$L/libc.a" "$($CC -print-libgcc-file-name)" -Wl,--end-group "$($CC -print-file-name=crtend.o)" "$L/crtn.o"
arm-linux-gnueabihf-strip "$R/bin/milux-recovery-ui"
install -m 755 "$HERE/init" "$R/init"
mkdir -p "$R/etc/milux-recovery" "$R/proc" "$R/sys" "$R/dev" "$R/tmp" "$R/run" "$R/mnt" "$R/external_sd" "$R/usb-otg"
install -m 644 "$HERE/main.sh" "$R/etc/milux-recovery/main.sh"
install -m 644 "$HERE/zip-signing.pub" "$R/etc/milux-recovery/zip-signing.pub"
install -m 644 "$HERE/default.prop" "$R/default.prop"
# the boot logo step (the installer's): tool, script, the penguin pixels (milux-pmaports release/)
REL=${REL:-$HERE/../../release}
sh "$REL/bootlogo/build-helper.sh" "$OUT/milux-bootlogo" armv7 >/dev/null
install -D -m 755 "$OUT/milux-bootlogo" "$R/usr/libexec/milux/milux-bootlogo"
install -D -m 644 "$REL/bootlogo/bootlogo.bin.gz" "$R/usr/share/milux/bootlogo.bin.gz"
install -m 644 "$REL/recovery/bootlogo.sh" "$R/etc/milux-recovery/bootlogo.sh"
(cd "$R" && find . | sort | cpio -o -H newc -R 0:0 2>/dev/null) | xz -9 --check=crc32 > "$OUT/initramfs.cpio.xz"
ls -la "$OUT/initramfs.cpio.xz"; cat "$OUT/APKS"
