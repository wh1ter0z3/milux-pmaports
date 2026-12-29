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
#   - the security defaults of a release image (MILUX_PIN_UNSET=1 from build-image.sh when no PASSFILE was given):
#     /etc/milux/pin-unset (the first-run setup asks for the PIN; until then no lock screen and no SSH), the SSH
#     server off (also --no-sshd), USB networking off (milux-security; Settings > Developer options turns it on),
#     no passwordless sudo (the owner is in wheel: sudo asks for the PIN, which is the login password);
#   - the first-boot import of the tablet's own firmware that flash.sh puts on the boot partition;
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

## --- security defaults ---
mkdir -p "$R/etc/milux"
if [ "${MILUX_PIN_UNSET:-1}" = 1 ]; then
	echo "$U" > "$R/etc/milux/pin-unset"; chmod 644 "$R/etc/milux/pin-unset"
else
	rm -f "$R/etc/milux/pin-unset"
fi
rm -f "$R/etc/milux/usbnet"                     # USB networking: off until Developer options turns it on
# the SSH server: off (pmbootstrap --no-sshd writes a preset; this also drops any enablement link)
rm -f "$R"/etc/systemd/system/*.wants/sshd.service "$R"/etc/systemd/system/*.wants/sshd.socket
# sudo: never passwordless. /etc/sudoers.d/90-debug was a temporary rule on the development tablet; make sure no
# such rule reaches an image, whatever put it there
rm -f "$R/etc/sudoers.d/90-debug"
if grep -rqs '^[^#]*NOPASSWD' "$R/etc/sudoers" "$R/etc/sudoers.d"; then
	echo "customize-rootfs: passwordless sudo rule in the rootfs:" >&2
	grep -rns '^[^#]*NOPASSWD' "$R/etc/sudoers" "$R/etc/sudoers.d" >&2
	exit 1
fi
grep -q '^%wheel[[:space:]].*ALL' "$R/etc/sudoers" || echo "customize-rootfs: warning: no %wheel rule in /etc/sudoers" >&2
awk -F: -v u="$U" '$1 == "wheel" { n = split($4, m, ","); for (i = 1; i <= n; i++) if (m[i] == u) f = 1 } END { exit !f }' \
	"$R/etc/group" || { echo "customize-rootfs: $U is not in the wheel group" >&2; exit 1; }

## --- first boot: the tablet's own firmware that flash.sh put on the boot partition ---
inst 755 /dev/stdin "$R/usr/local/libexec/milux-firmware-firstboot" <<'FW'
#!/bin/sh
# MiLux first boot: install the speaker, Bluetooth and camera files that flash.sh copied from this tablet's
# Android onto the boot partition (milux-firmware-import), keep the archive as /boot/milux-firmware-saved.tar.gz
# (a later reinstall from the recovery zip carries it over: the Android it came from is gone by then) and
# restart once.
set -u
A=/boot/milux-stock-firmware.tar.gz
T=$(mktemp -d /var/tmp/milux-fw-stage.XXXXXX) || exit 1
if tar -xzf "$A" -C "$T" && milux-firmware-import "$T"; then
	rm -rf "$T"; mv -f "$A" /boot/milux-firmware-saved.tar.gz; sync
	echo "milux-firmware-firstboot: the tablet's firmware is installed; restarting"
	systemctl --no-block reboot
else
	rm -rf "$T"; mv -f "$A" "$A.failed"
	echo "milux-firmware-firstboot: the import failed; kept as $A.failed (sudo milux-firmware-import)" >&2
	exit 1
fi
FW
inst 644 /dev/stdin "$R/etc/systemd/system/milux-firmware-firstboot.service" <<'UNIT'
[Unit]
Description=MiLux first boot: install the tablet's own firmware (copied by flash.sh), then restart
ConditionPathExists=/boot/milux-stock-firmware.tar.gz
RequiresMountsFor=/boot /var/tmp
After=local-fs.target
Before=display-manager.service

[Service]
Type=oneshot
ExecStart=/usr/local/libexec/milux-firmware-firstboot
TimeoutStartSec=10min

[Install]
WantedBy=multi-user.target
UNIT
mkdir -p "$R/etc/systemd/system/multi-user.target.wants"
ln -sfn ../milux-firmware-firstboot.service "$R/etc/systemd/system/multi-user.target.wants/milux-firmware-firstboot.service"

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
