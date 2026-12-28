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
# Recovery profiles:
#  fox     OrangeFox fox_12.1 userland (mksh, toybox, ziptool unzip, toolbox getprop) from a real fox_12.1 ramdisk,
#          its aarch64 binaries run through qemu (qwrap); Artem-style /dev/block/platform/sdhci-tegra.3/by-name/LNX
#  twrp3   TWRP 3.x userland: busybox ash + busybox applets (armv7, qemu-arm), official-tree style by-name links
#          (boot/system/userdata) pointing at /dev/block/mmcblk0pN nodes
#  minimal busybox ash with only basic applets: no sha256sum/tar/stat, a broken gunzip, no getprop, no prop files:
#          the installer must fall back to the busybox in the zip
# Settings: ZIP (default: newest MiLux-*-recovery.zip in OUT), OUT (default ~/milux-recovery-zip/out), BASE,
# FOXROOT (unpacked fox_12.1 ramdisk), CASES (default: all).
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
T=$BASE/test
CASES=${CASES:-"fox-ok twrp3-ok minimal-ok wrong-device zip-internal corrupt tos-stock tos-notlk battery busy layout"}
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
# run_case NAME PROFILE EXPECT(ok|fail) PATTERN [options: props=FILE fw=0 zip=NAME tos=stock battery=CAP:ONLINE busy=1 layout=bad]
run_case() {
	name=$1 prof=$2 expect=$3 pat=$4; shift 4
	props="ro.product.device=mocha
ro.build.product=mocha"; fw=1; zipn=MiLux.zip; tos=psci; bat=""; busy=0; layout=good; zipwhere=sd
	for o in "$@"; do case $o in
		props=*) props=${o#props=} ;; fw=*) fw=${o#fw=} ;; zip=*) zipn=${o#zip=} ;; tos=*) tos=${o#tos=} ;;
		battery=*) bat=${o#battery=} ;; busy=*) busy=${o#busy=} ;; layout=*) layout=${o#layout=} ;; zipwhere=*) zipwhere=${o#zipwhere=} ;;
	esac; done
	C=$T/case-$name; rm -rf "$C"; mkdir -p "$C"
	cp --sparse=always "$PR" "$C/emmc.img"
	[ "$layout" = bad ] && sgdisk -c 27:XYZ "$C/emmc.img" >/dev/null
	L=$(losetup -P --show -f "$C/emmc.img"); udevadm settle 2>/dev/null; sleep 1
	n=${L#/dev/}
	if [ "$fw" = 0 ]; then head -c 16777216 /dev/urandom | dd of="${L}p26" conv=notrunc status=none; fi
	if [ "$tos" = stock ]; then
		{ printf 'Welcome to TLK\0built: 2015\0'; head -c 2000000 /dev/zero | tr '\0' 'x'; } | dd of="${L}p6" conv=notrunc status=none
	elif [ "$tos" = notlk ]; then	# no TLK at all: an unknown state the zip must not overwrite
		head -c 4194304 /dev/zero | dd of="${L}p6" conv=notrunc status=none
	fi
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
if [ -n "$bat" ]; then
	mkdir -p "$R/sys/class/power_supply/battery" "$R/sys/class/power_supply/ac"
	echo Battery > "$R/sys/class/power_supply/battery/type"; echo "${bat%:*}" > "$R/sys/class/power_supply/battery/capacity"
	echo Mains > "$R/sys/class/power_supply/ac/type"; echo "${bat#*:}" > "$R/sys/class/power_supply/ac/online"
fi
echo 0 > "$C/drop_caches"; mount --bind "$C/drop_caches" "$R/proc/sys/vm/drop_caches"
mount -t tmpfs -o size=1200m tmpfs "$R/tmp"
mount -o loop "$SD" "$R/external_sd"
# the recovery's own mounts: /data with /sdcard bound to /data/media/0, and Android's system read-only
# (/data read-only here, so the fake recovery's own mount does not change UDA's bytes; the installer cannot tell)
chroot "$R" /sbin/sh -c "mount -o ro -t ext4 $DATADEV /data && mount -o bind /data/media/0 /sdcard && mount -o ro -t ext4 $SYSDEV $SYSMP" 2>"$C/recovery-mounts.err"
chroot "$R" /sbin/sh -c "cat /proc/mounts" > "$C/mounts-before.txt" 2>/dev/null
if [ "$busy" = 1 ]; then ( cd "$R/data/local/tmp" && exec sleep 600 ) & BUSYPID=\$!; fi
unzip -p "$R/external_sd/$zipn" META-INF/com/google/android/update-binary > "$R/tmp/updater"; chmod 755 "$R/tmp/updater"
ZP=/external_sd/$zipn; [ "$zipwhere" = internal ] && ZP=/sdcard/$zipn
start=\$(date +%s)
chroot "$R" /tmp/updater 3 47 "\$ZP" 47>"$C/outfd.txt" >"$C/stdout.txt" 2>"$C/stderr.txt"
echo \$? > "$C/rc"
echo \$(( \$(date +%s) - start )) > "$C/seconds"
cp "$R/tmp/milux-install.log" "$C/install.log" 2>/dev/null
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
		if [ "$tos" = stock ]; then	# TOS must be exactly the tested TLK now, everything else untouched
			[ "$(sha256sum < "${L}p6" | cut -d' ' -f1)" = "$(sha256sum < "$TOSIMG" | cut -d' ' -f1)" ] &&
				why="$why TOS = tested TLK;" || { verdict=FAIL; why="$why TOS != tested TLK;"; }
			grep -q "trusted OS written and verified" "$C/stdout.txt" || { verdict=FAIL; why="$why no TOS confirmation;"; }
			grep -q "backup of the old one" "$C/stdout.txt" || { verdict=FAIL; why="$why no TOS backup message;"; }
			for f in before after; do grep -v ' p6$' "$C/$f.txt" > "$C/$f.not6"; done
			head -n $(wc -l < "$C/after.not6") "$C/before.not6" | cmp -s - "$C/after.not6" ||
				{ verdict=FAIL; why="$why UNTOUCHABLE AREA CHANGED (besides TOS);"; }
		else
		head -n $(wc -l < "$C/after.txt") "$C/before.txt" | cmp -s - "$C/after.txt" ||
			{ verdict=FAIL; why="$why UNTOUCHABLE AREA CHANGED: $(diff <(head -n $(wc -l < "$C/after.txt") "$C/before.txt") "$C/after.txt" | grep '^>' | awk '{print $3}' | tr '\n' ' ');"; }
		fi
		cmp -s "${L}p22" "$LNXIMG" || { verdict=FAIL; why="$why LNX != payload;"; }
		cmp -s -n $((UDA_MIB * 1048576)) "${L}p29" "$UDAIMG" || { verdict=FAIL; why="$why UDA != payload;"; }
		if [ "$fw" = 0 ]; then
			cmp -s -n $((APP_MIB * 1048576)) "${L}p26" "$APPIMG" && why="$why APP bit-identical to payload;" ||
				{ verdict=FAIL; why="$why APP != payload;"; }
		else
			check_fw "$L" "$C" || { verdict=FAIL; why="$why firmware hand-off wrong ($(cat "$C/fwcheck"));"; }
			why="$why APP = payload + firmware ($(cat "$C/fwcheck"));"
		fi
		[ "$name" = fox-ok ] && { first_boot "$L" "$C" || { verdict=FAIL; why="$why first boot: $(cat "$C/firstboot")"; }; why="$why first boot: $(cat "$C/firstboot")"; }
	fi
	fb=$(grep -o "Using the zip's busybox for:.*" "$C/stdout.txt" | head -n 1)
	say "$verdict  $name ($prof, ${secs}s, rc=$rc)${fb:+ [$fb]} $why"
	losetup -d "$L"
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
		d1=$(diff -r "$x" "$FWREF" 2>&1 | head -n 3)
		d2=$(diff -r --exclude=milux-stock-firmware.tar.gz "$a" "$b" 2>&1 | head -n 3)
		if [ -n "$d1" ]; then echo "tarball differs from the stock files: $d1" > "$C/fwcheck"; r=1
		elif [ -n "$d2" ]; then echo "files differ from the payload: $d2" > "$C/fwcheck"; r=1
		else echo "tarball = stock files, $(ls "$x/etc/firmware" | wc -l) firmware files + libnvodm_imager.so; other files = payload" > "$C/fwcheck"; fi
	fi
	umount "$a" "$b"; rmdir "$a" "$b"; rm -rf "$x"
	E2 e2fsck -fn "${L}p26" >/dev/null 2>&1 || { echo "APP fsck errors" >> "$C/fwcheck"; r=1; }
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
[ -f "$PR" ] || mk_pristine
TOSHASH=$(L=$(losetup -P --show -f "$PR"); sleep 1; sha256sum < "${L}p6" | cut -d' ' -f1; losetup -d "$L")
[ -f "$SD" ] && [ "$SD" -nt "$ZIP" ] || mk_sd
say "zip: $ZIP ($(stat -c %s "$ZIP") bytes)"
say "payload: $(cd "$OUT" && sha256sum "$(basename "$LNXIMG")" "$(basename "$APPIMG")" "$(basename "$UDAIMG")" | tr '\n' ' ')"
for c in $CASES; do
	case $c in
		fox-ok)       run_case fox-ok fox ok "MiLux .* is installed" battery=80:1 zip=MiLux-tosknown.zip ;;
		twrp3-ok)     run_case twrp3-ok twrp3 ok "MiLux .* is installed" fw=0 zip=MiLux-tosknown.zip ;;
		minimal-ok)   run_case minimal-ok minimal ok "MiLux .* is installed" zip=MiLux-tosknown.zip ;;
		wrong-device) run_case wrong-device fox fail "this is not a Mi Pad 1" "props=ro.product.device=hammerhead" ;;
		zip-internal) run_case zip-internal twrp3 fail "on internal storage" zipwhere=internal ;;
		corrupt)      run_case corrupt fox fail "checksum mismatch in the zip" zip=MiLux-corrupt.zip ;;
		tos-stock)    run_case tos-stock twrp3 ok "MiLux .* is installed" tos=stock ;;
		tos-notlk)    run_case tos-notlk twrp3 fail "holds no NVIDIA TLK" tos=notlk ;;
		battery)      run_case battery fox fail "charge the battery first" battery=20:0 ;;
		busy)         run_case busy twrp3 fail "busy" busy=1 ;;
		layout)       run_case layout twrp3 fail "unexpected partition table" layout=bad ;;
	esac
done
chown -R "$U" "$T" 2>/dev/null
echo "results: $RES"
