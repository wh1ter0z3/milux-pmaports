#!/bin/sh
# SPDX-License-Identifier: GPL-3.0-or-later
# Copyright (C) 2026 psigod
# customize-rootfs.sh ROOTFS USERNAME [INPUTS]
#
# Runs as root on the build host between `pmbootstrap install --no-image` and the image run (build-image.sh).
# It turns the freshly installed rootfs into MiLux:
#   - the MiLux shell for USERNAME (milux-shell-setup, from the milux-shell package);
#   - the display manager: tinydm autologin until a PIN is set (milux-lock's milux-encrypt-home switches to
#     greetd);
#   - optionally, firmware you extracted from your own tablet (INPUTS, see docs/FIRMWARE.md):
#       INPUTS/tfa9890/*                     speaker amplifier DSP files  -> /usr/lib/firmware/tfa9890/
#       INPUTS/xiaomi/mocha-sensorhub.bin    sensor hub application       -> /usr/lib/firmware/xiaomi/
#       INPUTS/camera-isp/isp-ov5693.bin     front camera ISP settings    -> /usr/lib/firmware/nvidia/tegra124/
#       INPUTS/brcm/BCM4354.xiaomi,mocha.hcd Bluetooth patchram           -> /usr/lib/firmware/brcm/
#     These are proprietary: an image built with them is for your own tablet only, never publish it.
set -eu
R=$1
U=$2
IN=${3:-}

[ -d "$R/usr/share/sxmo" ] || { echo "$R is not a MiLux (Sxmo) rootfs" >&2; exit 1; }

inst() { # inst MODE SRC DST
	install -D -m "$1" "$2" "$3"
}

## --- firmware from the owner's own tablet (optional) ---
if [ -n "$IN" ]; then
	FW=$R/usr/lib/firmware
	for f in "$IN"/tfa9890/*; do
		if [ -e "$f" ]; then inst 644 "$f" "$FW/tfa9890/$(basename "$f")"; fi
	done
	for f in xiaomi/mocha-sensorhub.bin camera-isp/isp-ov5693.bin brcm/BCM4354.xiaomi,mocha.hcd; do
		case $f in
			camera-isp/*) dst=$FW/nvidia/tegra124/${f#*/} ;;
			*) dst=$FW/$f ;;
		esac
		if [ -e "$IN/$f" ]; then inst 644 "$IN/$f" "$dst"; fi
	done
fi

## --- display manager for a fresh, unencrypted home: tinydm autologin until the PIN is set ---
if [ -e "$R/usr/lib/systemd/system/tinydm.service" ]; then
	ln -sfn /usr/lib/systemd/system/tinydm.service "$R/etc/systemd/system/display-manager.service"
fi
rm -f "$R/etc/systemd/system/multi-user.target.wants/greetd.service" "$R/etc/systemd/system/graphical.target.wants/greetd.service"

## --- the MiLux shell for the user ---
sh "$R/usr/bin/milux-shell-setup" --rootfs "$R" --user "$U"

# Pin the packages MiLux patches (they have the same names as Alpine's/postmarketOS's): "apk upgrade" must never
# replace them with the stock ones (no Tegra GPU fixes, no NB12 video path, ...). New MiLux builds update them.
PIN="linux-postmarketos-grate device-xiaomi-mocha gst-plugins-bad wvkbd wvkbd-mobintl"
PIN="$PIN $(awk -F: '$1 == "P" && $2 ~ /^mesa($|-)/ { print $2 }' "$R/lib/apk/db/installed" | tr '\n' ' ')"
for p in $PIN; do
	v=$(awk -F: -v p="$p" '$1 == "P" { n = $2 } $1 == "V" && n == p { print $2; exit }' "$R/lib/apk/db/installed")
	[ -n "$v" ] || continue
	grep -v -E "^$p([<>=~].*)?\$" "$R/etc/apk/world" > "$R/etc/apk/world.new" || true
	echo "$p=$v" >> "$R/etc/apk/world.new"
	sort -u "$R/etc/apk/world.new" > "$R/etc/apk/world"; rm -f "$R/etc/apk/world.new"
	echo "pinned $p=$v"
done
echo "customize-rootfs: done"
