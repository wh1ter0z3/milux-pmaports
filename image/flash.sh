#!/bin/sh
# SPDX-License-Identifier: GPL-3.0-or-later
# Copyright (C) 2026 psigod
# Flash MiLux to a Mi Pad 1 in stock fastboot: U-Boot to LNX (fastboot "boot"), the MiLux boot partition to APP
# ("system") and its root to UDA ("userdata"). This ERASES Android and everything on the tablet's user data.
#
# The speaker amplifiers' DSP files, the Bluetooth patch and the camera tuning are Xiaomi's and live on the
# Android system partition that flashing overwrites; MiLux can't ship them. With -t the script saves them first:
# it boots TWRP from RAM (nothing is written), copies them to a folder on this computer, flashes MiLux, and after
# MiLux's first boot copies them onto the tablet (milux-firmware-import) over USB and reboots.
#
# Usage: ./flash.sh [-t twrp.img] [-f firmware-dir] [image dir]
#        ./flash.sh --import firmware-dir        only the last step, on a running MiLux (USB networking)
#   image dir: u-boot-mocha-upstream.img and milux-boot-*.simg / milux-root-*.simg (or boot.simg / root.simg)
#   -t twrp.img      a TWRP recovery image for the Mi Pad 1, booted from RAM to save the stock firmware
#   -f dir           where the firmware is saved (default ./mocha-stock-firmware); if it already holds the
#                    files (an earlier run), TWRP isn't needed
#   --no-firmware    flash without saving firmware (speakers then run without their DSP, Bluetooth on ROM)
# Set SERIAL=<fastboot serial> when more than one device is in fastboot.
set -e
FW_DIR=./mocha-stock-firmware
TWRP=""
NO_FW=0
IMPORT_ONLY=0
TABLET=${MILUX_TABLET:-user@172.16.42.1}	# MiLux over USB networking
while [ $# -gt 0 ]; do
	case $1 in
	-t) TWRP=$2; shift 2 ;;
	-f) FW_DIR=$2; shift 2 ;;
	--no-firmware) NO_FW=1; shift ;;
	--import) IMPORT_ONLY=1; FW_DIR=$2; shift 2 ;;
	-h|--help) sed -n '4,20p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
	*) break ;;
	esac
done
D=${1:-.}
FB="fastboot ${SERIAL:+-s $SERIAL}"
ADB="adb ${SERIAL:+-s $SERIAL}"

have_fw() { [ -f "$FW_DIR/etc/firmware/tfa9890_boot.patch" ]; }

