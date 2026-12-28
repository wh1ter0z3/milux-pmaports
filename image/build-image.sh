#!/bin/sh
# SPDX-License-Identifier: GPL-3.0-or-later
# Copyright (C) 2026 psigod
# build-image.sh: MiLux system image for the Mi Pad 1 (APP = /boot, UDA = root) with pmbootstrap.
#
# Run it on the build host, in the pmbootstrap checkout, after building the packages of this repository
# (pmbootstrap build linux-postmarketos-grate mesa device-xiaomi-mocha milux-shell ... --arch armv7).
# It uses its own work dir and config, so your main pmbootstrap work dir and its chroots are left alone, and
# copies the packages you built from the main work dir.
#
# Settings (environment):
#   APORTS     this repository merged into a pmaports checkout (required), see README.md
#   USERNAME   the user to create (default: user)
#   PASSFILE   optional: a file holding a first login PIN you choose, for an image of your own (development).
#              Without it (any image you give to others) the account gets a random password nobody knows,
#              /etc/milux/pin-unset is written and the first-run setup asks the owner to choose the PIN before
#              anything else (tinydm logs in on the tablet without one; SSH can't be turned on before it is set).
#   PMB_MAIN   your main pmbootstrap work dir with the built packages (default ~/.local/var/pmbootstrap)
#   W          the image work dir (default ~/pmb-image-work); C its config (default ~/pmb-image.cfg)
#   ADD        extra packages, comma separated (default: milux-mocha, PulseAudio as the audio server (what the
#              MiLux audio, FM radio and camera recording are tested with), Smedio and a basic set of apps:
#              browser, files, image and document viewers, calculator, text editor, clocks, music)
#   TIMEZONE   (default UTC)   HOSTNAME (default mipad)   STAMP (default: today, YYYYMMDD)
#   INPUTS     optional directory with firmware you extracted from your own tablet (docs/FIRMWARE.md);
#              customize-rootfs.sh installs what it finds there. Never publish an image built with it.
#   SSH_KEYS   optional glob of ssh public keys for the user (pmbootstrap ssh_key_glob). The SSH server is off
#              in every image (--no-sshd); the owner turns it on in Settings > Remote access (key-only logins).
#   TRIM       packages removed after the install (default: apps a Wi-Fi tablet doesn't need that the Sxmo UI
#              brings along: a second browser and terminal, the fingerprint service)
# Output: $O (default ~/pmb-image-out) with milux-{boot,root}-STAMP.{img,simg} and their sha256 lists; then run
# finish-image.sh on your computer, and flash.sh.
set -eu
: "${APORTS:?set APORTS to the pmaports checkout with milux-pmaports merged in}"
USERNAME=${USERNAME:-user}
PMB_MAIN=${PMB_MAIN:-$HOME/.local/var/pmbootstrap}
W=${W:-$HOME/pmb-image-work}
C=${C:-$HOME/pmb-image.cfg}
O=${O:-$HOME/pmb-image-out}
ADD=${ADD:-milux-mocha,milux-repo,milux-pins,headlines,postmarketos-base-ui-audio-backend-pulseaudio,smedio,nodejs,gst-plugins-rs-gtk4,badwolf,imv,font-noto-emoji,font-noto-devanagari,font-noto-telugu,font-noto-tamil,font-noto-kannada,font-noto-malayalam,font-noto-bengali,font-noto-gujarati,font-noto-gurmukhi,font-noto-oriya,nautilus,loupe,papers,gnome-calculator,gnome-text-editor,gnome-clocks,g4music}
TRIM=${TRIM:-gnome-console fprintd fprintd-pam fprintd-systemd}
TIMEZONE=${TIMEZONE:-UTC}
HOSTNAME=${HOSTNAME:-mipad}
STAMP=${STAMP:-$(date +%Y%m%d)}
HERE=$(cd "$(dirname "$0")" && pwd)
PMB="./pmbootstrap.py -c $C -w $W -y"
[ -x ./pmbootstrap.py ] || { echo "run this in the pmbootstrap checkout" >&2; exit 1; }
if [ -n "${PASSFILE:-}" ]; then
	PW=$(cat "$PASSFILE")
	PIN_UNSET=0
else
	# 32 random characters, never shown or stored: the first-run setup sets the PIN (milux-pinctl INIT)
	PW=$(LC_ALL=C tr -dc 'A-Za-z0-9' < /dev/urandom | head -c 32)
	PIN_UNSET=1
