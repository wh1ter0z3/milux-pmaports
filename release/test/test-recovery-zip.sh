#!/bin/bash
# SPDX-License-Identifier: GPL-3.0-or-later
# Copyright (C) 2026 psigod
# test-recovery-zip.sh: run the MiLux recovery installer offline against a fake Mi Pad 1 eMMC and check what it does.
# Build host only (OCI), as root: sudo -E bash release/test/test-recovery-zip.sh
#
# The fake eMMC is a sparse file with the tablet's exact GPT (29 partitions, same names, starts and sizes as read
# from the dev tablet on 2026-12-28), attached with losetup -P, so the installer sees real kernel partitions and
# real sysfs uevents (PARTNAME=...). "Android" is on it: an ext4 system with stock-looking firmware files on APP, an
# ext4 /data on UDA mounted the way TWRP mounts it (/data + /sdcard bind), an Android boot image in LNX, a TLK-like
# TOS, random bytes in every other partition. Each case runs the zip's update-binary in a chroot that mimics one
# recovery (exec'd through its #!/sbin/sh, args <api> <fd> <zip>, output fd checked for ui_print), then checks:
#  - every partition the installer must not touch (p1-p21, p23-p25, p27, p28), the GPT (both copies) and the parts
#    of APP and UDA past the images: byte-identical before/after (sha256);
#  - success cases: LNX == the payload image, UDA's first N MiB == the payload root image, APP == the payload /boot
#    image (or, with stock firmware salvaged, the same files plus milux-stock-firmware.tar.gz holding exactly the
#    stock files); then the first boot is emulated (e2fsck -p + resize2fs, what the initramfs runs) and the grown
#    filesystem must be clean, fill UDA and hold the same files as the build's root image;
#  - refusal cases: exit status 1, the expected message, and nothing changed at all.
# The eMMC boot partitions are faked too: boot0 is a 4 MiB file on its own loop device, and a tmpfs over the chroot's
# /sys/block holds <disk>/device/type (MMC), <disk>boot0/{uevent,size,force_ro,ro_lock_until_next_power_on} and
# <disk>boot1/size, the way an MMC kernel shows them. boot0 is in every "must not change" set. Boot logo cases
# (logo-*) put the stock EBT/RBL/boot0 dumps (LOGO_ORIG, private, never in a repository; the cases are skipped with
# a notice without them) on the fake eMMC: logo-stock must end with RBL = the tested MiLux RBL, boot0 = the tested
# BCT, EBT stock, force_ro 1 and verified backups next to the zip; the other logo cases must change nothing on
# RBL/EBT/boot0 and still install. (force_ro itself is not enforced by a loop device: test-bootlogo.sh, which needs
# no root, emulates it and injects write faults.)
# Recovery profiles:
#  fox     OrangeFox fox_12.1 userland (mksh, toybox, ziptool unzip, toolbox getprop) from a real fox_12.1 ramdisk,
#          its aarch64 binaries run through qemu (qwrap); Artem-style /dev/block/platform/sdhci-tegra.3/by-name/LNX
#  twrp3   TWRP 3.x userland: busybox ash + busybox applets (armv7, qemu-arm), official-tree style by-name links
#          (boot/system/userdata) pointing at /dev/block/mmcblk0pN nodes
#  minimal busybox ash with only basic applets: no sha256sum/tar/stat, a broken gunzip, no getprop, no prop files:
#          the installer must fall back to the busybox in the zip
# Settings: ZIP (default: newest MiLux-*-recovery.zip in OUT), OUT (default ~/milux-recovery-zip/out), BASE,
# FOXROOT (unpacked fox_12.1 ramdisk), TESTDIR (default BASE/test), CASES (default: all), LOGO_ORIG (dir with the stock RBL.img EBT.img
# boot0.img, and for every case nvtboot-v9.2.4.0.bin and bootloader-6.5.12.bin: the installer checks the bootloader).
set -u
U=${SUDO_USER:-ubuntu}
H=$(getent passwd "$U" | cut -d: -f6)
BASE=${BASE:-$H/milux-recovery-zip}
OUT=${OUT:-$BASE/out}
ZIP=${ZIP:-$(ls -t "$OUT"/MiLux-*-mocha-recovery.zip | head -n 1)}
VER=$(basename "$ZIP" | sed 's/^MiLux-//; s/-mocha-recovery.zip$//')
FOXROOT=${FOXROOT:-$BASE/recoveries/fox-gts3/root}
TOOLS=${TOOLS:-$BASE/work/tools}            # armv7 busybox/musl/e2fsprogs from make-recovery-zip.sh
SRCROOT=${SRCROOT:-}                        # the build's original root image, for the file-tree comparison
HERE=$(cd "$(dirname "$0")" && pwd)
T=${TESTDIR:-$BASE/test}
CASES=${CASES:-"fox-ok twrp3-ok reinstall-fw reinstall-oldroot reinstall-merge minimal-ok wrong-device zip-internal corrupt tos-stock tos-stock-sideload tos-notlk bl-old ebt-old nvt-old battery busy layout logo-stock logo-stock-bb logo-milux logo-unknown logo-badbct logo-optout"}
LOGO_ORIG=${LOGO_ORIG:-$BASE/bootlogo-orig}
STOCK_RBL=a5810b329bf8b6e6649ad4d5b74f6998004731a7a6efe740a0cf3fd9815c41e0
STOCK_B0=1f6cb0edb78e7ccec29080d5d6a573b17319b20ce9ba0a6507bce33b5b52bfa7
MILUX_RBL=1362bf4b010e9a22ce87dd372470565871a6c1f6893eb128a35ddef63798220b   # the penguin pictures
MILUX_B0=5396d9f82b243fe320d965dddad16c3cc9046ddb4a5ac50571531561a9ded949
TOSIMG=${TOSIMG:-$HOME/milux-recovery-zip/tos/tos-psci-0.2.bin}   # the tested TLK the zip writes over another TLK
[ "$(id -u)" = 0 ] || { echo "run as root (sudo -E)" >&2; exit 1; }
[ -f "$ZIP" ] || { echo "no zip" >&2; exit 1; }
mkdir -p "$T"
RES=$T/results-$VER.txt
: > "$RES"
say() { echo "$*" | tee -a "$RES"; }
E2() { local e2p=$1 d; shift; for d in sbin usr/sbin; do [ -x "$TOOLS/$d/$e2p" ] && break; done; qemu-arm-static -L "$TOOLS" "$TOOLS/$d/$e2p" "$@"; }