# --- stock firmware: TWRP from RAM, adb pull from the stock system partition ---
save_firmware() {
	command -v adb >/dev/null || { echo "adb is needed to save the firmware (Android platform tools)" >&2; exit 1; }
	[ -f "$TWRP" ] || { echo "missing TWRP image: $TWRP" >&2; exit 1; }
	echo "Booting TWRP from RAM to save the stock firmware (nothing is written to the tablet)..."
	$FB boot "$TWRP"
	echo "Waiting for TWRP (up to 2 minutes)..."
	i=0
	until $ADB get-state 2>/dev/null | grep -q recovery; do
		i=$((i + 1)); [ $i -le 60 ] || { echo "TWRP did not come up on adb" >&2; exit 1; }
		sleep 2
	done
	sleep 3	# TWRP mounts its partitions right after adb starts
	# the stock system partition, read-only: /system, or /system_root/system on newer TWRP builds
	SYS=$($ADB shell 'mount -o ro /system >/dev/null 2>&1; mount -o ro /system_root >/dev/null 2>&1;
		for d in /system /system_root/system /system_root; do
			[ -f $d/etc/firmware/tfa9890_boot.patch ] && { echo $d; exit; }; done' | tr -d '\r')
	if [ -z "$SYS" ]; then
		echo "The stock firmware (etc/firmware/tfa9890_boot.patch) is not on this tablet's system partition." >&2
		echo "Is Android (MIUI) still installed? Restore it, or flash with --no-firmware." >&2
		$ADB reboot bootloader; exit 1
	fi
	mkdir -p "$FW_DIR/etc" "$FW_DIR/vendor/lib"
	$ADB pull "$SYS/etc/firmware" "$FW_DIR/etc/" >/dev/null
	$ADB pull "$SYS/vendor/lib/libnvodm_imager.so" "$FW_DIR/vendor/lib/" >/dev/null 2>&1 ||
		echo "note: vendor/lib/libnvodm_imager.so not found (camera colour tuning stays generic)"
	have_fw || { echo "copying the firmware failed" >&2; $ADB reboot bootloader; exit 1; }
	echo "Saved: $(ls "$FW_DIR/etc/firmware" | grep -c .) firmware files in $FW_DIR (keep this folder)."
	$ADB reboot bootloader
	echo "Waiting for fastboot..."
	i=0
	until $FB getvar product 2>&1 | grep -q "product: Mocha"; do
		i=$((i + 1)); [ $i -le 60 ] || { echo "the tablet did not come back to fastboot" >&2; exit 1; }
		sleep 2
	done
}

# --- after the first boot: copy the firmware to MiLux and install it ---
import_firmware() {
	have_fw || { echo "no stock firmware in $FW_DIR" >&2; exit 1; }
	host=${TABLET#*@}
	echo "Waiting for MiLux on USB ($host, up to 5 minutes; keep the cable in)..."
	i=0
	until nc -z -w 2 "$host" 22 2>/dev/null || (exec 3<>"/dev/tcp/$host/22") 2>/dev/null; do
		i=$((i + 1)); [ $i -le 150 ] || { echo "MiLux did not come up on USB. Later: $0 --import $FW_DIR" >&2; exit 1; }
		sleep 2
	done
	sleep 5
	echo "Copying the firmware to the tablet. Enter the tablet's PIN when asked (147147 on a fresh install)."
	ctl=$(mktemp -u /tmp/milux-flash.XXXXXX)
	# one connection, reused: the PIN is asked once for the login and once for sudo
	ssh -fN -M -S "$ctl" -o ControlPersist=300 -o StrictHostKeyChecking=accept-new \
		-o UserKnownHostsFile="$FW_DIR/.known_hosts" "$TABLET"
	tar -C "$FW_DIR" -cf - etc vendor 2>/dev/null |
		ssh -S "$ctl" "$TABLET" 'rm -rf ~/.stock-firmware && mkdir ~/.stock-firmware && tar -xf - -C ~/.stock-firmware'
	ssh -S "$ctl" -t "$TABLET" 'sudo sh -c "milux-firmware-import ~$(id -un)/.stock-firmware"; rc=$?;
		rm -rf ~/.stock-firmware; [ $rc = 0 ] && { echo "Rebooting so the speakers load their firmware..."; sudo reboot; }; exit $rc'
	rc=$?
	ssh -S "$ctl" -O exit "$TABLET" 2>/dev/null || true
	[ $rc = 0 ] || [ $rc = 255 ] || { echo "the import failed ($rc); try again: $0 --import $FW_DIR" >&2; exit 1; }
	echo "Firmware installed; the tablet reboots."
}

if [ $IMPORT_ONLY = 1 ]; then
	import_firmware
	exit 0
fi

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

if [ $NO_FW = 0 ] && ! have_fw; then
	if [ -z "$TWRP" ]; then
		echo "MiLux needs the speaker, Bluetooth and camera files from this tablet's Android, which flashing erases." >&2
		echo "Run again with -t <twrp.img> to save them first, or with --no-firmware to skip (no speaker DSP)." >&2
		exit 1
	fi
	save_firmware
fi

echo "About to write:"
echo "  boot (LNX)      <- $UB"
echo "  system (APP)    <- $BOOT"
echo "  userdata (UDA)  <- $ROOT"
[ $NO_FW = 0 ] && echo "  stock firmware saved in $FW_DIR (installed after the first boot)"
echo "Android and all data on the tablet will be erased. Did you take a full backup (TWRP)?"
printf 'Type "yes" to flash: '
read -r ans
[ "$ans" = yes ] || { echo "nothing written"; exit 1; }
$FB flash boot "$UB"
$FB flash system "$BOOT"
$FB flash userdata "$ROOT"
$FB reboot
echo "Flashed. First boot takes a minute; the MiLux setup opens after the login (PIN 147147 on a fresh install)."
echo "64 GB model: grow the root filesystem once: sudo resize2fs /dev/mmcblk0p29"
[ $NO_FW = 1 ] && exit 0
import_firmware
