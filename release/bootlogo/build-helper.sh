#!/bin/sh
# SPDX-License-Identifier: GPL-3.0-or-later
# Copyright (C) 2026 psigod
# build-helper.sh: build milux-bootlogo (milux-bootlogo.c, no dependencies besides libc).
#
# Usage: release/bootlogo/build-helper.sh OUT armv7|native
#   armv7   static, musl, for the recovery zip (TWRP runs a 32-bit kernel on the Tegra K1): Ubuntu's
#           arm-linux-gnueabihf-gcc as the compiler, Alpine's armv7 musl-dev (crt*.o, libc.a, headers) from
#           pmbootstrap's apk cache as the C library. Build host: OCI. Nothing is installed.
#   native  the build host's cc, static if possible, for the offline tests.
set -eu
HERE=$(cd "$(dirname "$0")" && pwd)
OUT=${1:?usage: build-helper.sh OUT armv7|native}
ARCH=${2:?usage: build-helper.sh OUT armv7|native}
SRC=$HERE/milux-bootlogo.c
CFLAGS="-O2 -Wall -Wextra -Werror -fno-strict-aliasing"
case $ARCH in
	native)
		cc $CFLAGS -static -o "$OUT" "$SRC" 2>/dev/null || cc $CFLAGS -o "$OUT" "$SRC"
		;;
	armv7)
		APKCACHE=${APKCACHE:-$HOME/.local/var/pmbootstrap/cache_apk_armv7}
		CC=${CC:-arm-linux-gnueabihf-gcc}
		a=$(ls "$APKCACHE" | grep -E '^musl-dev-[0-9]' | sort -V | tail -n 1)
		[ -n "$a" ] || { echo "musl-dev is not in $APKCACHE" >&2; exit 1; }
		SYS=$(mktemp -d "${TMPDIR:-$HOME}/milux-bootlogo-sysroot.XXXXXX")
		trap 'rm -rf "$SYS"' EXIT
		tar -xzf "$APKCACHE/$a" -C "$SYS" 2>/dev/null || true
		L=$SYS/usr/lib
		[ -f "$L/libc.a" ] && [ -f "$L/crt1.o" ] || { echo "$a has no libc.a/crt1.o" >&2; exit 1; }
		$CC $CFLAGS -march=armv7-a -mfpu=vfpv3-d16 -mfloat-abi=hard -static -nostdinc -nostdlib \
			-isystem "$SYS/usr/include" -isystem "$($CC -print-file-name=include)" \
			-o "$OUT" "$L/crt1.o" "$L/crti.o" "$($CC -print-file-name=crtbeginT.o)" "$SRC" \
			-Wl,--start-group "$L/libc.a" "$($CC -print-libgcc-file-name)" -Wl,--end-group \
			"$($CC -print-file-name=crtend.o)" "$L/crtn.o"
		arm-linux-gnueabihf-strip "$OUT" 2>/dev/null || true
		echo "$a" > "$OUT.musl"
		;;
	*) echo "unknown arch $ARCH" >&2; exit 1 ;;
esac
if [ "$ARCH" = armv7 ] && command -v qemu-arm-static >/dev/null; then
	r=$(qemu-arm-static "$OUT" selftest)
else
	r=$("$OUT" selftest)
fi
[ "$r" = ok ] || { echo "$OUT: self-test failed" >&2; exit 1; }
echo "built $OUT ($(stat -c %s "$OUT") bytes)"