APPIMG=$OUT/milux-app-$VER.img; UDAIMG=$OUT/milux-uda-$VER.img; LNXIMG=$OUT/milux-lnx-$VER.img
APP_MIB=$(( $(stat -c %s "$APPIMG") / 1048576 )); UDA_MIB=$(( $(stat -c %s "$UDAIMG") / 1048576 ))

# ---- the tablet's GPT (dev tablet, /sys/class/block/mmcblk0p*/{start,size}, 2026-12-28)
EMMC_SECTORS=30777344
GPT="1 4096 4096 NVC|2 8192 4096 RMB|3 12288 16384 EBT|4 28672 16384 RBL|5 45056 8192 DFI|6 53248 8192 TOS|7 61440 2048 EKS|8 63488 4096 FB|9 67584 2048 WB0|10 69632 8192 MSC|11 77824 53248 USP|12 131072 8192 MDM|13 139264 8192 MLO|14 147456 8192 MRO|15 155648 40960 BKB|16 196608 32768 PST|17 229376 16384 MDA|18 245760 16384 LOG|19 262144 8192 MRW|20 270336 57344 BKC|21 327680 65536 BKD|22 393216 40960 LNX|23 434176 40960 LN1|24 475136 40960 SOS|25 516096 8192 BKE|26 524288 2612431 APP|27 3136719 9009 AP1|28 3145728 786432 CAC|29 3932160 26841088 UDA"

