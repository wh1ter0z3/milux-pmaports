#!/bin/sh
# SPDX-License-Identifier: GPL-3.0-or-later
# Copyright (C) 2026 psigod
# audit-rootfs.sh ROOT.img [BOOT.img]: audit a MiLux root filesystem image before it is released.
# Mounts it read-only (loop, noload: nothing is replayed or written) and checks that nothing from a development
# tablet or the build host is inside: per-device identity (machine-id, SSH host keys, random seed), credentials
# (authorized_keys, private keys, a known login password, passwordless sudo/doas, a debug sudoers rule), Wi-Fi and
# Bluetooth profiles, shell histories, and the release defaults (PIN unset, SSH and USB networking off).
# With BOOT.img it also checks that extlinux.conf boots this root filesystem's UUID.
# Prints one line per check (OK / WARN / FAIL); exit status 1 when any check FAILs. Needs sudo (mount, reading
# root-only files). Run on the build host.
set -u
IMG=$1
BOOT=${2:-}
M=$(mktemp -d "${TMPDIR:-/var/tmp}/milux-audit.XXXXXX")
fails=0
ok()   { echo "OK    $*"; }
warn() { echo "WARN  $*"; }
fail() { echo "FAIL  $*"; fails=$((fails + 1)); }
S=sudo
[ "$(id -u)" = 0 ] && S=
$S mount -o loop,ro,noload "$IMG" "$M" || { echo "cannot mount $IMG" >&2; rmdir "$M"; exit 2; }
trap '$S umount "$M"; rmdir "$M"' EXIT INT TERM
R=$M

# --- per-device identity: must be created on the tablet at the first boot
if [ ! -e "$R/etc/machine-id" ]; then
	ok "/etc/machine-id absent (systemd treats the boot as the first one and creates it)"
else
	mid=$($S cat "$R/etc/machine-id")
	case $mid in
		""|uninitialized) ok "/etc/machine-id is '${mid:-empty}' (generated at the first boot)" ;;
		*) fail "/etc/machine-id holds an ID ($mid): every tablet would share it (also its Wi-Fi MAC)" ;;
	esac
fi
if [ -f "$R/var/lib/dbus/machine-id" ] && [ ! -L "$R/var/lib/dbus/machine-id" ]; then
	fail "/var/lib/dbus/machine-id is a file with an ID"
else
	ok "/var/lib/dbus/machine-id absent or a link"
fi
k=$($S find "$R/etc/ssh" -maxdepth 1 -name 'ssh_host_*' 2>/dev/null)
[ -z "$k" ] && ok "no SSH host keys (generated when sshd first starts)" || fail "SSH host keys baked in: $k"
for f in var/lib/systemd/random-seed var/lib/systemd/credential.secret var/lib/random-seed etc/machine-info; do
	[ -e "$R/$f" ] && warn "/$f exists (shared by every install)"
done

# --- credentials
k=$($S find "$R/root" "$R/home" "$R/etc/ssh" -name 'authorized_keys*' 2>/dev/null)
[ -z "$k" ] && ok "no authorized_keys" || fail "authorized_keys present: $k"
k=$($S find "$R/root" "$R/home" -path '*/.ssh/*' -type f 2>/dev/null)
[ -z "$k" ] && ok "no ~/.ssh files" || fail "~/.ssh files present: $k"
k=$($S grep -rlsI -e 'PRIVATE KEY-----' "$R/etc" "$R/root" "$R/home" "$R/var/lib" "$R/opt" "$R/usr/local" "$R/srv" 2>/dev/null)
[ -z "$k" ] && ok "no private keys (PEM) under /etc /root /home /var/lib /opt /usr/local /srv" || fail "private keys: $k"
[ -e "$R/etc/sudoers.d/90-debug" ] && fail "/etc/sudoers.d/90-debug present" || ok "no /etc/sudoers.d/90-debug"
k=$($S grep -rns '^[^#]*NOPASSWD' "$R/etc/sudoers" "$R/etc/sudoers.d" 2>/dev/null)
[ -z "$k" ] && ok "no NOPASSWD sudo rule" || fail "passwordless sudo: $k"
# doas: "permit nopass ... root" (root itself) and rules limited to one command ("cmd", Sxmo's poweroff/reboot/
# wake-lock helpers) are expected; an unrestricted nopass rule for a user or group is not
k=$($S grep -rhs '^[^#]*nopass' "$R/etc/doas.conf" "$R/etc/doas.d" 2>/dev/null |
	awk '/ cmd / { next } { id = $NF; for (i = 1; i <= NF; i++) if ($i == "as") id = $(i - 1); if (id != "root") print }')
[ -z "$k" ] && ok "no unrestricted nopass doas rule" || fail "passwordless doas without a command limit: $k"
n=$($S grep -rhs '^[^#]*nopass.* cmd ' "$R/etc/doas.conf" "$R/etc/doas.d" 2>/dev/null | wc -l)
[ "$n" = 0 ] || warn "$n command-limited nopass doas rules (Sxmo power/wake-lock helpers; review)"
k=$($S grep -rlsE 'polkit\.Result\.YES' "$R/etc/polkit-1/rules.d" 2>/dev/null)
[ -z "$k" ] && ok "no polkit rule granting without authentication in /etc/polkit-1/rules.d" ||
	warn "polkit rules returning YES (review): $k"
rootpw=$($S awk -F: '$1 == "root" { print $2 }' "$R/etc/shadow")
case $rootpw in "!"*|"*"*) ok "root account locked" ;; *) fail "root has a password" ;; esac
users=$($S awk -F: '$2 !~ /^[!*]/ && $2 != "" { print $1 }' "$R/etc/shadow" | tr '\n' ' ')
if [ -e "$R/etc/milux/pin-unset" ]; then
	ok "PIN unset (/etc/milux/pin-unset): the login password of [ $users] is random, the first-run setup asks for the PIN"
