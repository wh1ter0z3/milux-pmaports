# SPDX-License-Identifier: GPL-3.0-or-later
# Copyright (C) 2026 psigod
# main.sh: the MiLux recovery's menu and actions (busybox sh). Run in a loop by /init.
UI=/bin/milux-recovery-ui
KEY=/etc/milux-recovery/zip-signing.pub
LOG=/tmp/action.log

part() {	# part NAME -> /dev/mmcblk0pN (GPT name from sysfs)
	for u in /sys/class/block/mmcblk0p*/uevent; do
		grep -q "^PARTNAME=$1\$" "$u" && { echo "/dev/$(basename "$(dirname "$u")")"; return 0; }
	done
	return 1
}

status() {
	b=$(cat /sys/class/power_supply/bq27520g4-0/capacity 2>/dev/null)
	u="USB off"; [ -d $G ] && [ -n "$(cat $G/UDC 2>/dev/null)" ] && u="USB drive on"
	echo "Battery ${b:-?} %  ·  Linux $(uname -r | cut -d - -f 1)  ·  $u"
}

mount_storage() {	# the card and USB stick, read-write (the installer keeps its backups next to the zip)
	grep -q " /external_sd " /proc/mounts || for d in /dev/mmcblk1p1 /dev/mmcblk1; do
		[ -b "$d" ] && { mount -t vfat "$d" /external_sd 2>/dev/null || mount -t exfat "$d" /external_sd 2>/dev/null || mount "$d" /external_sd 2>/dev/null; } && break
	done
	grep -q " /usb-otg " /proc/mounts || for d in /dev/sda1 /dev/sda; do
		[ -b "$d" ] && { mount -t vfat "$d" /usb-otg 2>/dev/null || mount -t exfat "$d" /usb-otg 2>/dev/null || mount "$d" /usb-otg 2>/dev/null; } && break
	done
}

storage_dir() {	# the first mounted card/stick, for backups
	for m in /external_sd /usb-otg; do grep -q " $m " /proc/mounts && { echo "$m"; return 0; }; done
	return 1
}

pin_ok() {	# the MiLux PIN, checked against the hash MiLux keeps on /boot (milux-recovery.pin)
	app=$(part APP) || return 1
	mkdir -p /mnt/boot
	mount -o ro "$app" /mnt/boot 2>/dev/null
	h=$(head -n 1 /mnt/boot/milux-recovery.pin 2>/dev/null)
	umount /mnt/boot 2>/dev/null
	if [ -z "$h" ]; then
		$UI msg "Locked" "This needs your MiLux PIN, and this tablet has none stored for the recovery yet.\n\nSet or change the PIN once in MiLux (Settings > Security & lock screen); MiLux then keeps a hash of it on /boot for the recovery."
		return 1
	fi
	p=$($UI pin "Enter your PIN")
	[ -n "$p" ] && [ "$(cryptpw "$p" "$h" 2>/dev/null)" = "$h" ] && return 0
	$UI msg "Wrong PIN" "The PIN does not match."
	return 1
}

# check_and_install ZIP: signature (release key), the user's yes, then the zip's own installer
check_and_install() {
	zip=$1
	: > $LOG
	echo "ui_print Checking the signature of ${zip##*/} ..." >> $LOG
	( if [ ! -f "$zip.sig" ]; then
		echo "ui_print No ${zip##*/}.sig next to the zip: only signed MiLux releases are installed."; echo "@@DONE 1"; exit 1
	  fi
	  sha256sum "$zip" | cut -d ' ' -f 1 | tr -d '\n' > /tmp/zip.sha256
	  if ! openssl pkeyutl -verify -pubin -inkey $KEY -rawin -in /tmp/zip.sha256 -sigfile "$zip.sig" > /tmp/verify.out 2>&1; then
		echo "ui_print The signature does not verify: this zip is not a MiLux release (or it is damaged)."; echo "@@DONE 1"; exit 1
	  fi
	  echo "ui_print Signature OK: a MiLux release."; echo "@@DONE 0" ) >> $LOG 2>&1
	$UI log "Install MiLux" $LOG
	tail -n 1 $LOG | grep -q "^@@DONE 0" || return 1
	$UI confirm "Install MiLux" "Install ${zip##*/}?\n\nThis erases Android or the MiLux on this tablet and all files on it. Back up first." "Install" || return 1
	: > $LOG
	( unzip -p "$zip" META-INF/com/google/android/update-binary > /tmp/update-binary && chmod 755 /tmp/update-binary &&
		sh /tmp/update-binary 3 1 "$zip"
	  echo "@@DONE $?" ) >> $LOG 2>&1 &
	$UI log "Install MiLux" $LOG
}