# ---- pristine fake eMMC ("Android installed"), built once
PR=$T/emmc-pristine.img
FWREF=$T/stock-fw
mk_pristine() {
	echo "building the fake eMMC..."
	rm -f "$PR"; truncate -s $((EMMC_SECTORS * 512)) "$PR"
	args=""
	while read -r a b c d; do args="$args -n $a:$b:$((b + c - 1)) -c $a:$d"; done <<< "$(tr '|' '\n' <<< "$GPT")"
	sgdisk -a 1 -o $args "$PR" >/dev/null
	L=$(losetup -P --show -f "$PR"); udevadm settle 2>/dev/null; sleep 1
	for i in $(seq 1 25) 27 28; do
		s=$(cat /sys/class/block/${L#/dev/}p$i/size)
		head -c $((s * 512)) /dev/urandom > "${L}p$i"
	done
	# TOS: TLK-like, with the PSCI monitor's source name in it (like the Feb 2017 PSCI 0.2 build)
	{ printf 'Welcome to TLK\0built: test\0platform/tegra/monitor/psci_t124.c\0'; head -c 2000000 /dev/urandom; } |
		dd of="${L}p6" conv=notrunc status=none
	# LNX: an Android boot image of "Android"
	{ printf 'ANDROID!'; head -c 8388600 /dev/urandom; } | dd of="${L}p22" conv=notrunc status=none
	# APP: Android's system, ext4, with the stock files the installer salvages
	mkfs.ext4 -q -F -L system "${L}p26"
	m=$(mktemp -d); mount "${L}p26" "$m"
	mkdir -p "$m/etc/firmware" "$m/vendor/lib" "$m/app" "$m/bin"
	for f in tfa9890_boot.patch tfa9890_left.speaker tfa9890_right.speaker tfa9890.config BCM4350C0.hcd nvram_43341.txt; do
		head -c 40000 /dev/urandom > "$m/etc/firmware/$f"
	done
	head -c 300000 /dev/urandom > "$m/vendor/lib/libnvodm_imager.so"
	head -c 5000000 /dev/urandom > "$m/app/Launcher.apk"
	rm -rf "$FWREF"; mkdir -p "$FWREF/vendor/lib"; cp -a "$m/etc" "$FWREF/"; cp -a "$m/vendor/lib/libnvodm_imager.so" "$FWREF/vendor/lib/"
	umount "$m"
	# UDA: Android's /data, ext4, user files under media/0, and random bytes at the end (must survive)
	mkfs.ext4 -q -F -L userdata "${L}p29"
	mount "${L}p29" "$m"; mkdir -p "$m/media/0/DCIM" "$m/app" "$m/local/tmp"
	head -c 3000000 /dev/urandom > "$m/media/0/DCIM/photo.jpg"; umount "$m"; rmdir "$m"
	s=$(cat /sys/class/block/${L#/dev/}p29/size)
	head -c 67108864 /dev/urandom | dd of="${L}p29" bs=1M seek=$(( s / 2048 - 64 )) conv=notrunc status=none
	sync; losetup -d "$L"
}

# ---- the zip variants and the "microSD card" holding them
SD=$T/sd.img
mk_sd() {
	echo "building the fake microSD card..."
	rm -f "$SD"; truncate -s 4G "$SD"; mkfs.ext4 -q -F -L SD "$SD"
	m=$(mktemp -d); mount -o loop "$SD" "$m"
	cp "$ZIP" "$m/MiLux.zip"
	python3 - "$ZIP" "$m/MiLux-corrupt.zip" "$m/MiLux-tosknown.zip" "$TOSHASH" <<'PY'
import copy, sys, zipfile
src, corrupt, tosknown, toshash = sys.argv[1:5]
zin = zipfile.ZipFile(src)
# corrupt: one byte flipped inside a root image part (stored entry, so the zip's own CRC breaks too)
with zipfile.ZipFile(corrupt, "w", allowZip64=False) as z:
    for i in zin.infolist():
        d = zin.read(i.filename)
        if i.filename == "milux/payload/uda.003.gz":
            d = bytearray(d); d[len(d) // 2] ^= 0x40; d = bytes(d)
        z.writestr(copy.copy(i), d)
# tosknown: the manifest also trusts this fake TOS's hash (the "tested TLK" path)
with zipfile.ZipFile(tosknown, "w", allowZip64=False) as z:
    for i in zin.infolist():
        d = zin.read(i.filename)
        if i.filename == "milux/manifest":
            d = d.replace(b"\npart LNX", ("\ntos-sha256 %s\npart LNX" % toshash).encode())
        z.writestr(copy.copy(i), d)
PY
	umount "$m"; rmdir "$m"
}

# ---- hashes of everything the installer must not change
snap() {	# snap LOOP FILE
	L=$1; n=${L#/dev/}
	{
		dd if="$L" bs=512 count=34 status=none | sha256sum | sed 's/-$/gpt-primary/'
		dd if="$L" bs=512 skip=$((EMMC_SECTORS - 33)) count=33 status=none | sha256sum | sed 's/-$/gpt-backup/'
		for i in $(seq 1 21) 23 24 25 27 28; do echo "$(sha256sum < "${L}p$i" | cut -d' ' -f1) p$i"; done
		echo "$(sha256sum < "$LB0" | cut -d' ' -f1) boot0"
		# APP and UDA past the images
		s=$(cat /sys/class/block/${n}p26/size)
		echo "$(dd if="${L}p26" bs=1M skip=$APP_MIB status=none | sha256sum | cut -d' ' -f1) p26-tail"
		s=$(cat /sys/class/block/${n}p29/size)
		echo "$(dd if="${L}p29" bs=1M skip=$((s / 2048 - 64)) status=none | sha256sum | cut -d' ' -f1) p29-last64MiB"
	} > "$2"
}
snap_all() {	# also the three targets in full (refusal cases: nothing may change)
	snap "$1" "$2"
	for i in 22 26 29; do echo "$(sha256sum < "${1}p$i" | cut -d' ' -f1) p$i" >> "$2"; done
}

# ---- recovery chroots
mkdevs() {	# mkdevs ROOT
	mkdir -p "$1/dev/block"
	for dv in "null c 1 3" "zero c 1 5" "urandom c 1 9" "random c 1 8" "tty c 5 0"; do
		set -- "$1" $dv; rm -f "$1/dev/$2"; mknod -m 666 "$1/dev/$2" $3 $4 $5
	done
}
mk_fox() {	# mk_fox ROOT
	rm -rf "$1"; cp -a "$FOXROOT" "$1"
	mkdir -p "$1/usr/bin" "$1/external_sd" "$1/data" "$1/sdcard" "$1/system_root" "$1/tmp"
	cp /usr/bin/qemu-aarch64-static "$1/usr/bin/"
	# armv7 programs from the zip (busybox, milux-bootlogo) run natively on the tablet; here through binfmt_misc,
	# whose qemu-arm interpreter must exist inside the chroot
	cp /usr/bin/qemu-arm-static "$1/usr/bin/"
	for f in $(find "$1/system/bin" "$1/sbin" -type f ! -name 'linker*'); do
		if head -c 4 "$f" | grep -q ELF; then mv "$f" "$f.aarch64"; cp "$T/qwrap" "$f"; fi
	done
	rm -f "$1/system/bin/getprop"
	printf '#!/system/bin/sh\n[ -f /fakeprops ] || exit 0\ngrep "^$1=" /fakeprops | head -n 1 | cut -d = -f 2-\n' > "$1/system/bin/getprop"
	chmod 755 "$1/system/bin/getprop"
	rm -f "$1/prop.default" "$1/default.prop"     # the gts3 build's props; the fake getprop answers instead
	# toybox umount frees a loop device by default (LOOP_CLR_FD). Here the "eMMC" partitions are loop partitions,
	# and the ioctl on loopNp26 would detach the whole fake eMMC; on the tablet it goes to mmcblk0p26, which has
	# no such ioctl. So this sandbox's umount keeps loop devices (-D); nothing else about it changes.
	rm -f "$1/system/bin/umount"
	printf '#!/system/bin/sh\nexec /system/bin/toybox umount -D "$@"\n' > "$1/system/bin/umount"; chmod 755 "$1/system/bin/umount"
	mkdevs "$1"
}
mk_bb() {	# mk_bb ROOT minimal|full
	rm -rf "$1"; mkdir -p "$1/sbin" "$1/bin" "$1/lib" "$1/usr/bin" "$1/tmp" "$1/external_sd" "$1/data" "$1/sdcard" "$1/system" "$1/proc" "$1/sys"
	cp /usr/bin/qemu-arm-static "$1/usr/bin/"
	cp "$TOOLS/bin/busybox" "$1/bin/busybox"; cp "$TOOLS/lib/ld-musl-armhf.so.1" "$1/lib/"
	if [ "$2" = full ]; then
		apps=$(chroot "$1" /bin/busybox --list)
	else
		apps="sh ash cat cp cut dd grep head ls mkdir mknod mount readlink rm sleep sync tr umount unzip wc chmod echo printf test [ gunzip"
	fi
	for a in $apps; do ln -sf /bin/busybox "$1/sbin/$a"; done
	if [ "$2" = minimal ]; then
		rm -f "$1/sbin/gunzip"; printf '#!/sbin/sh\nexit 1\n' > "$1/sbin/gunzip"; chmod 755 "$1/sbin/gunzip"
	else
		printf '#!/sbin/sh\n[ -f /fakeprops ] || exit 0\ngrep "^$1=" /fakeprops | head -n 1 | cut -d = -f 2-\n' > "$1/sbin/getprop"
		chmod 755 "$1/sbin/getprop"
	fi
	mkdevs "$1"
}

# ---- one case
# run_case NAME PROFILE EXPECT(ok|fail) PATTERN [options: props=FILE fw=0 zip=NAME tos=stock battery=CAP:ONLINE busy=1 layout=bad
#   logo=stock|milux|unknown|badbct optout=1 logopat=PATTERN]
run_case() {
	name=$1 prof=$2 expect=$3 pat=$4; shift 4
	props="ro.product.device=mocha
ro.build.product=mocha"; fw=1; zipn=MiLux.zip; tos=psci; bat=""; busy=0; layout=good; zipwhere=sd; logo=""; optout=0; logopat=""; FWEXP=""; bl=v9
	for o in "$@"; do case $o in
		props=*) props=${o#props=} ;; fw=*) fw=${o#fw=} ;; zip=*) zipn=${o#zip=} ;; tos=*) tos=${o#tos=} ;;
		battery=*) bat=${o#battery=} ;; busy=*) busy=${o#busy=} ;; layout=*) layout=${o#layout=} ;; zipwhere=*) zipwhere=${o#zipwhere=} ;;
		logo=*) logo=${o#logo=} ;; optout=*) optout=${o#optout=} ;; logopat=*) logopat=${o#logopat=} ;; bl=*) bl=${o#bl=} ;;
	esac; done
	C=$T/case-$name; rm -rf "$C"; mkdir -p "$C"
	cp --sparse=always "$PR" "$C/emmc.img"
	[ "$layout" = bad ] && sgdisk -c 27:XYZ "$C/emmc.img" >/dev/null
	L=$(losetup -P --show -f "$C/emmc.img"); udevadm settle 2>/dev/null; sleep 1
	n=${L#/dev/}
	if [ "$fw" = 0 ]; then head -c 16777216 /dev/urandom | dd of="${L}p26" conv=notrunc status=none; fi
	if [ "$fw" = milux ]; then	# a reinstall: APP = the old MiLux /boot, holding milux-firmware-saved.tar.gz
		dd if="$APPIMG" of="${L}p26" bs=1M conv=notrunc status=none
		m=$(mktemp -d); mount "${L}p26" "$m"; tar -czf "$m/milux-firmware-saved.tar.gz" -C "$FWREF" etc vendor; umount "$m"; rmdir "$m"
	fi
	if [ "$fw" = miluxmerge ]; then	# an old archive without the hub image; the old root has it: merged
		dd if="$APPIMG" of="${L}p26" bs=1M conv=notrunc status=none
		m=$(mktemp -d); mount "${L}p26" "$m"; tar -czf "$m/milux-firmware-saved.tar.gz" -C "$FWREF" etc vendor; umount "$m"
		mkfs.ext4 -q -F "${L}p29"; mount "${L}p29" "$m"; mkdir -p "$m/usr/lib/firmware/xiaomi" "$m/usr/lib/firmware/nvidia/tegra124"
		printf 'hub image\n' > "$m/usr/lib/firmware/xiaomi/mocha-sensorhub.bin"; printf 'TISP\n' > "$m/usr/lib/firmware/nvidia/tegra124/isp-ov5693.bin"
		umount "$m"; rmdir "$m"
		FWEXP=$C/fwexp; mkdir -p "$FWEXP"; cp -a "$FWREF/." "$FWEXP/"; printf 'hub image\n' > "$FWEXP/mocha-sensorhub.bin"
	fi
	if [ "$fw" = miluxroot ]; then	# a reinstall over rc4 and older: old /boot without the archive, firmware on its root
		dd if="$APPIMG" of="${L}p26" bs=1M conv=notrunc status=none
		mkfs.ext4 -q -F "${L}p29"
		m=$(mktemp -d); mount "${L}p29" "$m"; F=$m/usr/lib/firmware
		mkdir -p "$F/tfa9890" "$F/brcm" "$F/xiaomi" "$F/nvidia/tegra124"
		cp "$FWREF"/etc/firmware/tfa9890* "$F/tfa9890/"
		[ -f "$FWREF/etc/firmware/BCM4350C0.hcd" ] && cp "$FWREF/etc/firmware/BCM4350C0.hcd" "$F/brcm/BCM4354.xiaomi,mocha.hcd"
		printf 'hub image\n' > "$F/xiaomi/mocha-sensorhub.bin"; printf 'TISP\n' > "$F/nvidia/tegra124/isp-ov5693.bin"
		FWEXP=$C/fwexp; mkdir -p "$FWEXP/etc/firmware" "$FWEXP/milux-isp"
		cp "$F"/tfa9890/* "$FWEXP/etc/firmware/"
		[ -f "$F/brcm/BCM4354.xiaomi,mocha.hcd" ] && cp "$F/brcm/BCM4354.xiaomi,mocha.hcd" "$FWEXP/etc/firmware/BCM4350C0.hcd"
		cp "$F/xiaomi/mocha-sensorhub.bin" "$FWEXP/"; cp "$F/nvidia/tegra124/isp-ov5693.bin" "$FWEXP/milux-isp/"
		umount "$m"; rmdir "$m"
	fi
	if [ "$tos" = stock ]; then
		{ printf 'Welcome to TLK\0built: 2015\0'; head -c 2000000 /dev/zero | tr '\0' 'x'; } | dd of="${L}p6" conv=notrunc status=none
	elif [ "$tos" = notlk ]; then	# no TLK at all: an unknown state the zip must not overwrite
		head -c 4194304 /dev/zero | dd of="${L}p6" conv=notrunc status=none
	fi
	# the bootloader MiLux needs (MIUI V9.2.4.0: RBL/EBT and nvtboot in NVC, from LOGO_ORIG), or an older one (bl=old:
	# MIUI 6.5.12's bootloader; bl=nvtold: another nvtboot) that the installer must refuse before writing
	case $bl in
		v9|nvtold) dd if="$LOGO_ORIG/EBT.img" of="${L}p3" bs=1M conv=notrunc status=none
			dd if="$LOGO_ORIG/RBL.img" of="${L}p4" bs=1M conv=notrunc status=none ;;
		old) dd if="$LOGO_ORIG/bootloader-6.5.12.bin" of="${L}p3" bs=1M conv=notrunc status=none
			dd if="$LOGO_ORIG/bootloader-6.5.12.bin" of="${L}p4" bs=1M conv=notrunc status=none ;;
		ebtold) dd if="$LOGO_ORIG/bootloader-6.5.12.bin" of="${L}p3" bs=1M conv=notrunc status=none
			dd if="$LOGO_ORIG/RBL.img" of="${L}p4" bs=1M conv=notrunc status=none ;;
	esac
	if [ "$bl" = nvtold ]; then head -c 100336 /dev/urandom | dd of="${L}p1" conv=notrunc status=none
	else dd if="$LOGO_ORIG/nvtboot-v9.2.4.0.bin" of="${L}p1" conv=notrunc status=none; fi
	# eMMC boot0 (its own loop device) and the stock bootloader for the logo cases
	cp "$B0PR" "$C/boot0.img"
	case $logo in
		stock|unknown|badbct)
			dd if="$LOGO_ORIG/EBT.img" of="${L}p3" bs=1M conv=notrunc status=none
			dd if="$LOGO_ORIG/RBL.img" of="${L}p4" bs=1M conv=notrunc status=none
			cp "$LOGO_ORIG/boot0.img" "$C/boot0.img" ;;
		milux)
			dd if="$LOGO_ORIG/EBT.img" of="${L}p3" bs=1M conv=notrunc status=none
			dd if="$T/rbl-milux.img" of="${L}p4" bs=1M conv=notrunc status=none
			cp "$T/boot0-milux.img" "$C/boot0.img" ;;
	esac
	[ "$logo" = unknown ] && printf '\001' | dd of="${L}p4" bs=1 seek=$((0x600000)) conv=notrunc status=none
	[ "$logo" = badbct ] && printf '\377' | dd of="$C/boot0.img" bs=1 seek=$((0x4000 * 6 + 0x310)) conv=notrunc status=none
	LB0=$(losetup --show -f "$C/boot0.img")
	b0mm=$(stat -c '%t %T' "$LB0"); B0MAJ=$((0x${b0mm% *})); B0MIN=$((0x${b0mm#* }))
	if [ "$optout" = 1 ]; then m=$(mktemp -d); mount -o loop "$SD" "$m"; : > "$m/milux-keep-mi-logo"; umount "$m"; rmdir "$m"; fi
	if [ "$zipwhere" = internal ]; then	# the zip on Android's internal storage (/data/media/0 = /sdcard)
		m=$(mktemp -d); mount "${L}p29" "$m"; cp "$ZIP" "$m/media/0/$zipn"; umount "$m"; rmdir "$m"
	fi
	snap_all "$L" "$C/before.txt"
	R=$C/root
	case $prof in fox) mk_fox "$R" ;; twrp3) mk_bb "$R" full ;; minimal) mk_bb "$R" minimal ;; esac
	[ "$prof" = minimal ] || printf '%s\n' "$props" > "$R/fakeprops"
	# device nodes the way each recovery's ueventd makes them
	case $prof in
		fox)
			mkdir -p "$R/dev/block/platform/sdhci-tegra.3/by-name"
			while read -r a b c d; do
				mm=$(stat -c '%t %T' "${L}p$a"); mknod "$R/dev/block/${n}p$a" b $((0x${mm% *})) $((0x${mm#* }))
				ln -s "../../../${n}p$a" "$R/dev/block/platform/sdhci-tegra.3/by-name/$d"
			done <<< "$(tr '|' '\n' <<< "$GPT")"
			mknod "$R/dev/block/${n}boot0" b $B0MAJ $B0MIN
			DATADEV=/dev/block/${n}p29; SYSDEV=/dev/block/${n}p26; SYSMP=/system_root ;;
		*)
			mkdir -p "$R/dev/block/platform/sdhci-tegra.3/by-name"
			for i in 22:boot 26:system 29:userdata 24:recovery 28:cache 6:TOS; do
				mm=$(stat -c '%t %T' "${L}p${i%:*}"); mknod "$R/dev/block/mmcblk0p${i%:*}" b $((0x${mm% *})) $((0x${mm#* }))
				ln -s "../../../mmcblk0p${i%:*}" "$R/dev/block/platform/sdhci-tegra.3/by-name/${i#*:}"; done
			DATADEV=/dev/block/mmcblk0p29; SYSDEV=/dev/block/mmcblk0p26; SYSMP=/system ;;
	esac
	# OUTFD capture and the update-binary extracted to /tmp, as the recovery does
	(
		unshare -m --propagation private bash -s <<EOF
set -u
mount -t proc proc "$R/proc"
mount --bind /sys "$R/sys"
mount -t tmpfs tmpfs "$R/sys/class/power_supply"
# the MMC view of the fake eMMC: device type, boot0 (force_ro 1, as after every boot), boot1
mount -t tmpfs tmpfs "$R/sys/block"
mkdir -p "$R/sys/block/$n/device" "$R/sys/block/${n}boot0" "$R/sys/block/${n}boot1"
echo MMC > "$R/sys/block/$n/device/type"
printf 'MAJOR=%s\nMINOR=%s\nDEVNAME=%s\nDEVTYPE=disk\n' $B0MAJ $B0MIN ${n}boot0 > "$R/sys/block/${n}boot0/uevent"
echo 8192 > "$R/sys/block/${n}boot0/size"; echo 8192 > "$R/sys/block/${n}boot1/size"
echo 1 > "$R/sys/block/${n}boot0/force_ro"; echo 0 > "$R/sys/block/${n}boot0/ro_lock_until_next_power_on"
if [ -n "$bat" ]; then
	mkdir -p "$R/sys/class/power_supply/battery" "$R/sys/class/power_supply/ac"
	echo Battery > "$R/sys/class/power_supply/battery/type"; echo "${bat%:*}" > "$R/sys/class/power_supply/battery/capacity"
	echo Mains > "$R/sys/class/power_supply/ac/type"; echo "${bat#*:}" > "$R/sys/class/power_supply/ac/online"
fi
echo 0 > "$C/drop_caches"; mount --bind "$C/drop_caches" "$R/proc/sys/vm/drop_caches"
mount -t tmpfs -o size=1200m tmpfs "$R/tmp"
mount -o loop "$SD" "$R/external_sd"
# adb sideload: the recovery serves the zip as /sideload/package.zip (read-only, no place for backups)
if [ "$zipwhere" = sideload ]; then
	mkdir -p "$R/sideload" && mount -t tmpfs -o size=1m tmpfs "$R/sideload" && : > "$R/sideload/package.zip" &&
		mount -o bind,ro "$R/external_sd/$zipn" "$R/sideload/package.zip" && mount -o remount,ro "$R/sideload"
fi
# the recovery's own mounts: /data with /sdcard bound to /data/media/0, and Android's system read-only
# (/data read-only here, so the fake recovery's own mount does not change UDA's bytes; the installer cannot tell)
chroot "$R" /sbin/sh -c "mount -o ro -t ext4 $DATADEV /data && mount -o bind /data/media/0 /sdcard && mount -o ro -t ext4 $SYSDEV $SYSMP" 2>"$C/recovery-mounts.err"
chroot "$R" /sbin/sh -c "cat /proc/mounts" > "$C/mounts-before.txt" 2>/dev/null
if [ "$busy" = 1 ]; then ( cd "$R/data/local/tmp" && exec sleep 600 ) & BUSYPID=\$!; fi
unzip -p "$R/external_sd/$zipn" META-INF/com/google/android/update-binary > "$R/tmp/updater"; chmod 755 "$R/tmp/updater"
ZP=/external_sd/$zipn; [ "$zipwhere" = internal ] && ZP=/sdcard/$zipn; [ "$zipwhere" = sideload ] && ZP=/sideload/package.zip
start=\$(date +%s)
# a hung case (qemu) fails with rc 124 instead of stopping the whole run
timeout -k 30 1800 chroot "$R" /tmp/updater 3 47 "\$ZP" 47>"$C/outfd.txt" >"$C/stdout.txt" 2>"$C/stderr.txt"
echo \$? > "$C/rc"
echo \$(( \$(date +%s) - start )) > "$C/seconds"
cp "$R/tmp/milux-install.log" "$C/install.log" 2>/dev/null
cat "$R/sys/block/${n}boot0/force_ro" > "$C/force_ro.after"
[ "$busy" = 1 ] && kill \$BUSYPID
grep -E " $R/" /proc/mounts | awk '{print \$2}' | sort -r | while read m; do umount "\$m" 2>/dev/null; done
exit 0
EOF
	)
	rc=$(cat "$C/rc"); secs=$(cat "$C/seconds")
	verdict=PASS; why=""
	grep -q '^ui_print ' "$C/outfd.txt" || { verdict=FAIL; why="$why no ui_print on the fd;"; }
	if [ "$expect" = fail ]; then
		[ "$rc" = 1 ] || { verdict=FAIL; why="$why rc=$rc (expected 1);"; }
		grep -q "$pat" "$C/stdout.txt" || { verdict=FAIL; why="$why message '$pat' missing;"; }
		grep -q 'Nothing was written' "$C/stdout.txt" || { verdict=FAIL; why="$why no 'Nothing was written';"; }
		snap_all "$L" "$C/after.txt"
		cmp -s "$C/before.txt" "$C/after.txt" || { verdict=FAIL; why="$why PARTITIONS CHANGED: $(diff "$C/before.txt" "$C/after.txt" | grep '^>' | awk '{print $3}' | tr '\n' ' ');"; }
	else
		[ "$rc" = 0 ] || { verdict=FAIL; why="$why rc=$rc;"; }
		grep -q "$pat" "$C/stdout.txt" || { verdict=FAIL; why="$why message '$pat' missing;"; }
		snap "$L" "$C/after.txt"
		skip='^$'                       # snapshot lines this case may change
		if [ "$tos" = stock ]; then	# TOS must be exactly the tested TLK now, everything else untouched
			skip=' p6$'
			[ "$(sha256sum < "${L}p6" | cut -d' ' -f1)" = "$(sha256sum < "$TOSIMG" | cut -d' ' -f1)" ] &&
				why="$why TOS = tested TLK;" || { verdict=FAIL; why="$why TOS != tested TLK;"; }
			grep -q "trusted OS written and verified" "$C/stdout.txt" || { verdict=FAIL; why="$why no TOS confirmation;"; }
			if [ "$zipwhere" = sideload ]; then	# no place for a backup: none, and the install goes on
				grep -q "backup of the old one: milux-tos-backup" "$C/stdout.txt" && { verdict=FAIL; why="$why TOS backup claimed on a sideload;"; }
				grep -q "no backup of the old one" "$C/stdout.txt" || { verdict=FAIL; why="$why no 'no backup' message;"; }
				why="$why sideload: no TOS backup;"
			else
				grep -q "backup of the old one: milux-tos-backup" "$C/stdout.txt" || { verdict=FAIL; why="$why no TOS backup message;"; }
			fi
		fi
		if [ "$logo" = stock ] && [ "$optout" = 0 ]; then	# RBL and boot0 = the tested MiLux images, EBT stock, backups on the card
			skip=' (p4|boot0)$'
			check_logo "$L" "$C" && why="$why $(cat "$C/logocheck");" || { verdict=FAIL; why="$why logo: $(cat "$C/logocheck");"; }
		fi
		for f in before after; do grep -Ev "$skip" "$C/$f.txt" > "$C/$f.keep"; done
		head -n $(wc -l < "$C/after.keep") "$C/before.keep" | cmp -s - "$C/after.keep" ||
			{ verdict=FAIL; why="$why UNTOUCHABLE AREA CHANGED: $(diff <(head -n $(wc -l < "$C/after.keep") "$C/before.keep") "$C/after.keep" | grep '^>' | awk '{print $3}' | tr '\n' ' ');"; }
		[ -n "$logopat" ] && { grep -q "$logopat" "$C/stdout.txt" && why="$why '$logopat';" || { verdict=FAIL; why="$why message '$logopat' missing;"; }; }
		[ "$(cat "$C/force_ro.after")" = 1 ] || { verdict=FAIL; why="$why boot0 force_ro left at $(cat "$C/force_ro.after");"; }
		cmp -s "${L}p22" "$LNXIMG" || { verdict=FAIL; why="$why LNX != payload;"; }
		cmp -s -n $((UDA_MIB * 1048576)) "${L}p29" "$UDAIMG" || { verdict=FAIL; why="$why UDA != payload;"; }
		if [ "$fw" = 0 ]; then
			check_app "$L" "$C" && why="$why APP = payload + install log;" || { verdict=FAIL; why="$why APP: $(cat "$C/appcheck");"; }
		else
			check_fw "$L" "$C" || { verdict=FAIL; why="$why firmware hand-off wrong ($(cat "$C/fwcheck"));"; }
			why="$why APP = payload + firmware ($(cat "$C/fwcheck"));"
		fi
		[ "$name" = fox-ok ] && { first_boot "$L" "$C" || { verdict=FAIL; why="$why first boot: $(cat "$C/firstboot")"; }; why="$why first boot: $(cat "$C/firstboot")"; }
	fi
	fb=$(grep -o "Using the zip's busybox for:.*" "$C/stdout.txt" | head -n 1)
	say "$verdict  $name ($prof, ${secs}s, rc=$rc)${fb:+ [$fb]} $why"
	losetup -d "$L"; losetup -d "$LB0"
	if [ "$optout" = 1 ] || [ "$logo" = stock ]; then	# the card is shared by all cases: take the logo files off again
		m=$(mktemp -d); mount -o loop "$SD" "$m"; rm -f "$m/milux-keep-mi-logo" "$m"/milux-rbl-backup-* "$m"/milux-boot0-backup-*; umount "$m"; rmdir "$m"
	fi
	[ "$verdict" = PASS ] && [ "${KEEP:-0}" = 0 ] && rm -rf "$C/emmc.img" "$R"
	return 0
}

check_fw() {	# APP: the payload's files + milux-stock-firmware.tar.gz with exactly the stock files
	L=$1 C=$2
	a=$(mktemp -d); b=$(mktemp -d); x=$(mktemp -d)
	mount -o ro "${L}p26" "$a"; mount -o loop,ro "$APPIMG" "$b"
	r=0
	if [ ! -f "$a/milux-stock-firmware.tar.gz" ]; then echo "no tarball" > "$C/fwcheck"; r=1
	else
		tar -xzf "$a/milux-stock-firmware.tar.gz" -C "$x"
		d1=$(diff -r "$x" "${FWEXP:-$FWREF}" 2>&1 | head -n 3)
		d2=$(diff -r --exclude=milux-stock-firmware.tar.gz --exclude=milux-install.log "$a" "$b" 2>&1 | head -n 3)
		[ -s "$a/milux-install.log" ] || d2="no milux-install.log on /boot $d2"
		if [ -n "$d1" ]; then echo "tarball differs from the stock files: $d1" > "$C/fwcheck"; r=1
		elif [ -n "$d2" ]; then echo "files differ from the payload: $d2" > "$C/fwcheck"; r=1
		else echo "tarball = stock files, $(ls "$x/etc/firmware" | wc -l) firmware files + libnvodm_imager.so; other files = payload" > "$C/fwcheck"; fi
	fi
	umount "$a" "$b"; rmdir "$a" "$b"; rm -rf "$x"
	E2 e2fsck -fn "${L}p26" >/dev/null 2>&1 || { echo "APP fsck errors" >> "$C/fwcheck"; r=1; }
	return $r
}

check_app() {	# APP without firmware: the payload's files + milux-install.log (the installer's log), nothing else
	L=$1 C=$2; r=0
	a=$(mktemp -d); b=$(mktemp -d)
	mount -o ro "${L}p26" "$a"; mount -o loop,ro "$APPIMG" "$b"
	d=$(diff -r --exclude=milux-install.log "$a" "$b" 2>&1 | head -n 3)
	if [ -n "$d" ]; then echo "files differ from the payload: $d" > "$C/appcheck"; r=1
	elif ! grep -q "is installed" "$a/milux-install.log" 2>/dev/null; then echo "no complete milux-install.log on /boot" > "$C/appcheck"; r=1
	fi
	umount "$a" "$b"; rmdir "$a" "$b"
	E2 e2fsck -fn "${L}p26" >/dev/null 2>&1 || { echo "APP fsck errors" >> "$C/appcheck"; r=1; }
	return $r
}

check_logo() {	# after logo-stock: RBL/boot0 = the tested MiLux images, EBT stock, both backups next to the zip
	L=$1 C=$2; r=0; msg=""
	h=$(sha256sum < "${L}p4" | cut -d' ' -f1); [ "$h" = $MILUX_RBL ] && msg="RBL = MiLux RBL" || { msg="RBL $h"; r=1; }
	h=$(sha256sum < "${L}p3" | cut -d' ' -f1); [ "$h" = $STOCK_RBL ] && msg="$msg, EBT stock" || { msg="$msg, EBT CHANGED $h"; r=1; }
	h=$(sha256sum < "$C/boot0.img" | cut -d' ' -f1); [ "$h" = $MILUX_B0 ] && msg="$msg, boot0 = tested BCT" || { msg="$msg, boot0 $h"; r=1; }
	grep -q "boot logo: MiLux (written and verified)" "$C/stdout.txt" || { msg="$msg, no logo confirmation"; r=1; }
	m=$(mktemp -d); mount -o loop,ro "$SD" "$m"
	a=$(sha256sum < "$m/milux-rbl-backup-${STOCK_RBL:0:12}.img" 2>/dev/null | cut -d' ' -f1)
	b=$(sha256sum < "$m/milux-boot0-backup-${STOCK_B0:0:12}.img" 2>/dev/null | cut -d' ' -f1)
	umount "$m"; rmdir "$m"
	[ "$a" = $STOCK_RBL ] && [ "$b" = $STOCK_B0 ] && msg="$msg, backups on the card verified" || { msg="$msg, backups wrong ($a $b)"; r=1; }
	echo "$msg" > "$C/logocheck"
	return $r
}

first_boot() {	# what the initramfs does at the first boot (init_functions_2nd.sh: e2fsck -p; resize2fs)
	L=$1 C=$2; p=${L}p29
	E2 e2fsck -p "$p" > "$C/fb-fsck.txt" 2>&1; r1=$?
	E2 resize2fs "$p" > "$C/fb-resize.txt" 2>&1; r2=$?
	E2 e2fsck -fn "$p" > "$C/fb-fsck2.txt" 2>&1; r3=$?
	blk=$(E2 dumpe2fs -h "$p" 2>/dev/null | awk -F: '$1 == "Block count" { gsub(/ /, "", $2); print $2 }')
	want=$(( $(cat /sys/class/block/${L#/dev/}p29/size) / 8 ))
	tree="not compared"
	if [ -n "$SRCROOT" ]; then
		a=$(mktemp -d); b=$(mktemp -d)
		if mount -o ro,noload "$p" "$a" && mount -o loop,ro,noload "$SRCROOT" "$b"; then
			d=$(rsync -ancHAX --delete "$b/" "$a/" | grep -v '^\./$' | head -n 5)
		else
			d="mount failed"
		fi
		umount "$a" "$b" 2>/dev/null; rmdir "$a" "$b"
		[ -z "$d" ] && tree="same files as the build's root image (rsync -c, -HAX)" || tree="DIFFERS: $d"
	fi
	echo "e2fsck -p rc=$r1, resize2fs rc=$r2 ($blk of $want blocks), e2fsck -fn rc=$r3, $tree" > "$C/firstboot"
	[ $r1 -le 1 ] && [ $r2 = 0 ] && [ $r3 = 0 ] && [ "$blk" = "$want" ] && case $tree in DIFF*) false ;; *) true ;; esac
}

# ---- main
gcc -O2 -static -o "$T/qwrap" "$HERE/qwrap.c"
# armv7 programs in the chroots (busybox, milux-bootlogo) run through binfmt_misc qemu-arm. `pmbootstrap shutdown`
# unregisters it, and then every twrp3/minimal case and the logo step fail at once (rc 127, "not executable")
if [ ! -e /proc/sys/fs/binfmt_misc/qemu-arm ]; then
	update-binfmts --enable qemu-arm 2>/dev/null || update-binfmts --import qemu-arm 2>/dev/null
	[ -e /proc/sys/fs/binfmt_misc/qemu-arm ] || { echo "binfmt_misc has no qemu-arm handler (update-binfmts --enable qemu-arm)" >&2; exit 1; }
	say "NOTE  qemu-arm binfmt handler was missing; enabled it again"
fi
[ -f "$PR" ] || mk_pristine
TOSHASH=$(L=$(losetup -P --show -f "$PR"); sleep 1; sha256sum < "${L}p6" | cut -d' ' -f1; losetup -d "$L")
[ -f "$SD" ] && [ "$SD" -nt "$ZIP" ] || mk_sd
# the installer checks the bootloader: every case needs the V9.2.4.0 dumps (and bl-old/ebt-old MIUI 6.5.12's)
for f in EBT.img RBL.img nvtboot-v9.2.4.0.bin bootloader-6.5.12.bin; do
	[ -r "$LOGO_ORIG/$f" ] || { echo "missing $LOGO_ORIG/$f (private bootloader dumps, see the header)" >&2; exit 1; }
done
B0PR=$T/boot0-pristine.img
[ -f "$B0PR" ] || head -c 4194304 /dev/urandom > "$B0PR"
LOGO=0
if [ -f "$LOGO_ORIG/RBL.img" ] && [ -f "$LOGO_ORIG/EBT.img" ] && [ -f "$LOGO_ORIG/boot0.img" ] &&
	[ "$(sha256sum < "$LOGO_ORIG/RBL.img" | cut -d' ' -f1)" = $STOCK_RBL ] && [ "$(sha256sum < "$LOGO_ORIG/boot0.img" | cut -d' ' -f1)" = $STOCK_B0 ]; then
	# the already-patched state for logo-milux, made with the native build of the zip's tool
	sh "$HERE/../bootlogo/build-helper.sh" "$T/milux-bootlogo-native" native >/dev/null &&
		gunzip -c "$HERE/../bootlogo/bootlogo.bin.gz" > "$T/bootlogo.bin" &&
		"$T/milux-bootlogo-native" patch-rbl "$LOGO_ORIG/RBL.img" "$T/rbl-milux.img" "$T/bootlogo.bin" >/dev/null &&
		"$T/milux-bootlogo-native" patch-bct "$LOGO_ORIG/boot0.img" "$T/boot0-milux.img" "$T/rbl-milux.img" >/dev/null &&
		[ "$(sha256sum < "$T/rbl-milux.img" | cut -d' ' -f1)" = $MILUX_RBL ] && [ "$(sha256sum < "$T/boot0-milux.img" | cut -d' ' -f1)" = $MILUX_B0 ] &&
		LOGO=1
fi
[ $LOGO = 1 ] || say "SKIP  logo-* cases: no stock bootloader dumps in LOGO_ORIG=$LOGO_ORIG (private; RBL.img EBT.img boot0.img)"
say "zip: $ZIP ($(stat -c %s "$ZIP") bytes)"
say "payload: $(cd "$OUT" && sha256sum "$(basename "$LNXIMG")" "$(basename "$APPIMG")" "$(basename "$UDAIMG")" | tr '\n' ' ')"
for c in $CASES; do
	case $c in
		fox-ok)       run_case fox-ok fox ok "MiLux .* is installed" battery=80:1 zip=MiLux-tosknown.zip ;;
		twrp3-ok)     run_case twrp3-ok twrp3 ok "MiLux .* is installed" fw=0 zip=MiLux-tosknown.zip ;;
		reinstall-fw) run_case reinstall-fw twrp3 ok "kept this tablet's speaker" fw=milux zip=MiLux-tosknown.zip ;;
		reinstall-merge) run_case reinstall-merge twrp3 ok "kept this tablet's speaker" fw=miluxmerge zip=MiLux-tosknown.zip ;;
		reinstall-oldroot) run_case reinstall-oldroot twrp3 ok "kept this tablet's speaker" fw=miluxroot zip=MiLux-tosknown.zip ;;
		minimal-ok)   run_case minimal-ok minimal ok "MiLux .* is installed" zip=MiLux-tosknown.zip ;;
		wrong-device) run_case wrong-device fox fail "this is not a Mi Pad 1" "props=ro.product.device=hammerhead" ;;
		zip-internal) run_case zip-internal twrp3 fail "on internal storage" zipwhere=internal ;;
		corrupt)      run_case corrupt fox fail "checksum mismatch in the zip" zip=MiLux-corrupt.zip ;;
		tos-stock)    run_case tos-stock twrp3 ok "MiLux .* is installed" tos=stock ;;
		bl-old)       run_case bl-old twrp3 fail "bootloader (RBL) is not MIUI V9.2.4.0" bl=old ;;
		ebt-old)      run_case ebt-old twrp3 fail "bootloader (EBT) is not MIUI V9.2.4.0" bl=ebtold ;;
		nvt-old)      run_case nvt-old twrp3 fail "nvtboot (NVC) is not MIUI V9.2.4.0" bl=nvtold ;;
		tos-stock-sideload) run_case tos-stock-sideload twrp3 ok "MiLux .* is installed" tos=stock zipwhere=sideload ;;
		tos-notlk)    run_case tos-notlk twrp3 fail "holds no NVIDIA TLK" tos=notlk ;;
		battery)      run_case battery fox fail "charge the battery first" battery=20:0 ;;
		busy)         run_case busy twrp3 fail "busy" busy=1 ;;
		layout)       run_case layout twrp3 fail "unexpected partition table" layout=bad ;;
		logo-*)       [ $LOGO = 1 ] || continue ;;&
		logo-stock)   run_case logo-stock fox ok "MiLux .* is installed" zip=MiLux-tosknown.zip logo=stock ;;
		logo-stock-bb) run_case logo-stock-bb twrp3 ok "MiLux .* is installed" zip=MiLux-tosknown.zip fw=0 logo=stock ;;
		logo-milux)   run_case logo-milux twrp3 ok "MiLux .* is installed" zip=MiLux-tosknown.zip fw=0 logo=milux "logopat=boot logo: MiLux (already)" ;;
		logo-unknown) run_case logo-unknown twrp3 ok "MiLux .* is installed" zip=MiLux-tosknown.zip fw=0 logo=unknown "logopat=not the one MiLux was tested with" ;;
		logo-badbct)  run_case logo-badbct minimal ok "MiLux .* is installed" zip=MiLux-tosknown.zip logo=badbct "logopat=not the one MiLux was tested with" ;;
		logo-optout)  run_case logo-optout twrp3 ok "MiLux .* is installed" zip=MiLux-tosknown.zip fw=0 logo=stock optout=1 "logopat=milux-keep-mi-logo" ;;
	esac
done
chown -R "$U" "$T" 2>/dev/null
echo "results: $RES"