fi
[ ${#PW} -ge 4 ] || { echo "PASSFILE: the PIN needs at least 4 digits" >&2; exit 1; }
if [ -n "${SSH_KEYS:-}" ]; then KEYS=True; else KEYS=False; fi

cat > "$C" <<CFG
[pmbootstrap]
boot_size = 512
aports = $APORTS
build_pkgs_on_install = False
ccache_size = 2G
device = xiaomi-mocha
extra_packages = none
hostname = $HOSTNAME
is_default_channel = False
locale = en_US.UTF-8
service_manager = systemd
ssh_keys = $KEYS
${SSH_KEYS:+ssh_key_glob = $SSH_KEYS}
timezone = $TIMEZONE
ui = sxmo-de-sway
user = $USERNAME

[providers]

[mirrors]
CFG

# a local repository with the packages built in the main work dir
if [ ! -d "$W" ]; then
	mkdir -p "$W/packages"
	cp "$PMB_MAIN/version" "$W/"
	sudo cp -a "$PMB_MAIN/config_abuild" "$W/"
	cp -a "$PMB_MAIN/config_apk_keys" "$W/"
	sudo cp -al "$PMB_MAIN"/cache_apk_* "$W/"
fi
sudo cp -a "$PMB_MAIN/packages/." "$W/packages/"
sudo chown -R 12345:12345 "$W/packages"
$PMB index

# rootfs first, MiLux customisation, then the image (pmbootstrap leaves /home out of it: copied below)
$PMB install --no-image --no-recommends --no-sshd --password "$PW" --add "$ADD"
# drop what the Sxmo UI brings along that the tablet doesn't need (only the packages that are installed)
del=""
for p in $TRIM; do $PMB chroot -r -- apk info -e "$p" >/dev/null 2>&1 && del="$del $p"; done
[ -z "$del" ] || $PMB chroot -r -- apk del $del
sudo MILUX_PIN_UNSET=$PIN_UNSET sh "$HERE/customize-rootfs.sh" "$W/chroot_rootfs_xiaomi-mocha" "$USERNAME" "${INPUTS:-}"
$PMB install --split --no-sparse --no-recommends --no-sshd --password "$PW" --add "$ADD"
unset PW
P=$W/chroot_native/home/pmos/rootfs
M=$(mktemp -d)
sudo mkdir -p "$M/r"
sudo mount -o loop "$P/xiaomi-mocha-root.img" "$M/r"
H=$(awk -F: -v u="$USERNAME" '$1 == u { print $6 }' "$W/chroot_rootfs_xiaomi-mocha/etc/passwd")
UG=$(awk -F: -v u="$USERNAME" '$1 == u { print $3 ":" $4 }' "$W/chroot_rootfs_xiaomi-mocha/etc/passwd")
sudo rsync -aHAX --exclude=/.ssh/ "$W/chroot_rootfs_xiaomi-mocha$H/" "$M/r$H/"
sudo chown "$UG" "$M/r$H"
sync; sudo umount "$M/r"; sudo rmdir "$M/r" "$M"
# boot: 512 MiB (stock fastboot enforces partition-size:system = 0x28000000 / 640 MiB even when APP is merged to 1.27 GiB)
# root: UDA 26841088 sectors (3355136 4k blocks)
sudo truncate -s 536870912 "$P/xiaomi-mocha-boot.img"
sudo truncate -s 13742637056 "$P/xiaomi-mocha-root.img"
for i in boot root; do
	sudo chroot "$W/chroot_native" /sbin/e2fsck -fy "/home/pmos/rootfs/xiaomi-mocha-$i.img" || [ $? -le 1 ]
	$PMB chroot --add e2fsprogs-extra -- resize2fs "/home/pmos/rootfs/xiaomi-mocha-$i.img"
done
mkdir -p "$O"
sudo mv "$P/xiaomi-mocha-boot.img" "$O/milux-boot-$STAMP.img"
sudo mv "$P/xiaomi-mocha-root.img" "$O/milux-root-$STAMP.img"
sudo chown "$(id -u):$(id -g)" "$O"/*
cd "$O"
sha256sum "milux-boot-$STAMP.img" "milux-root-$STAMP.img" > raw.sha256
img2simg "milux-boot-$STAMP.img" "milux-boot-$STAMP.simg"
img2simg "milux-root-$STAMP.img" "milux-root-$STAMP.simg"
sha256sum milux-*-"$STAMP".simg > simg.sha256
echo "images in $O; copy the .simg files and the .sha256 lists to your computer and run finish-image.sh"