else
	fail "no /etc/milux/pin-unset: [ $users] has a password chosen at build time (PASSFILE image, not for release)"
fi
k=$($S awk -F: '$2 == "" { print $1 }' "$R/etc/shadow")
[ -z "$k" ] && ok "no account with an empty password" || fail "empty password: $k"

# --- networks, pairings, histories, logs
k=$($S find "$R/etc/NetworkManager/system-connections" "$R/var/lib/NetworkManager" "$R/var/lib/iwd" \
	"$R/etc/wpa_supplicant" -type f \( -name '*.nmconnection' -o -name '*.psk' -o -name '*.8021x' -o -name 'wpa_supplicant*.conf' \) 2>/dev/null)
[ -z "$k" ] && ok "no Wi-Fi profiles" || fail "Wi-Fi profiles: $k"
k=$($S find "$R/var/lib/bluetooth" -mindepth 2 -maxdepth 2 2>/dev/null | grep -E '/([0-9A-F]{2}:){5}[0-9A-F]{2}$')
[ -z "$k" ] && ok "no Bluetooth pairings" || fail "Bluetooth pairings: $k"
k=$($S find "$R/root" "$R/home" -maxdepth 3 -type f \( -name '.*history' -o -name '.lesshst' -o -name '.viminfo' \
	-o -name '.python_history' -o -name '.wget-hsts' \) 2>/dev/null)
[ -z "$k" ] && ok "no shell/editor histories" || fail "histories: $k"
k=$($S find "$R/var/log/journal" -type f -name '*.journal' 2>/dev/null | head -n 3)
[ -z "$k" ] && ok "no journal files" || warn "journal files from the build: $k"
k=$($S find "$R/root" "$R/home" -maxdepth 3 \( -name '.git-credentials' -o -name '.netrc' \) 2>/dev/null)
[ -z "$k" ] && ok "no .netrc/.git-credentials" || fail "credentials files: $k"

# --- release defaults
[ -e "$R/etc/milux/usbnet" ] && fail "USB networking on (/etc/milux/usbnet)" || ok "USB networking off"
# milux-security (milux-mocha r5): firewall set for Remote access, key-only sshd, USB networking service
[ -e "$R/etc/nftables.d/05_milux.nft" ] && [ -e "$R/etc/ssh/sshd_config.d/40-milux.conf" ] &&
	[ -x "$R/usr/libexec/milux/milux-security" ] && ok "milux-security installed (firewall rules, key-only sshd)" ||
	fail "milux-security missing: no MiLux firewall rules / key-only sshd config"
k=$($S grep -h -E '^[[:space:]]*PasswordAuthentication' "$R/etc/ssh/sshd_config.d/40-milux.conf" 2>/dev/null | head -n 1)
case $k in *no) ok "sshd: PasswordAuthentication no" ;; *) fail "sshd 40-milux.conf: PasswordAuthentication is '$k'" ;; esac
[ -e "$R/etc/systemd/system/multi-user.target.wants/milux-usbnet.service" ] && ok "milux-usbnet.service enabled" ||
	warn "milux-usbnet.service not enabled (USB gadget networking is not switched off at boot)"
k=$(ls "$R"/etc/systemd/system/*.wants/sshd.service "$R"/etc/systemd/system/*.wants/sshd.socket 2>/dev/null)
[ -z "$k" ] && ok "SSH server not enabled" || fail "SSH server enabled: $k"
[ -e "$R/etc/systemd/system/milux-firmware-firstboot.service" ] && ok "milux-firmware-firstboot.service present" ||
	fail "no milux-firmware-firstboot.service: the firmware the installer puts on /boot is never installed"
apkkeys=$(ls "$R/etc/apk/keys" 2>/dev/null | tr '\n' ' ')
case $apkkeys in *milux-6b2cca03*) ok "apk trusts the MiLux repository key" ;; *) warn "MiLux repository key not in /etc/apk/keys ($apkkeys)" ;; esac
k=$(ls "$R"/etc/apk/keys/pmos@local* "$R"/etc/apk/keys/*build* 2>/dev/null)
[ -z "$k" ] || warn "apk trusts a local build key: $k"

# --- boot partition: extlinux.conf boots this root
if [ -n "$BOOT" ]; then
	uuid=$($S blkid -o value -s UUID "$IMG" 2>/dev/null)
	B=$(mktemp -d "${TMPDIR:-/var/tmp}/milux-audit-boot.XXXXXX")
	if $S mount -o loop,ro "$BOOT" "$B"; then
		if grep -q "pmos_root_uuid=$uuid" "$B/extlinux/extlinux.conf" 2>/dev/null; then
			ok "extlinux.conf boots root UUID $uuid"
		else
			fail "extlinux.conf does not name root UUID $uuid"
		fi
		for f in vmlinuz initramfs tegra124-xiaomi-mocha.dtb splash.bmp; do
			[ -s "$B/$f" ] || fail "/boot/$f missing"
		done
		[ -e "$B/milux-stock-firmware.tar.gz" ] && fail "/boot holds a stock firmware copy (proprietary)"
		$S umount "$B"
	else
		fail "cannot mount $BOOT"
	fi
	rmdir "$B"
fi
k=$($S find "$R/usr/lib/firmware/tfa9890" "$R/usr/lib/firmware/xiaomi" -type f 2>/dev/null | head -n 3)
[ -z "$k" ] && ok "no proprietary Xiaomi/NXP firmware in the image" || fail "proprietary firmware inside (INPUTS image, never publish): $k"

echo "audit: $fails failure(s)"
[ $fails = 0 ]