install_zip() {
	mount_storage
	set --
	for z in /external_sd/MiLux-*.zip /usb-otg/MiLux-*.zip; do [ -f "$z" ] && set -- "$@" "$z"; done
	if [ $# = 0 ]; then
		$UI msg "Install MiLux" "No MiLux-*.zip found on the microSD card or the USB stick.\n\nCopy the zip and its .sig file to the card, insert it and try again, or use Install from PC."
		return
	fi
	n=$($UI menu "Install MiLux" "Choose the zip" "$@" "Back")
	[ "$n" -ge $# ] && return
	shift "$n"
	check_and_install "$1"
}

# ---- Install from PC: the tablet is a USB drive (MILUX) on the computer, an empty FAT disk in RAM; never the
# eMMC. USB is on only while these screens are open.
G=/sys/kernel/config/usb_gadget/milux
DRIVE=/run/drive/milux-drive.img

drive_on() {
	grep -q " /sys/kernel/config " /proc/mounts || mount -t configfs none /sys/kernel/config || return 1
	if [ ! -d $G ]; then
		mkdir -p $G/strings/0x409 $G/configs/c.1/strings/0x409 $G/functions/mass_storage.0 || return 1
		echo 0x1d6b > $G/idVendor; echo 0x0104 > $G/idProduct; echo 0x0200 > $G/bcdUSB
		echo MiLux > $G/strings/0x409/manufacturer; echo "MiLux Recovery" > $G/strings/0x409/product
		tr -d '\0' < /proc/device-tree/serial-number > $G/strings/0x409/serialnumber 2>/dev/null || echo milux > $G/strings/0x409/serialnumber
		echo "USB drive" > $G/configs/c.1/strings/0x409/configuration; echo 100 > $G/configs/c.1/MaxPower
		echo 1 > $G/functions/mass_storage.0/lun.0/removable
		ln -s $G/functions/mass_storage.0 $G/configs/c.1/
	fi
	echo "$DRIVE" > $G/functions/mass_storage.0/lun.0/file || return 1
	echo "$(ls /sys/class/udc | head -n 1)" > $G/UDC
}

drive_off() {
	[ -d $G ] || return 0
	echo "" > $G/UDC 2>/dev/null
	echo "" > $G/functions/mass_storage.0/lun.0/file 2>/dev/null
	sync
}

install_pc() {
	mkdir -p /run/drive
	grep -q " /run/drive " /proc/mounts || mount -t tmpfs -o size=1100m tmpfs /run/drive
	rm -f $DRIVE
	truncate -s 1000M $DRIVE && mkfs.vfat -F 32 -n MILUX $DRIVE >/dev/null 2>&1 || { $UI msg "Install from PC" "Could not make the USB drive in RAM."; return; }
	drive_on || { drive_off; $UI msg "Install from PC" "USB did not start."; return; }
	$UI usbwait "Install from PC" "Connect the tablet to your computer with a USB cable. A drive named MILUX appears: copy the MiLux zip AND its .sig file onto it, then eject (safely remove) the drive on the computer.\n\nThen tap OK."
	drive_off
	mkdir -p /usb-otg
	grep -q " /usb-otg " /proc/mounts && umount /usb-otg
	mount -o loop $DRIVE /usb-otg || { $UI msg "Install from PC" "The MILUX drive could not be read. Eject it on the computer before tapping OK."; return; }
	set --
	for z in /usb-otg/MiLux-*.zip; do [ -f "$z" ] && set -- "$@" "$z"; done
	if [ $# = 0 ]; then
		umount /usb-otg; $UI msg "Install from PC" "No MiLux-*.zip on the MILUX drive."; return
	fi
	n=0; [ $# -gt 1 ] && n=$($UI menu "Install from PC" "Choose the zip" "$@" "Back")
	if [ "$n" -lt $# ]; then shift "$n"; check_and_install "$1"; fi
	cp /tmp/milux-install.log /usb-otg/ 2>/dev/null; cp $LOG /usb-otg/milux-recovery-action.log 2>/dev/null
	sync; umount /usb-otg
	found=0
	if mount -o loop,ro $DRIVE /mnt 2>/dev/null; then
		found=$(ls /mnt | grep -c -E 'backup|\.log$')
		umount /mnt
	fi
	if [ "$found" -gt 0 ]; then
		drive_on && $UI msg "Install from PC" "The MILUX drive is back on the computer: copy the backup files and the logs (milux-*-backup-*, milux-install.log) to the computer now. They are only in the tablet's memory.\n\nThen eject the drive and tap OK."
		drive_off
	fi
	rm -f $DRIVE
}

# ---- the MiLux penguin in the bootloader (power-on logo, fastboot picture): the installer's step (bootlogo.sh,
# milux-bootlogo), on its own. Backups of the old RBL and boot0 go to /boot (MiLux's boot partition) and the card.
logo_update() {
	$UI confirm "Update boot logo" "Puts the MiLux penguin into the bootloader: the picture at power-on and the fastboot screen.\n\nOnly on the stock Mi bootloader or the first MiLux pictures; any other bootloader is left alone. The old bootloader copy and boot table are saved first (in /boot and on the card, if one is inserted)." "Update" || return
	mount_storage
	: > $LOG
	( . /etc/milux-recovery/bootlogo.sh
	  ui() { echo "ui_print $*"; }
	  LOG=/tmp/bootlogo-detail.log; : > $LOG
	  log() { echo "$*" >> $LOG; }
	  W=/tmp/bl; mkdir -p $W
	  BL_HELPER=/usr/libexec/milux/milux-bootlogo; BL_DATA=$W/bootlogo.bin; BL_OPTOUT=0
	  BL_MILUX_SHA=1362bf4b010e9a22ce87dd372470565871a6c1f6893eb128a35ddef63798220b
	  gunzip -c /usr/share/milux/bootlogo.bin.gz > $BL_DATA || { echo "ui_print the logo data does not unpack"; echo "@@DONE 1"; exit 1; }
	  RBL_DEV=$(part RBL); EBT_DEV=$(part EBT); BOOT0_DEV=/dev/mmcblk0boot0; BOOT0_SYS=/sys/block/mmcblk0boot0
	  # as in update-binary: EBT p3 at 6 MiB, RBL p4 at 14 MiB, 8 MiB each; boot0 and boot1 4 MiB
	  if [ "$RBL_DEV" != /dev/mmcblk0p4 ] || [ "$EBT_DEV" != /dev/mmcblk0p3 ] ||
		[ "$(cat /sys/class/block/mmcblk0p4/start)" != 28672 ] || [ "$(cat /sys/class/block/mmcblk0p4/size)" != 16384 ] ||
		[ "$(cat /sys/class/block/mmcblk0p3/start)" != 12288 ] || [ "$(cat /sys/class/block/mmcblk0p3/size)" != 16384 ] ||
		[ "$(cat $BOOT0_SYS/size 2>/dev/null)" != 8192 ] || [ "$(cat /sys/block/mmcblk0boot1/size 2>/dev/null)" != 8192 ]; then
		echo "ui_print The bootloader partitions are not where MiLux expects them: nothing changed."; echo "@@DONE 1"; exit 1
	  fi
	  BL_BAKDIR=""; app=$(part APP); mkdir -p /mnt/boot
	  if mount -t ext2 "$app" /mnt/boot 2>/dev/null || mount -t ext4 "$app" /mnt/boot 2>/dev/null; then
		if [ -f /mnt/boot/extlinux/extlinux.conf ]; then mkdir -p /mnt/boot/milux-bootloader-backup && BL_BAKDIR=/mnt/boot/milux-bootloader-backup
		else umount /mnt/boot; fi
	  fi
	  [ -z "$BL_BAKDIR" ] && BL_BAKDIR=$(storage_dir)
	  bootlogo_step; rc=$?
	  d=$(storage_dir) && [ "$BL_BAKDIR" != "$d" ] && [ -n "$BL_BAKDIR" ] && cp "$BL_BAKDIR"/milux-*-backup-* "$d"/ 2>/dev/null &&
		echo "ui_print (a copy of the backups is on $d too)"
	  sync; grep -q " /mnt/boot " /proc/mounts && umount /mnt/boot
	  echo "@@DONE $rc" ) >> $LOG 2>&1 &
	$UI log "Update boot logo" $LOG
}

backup() {
	pin_ok || return
	mount_storage
	dir=$(storage_dir) || { $UI msg "Back up" "Insert a microSD card or a USB stick first."; return; }
	n=$($UI menu "Back up" "To $dir" "Bootloader and boot partitions (fast)" "Everything, with the MiLux data (13 GB)" "Back")
	[ "$n" = 2 ] && return
	list="LNX APP TOS RBL EBT SOS"; [ "$n" = 1 ] && list="$list UDA"
	b=$dir/milux-backup-$(date +%Y%m%d-%H%M%S)
	: > $LOG
	( mkdir -p "$b" || { echo "@@DONE 1"; exit 1; }
	  for p in $list; do
		d=$(part $p) || continue
		echo "ui_print $p ($d) ..."
		dd if="$d" of="$b/$p.img" bs=1048576 2>/dev/null || { echo "ui_print $p FAILED"; echo "@@DONE 1"; exit 1; }
	  done
	  [ -b /dev/mmcblk0boot0 ] && dd if=/dev/mmcblk0boot0 of="$b/boot0.img" bs=1048576 2>/dev/null && echo "ui_print boot0 ..."
	  echo "ui_print checksums ..."
	  (cd "$b" && sha256sum *.img > SHA256SUMS)
	  sync
	  echo "ui_print Done: $b"
	  echo "@@DONE 0" ) >> $LOG 2>&1 &
	$UI log "Back up" $LOG
}

erase() {
	$UI confirm "Erase MiLux" "This erases the MiLux system and all your files on this tablet (the UDA partition, with discard: the data cannot be read back). The bootloader, the recovery and /boot stay.\n\nInstall MiLux again afterwards." "Erase everything" || return
	$UI confirm "Erase MiLux" "Really erase? This cannot be undone." "Yes, erase" || return
	uda=$(part UDA) || { $UI msg "Erase" "No UDA partition."; return; }
	: > $LOG
	( echo "ui_print Erasing $uda ..."
	  if blkdiscard -s "$uda" 2>/dev/null || blkdiscard "$uda" 2>/dev/null; then echo "ui_print Discarded."
	  else dd if=/dev/zero of="$uda" bs=1048576 count=256 2>/dev/null; echo "ui_print No discard: the first 256 MiB were zeroed."; fi
	  sync; echo "@@DONE 0" ) >> $LOG 2>&1 &
	$UI log "Erase MiLux" $LOG
}

c=$($UI menu "MiLux Recovery" "$(status)" "*Install MiLux from microSD / USB stick" "Install MiLux from PC (USB cable)" "Update boot logo (penguin)" "Back up partitions (PIN)" "!Erase MiLux (factory reset)" "Reboot to MiLux" "Reboot to fastboot" "Power off")
case $c in
	0) install_zip ;;
	1) install_pc ;;
	2) logo_update ;;
	3) backup ;;
	4) erase ;;
	5) $UI reboot ;;
	6) $UI reboot bootloader ;;
	7) $UI poweroff ;;
esac
