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
	echo "Battery ${b:-?} %   ·   $(uname -r | cut -d - -f 1) mainline   ·   USB off"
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

install_zip() {
	mount_storage
	set --
	for z in /external_sd/MiLux-*.zip /usb-otg/MiLux-*.zip; do [ -f "$z" ] && set -- "$@" "$z"; done
	if [ $# = 0 ]; then
		$UI msg "Install MiLux" "No MiLux-*.zip found on the microSD card or the USB stick.\n\nCopy the zip and its .sig file to the card, insert it and try again."
		return
	fi
	n=$($UI menu "Install MiLux" "Choose the zip" "$@" "Back")
	[ "$n" -ge $# ] && return
	shift "$n"; zip=$1
	: > $LOG
	echo "ui_print Checking the signature of ${zip##*/} ..." >> $LOG
	( if [ ! -f "$zip.sig" ]; then
		echo "ui_print No ${zip##*/}.sig next to the zip: only signed MiLux releases are installed."; echo "@@DONE 1"; exit 1
	  fi
	  sha256sum "$zip" | cut -d ' ' -f 1 | tr -d '\n' > /tmp/zip.sha256
	  if ! openssl pkeyutl -verify -pubin -inkey $KEY -rawin -in /tmp/zip.sha256 -sigfile "$zip.sig" >> $LOG 2>&1; then
		echo "ui_print The signature does not verify: this zip is not a MiLux release (or it is damaged)."; echo "@@DONE 1"; exit 1
	  fi
	  echo "ui_print Signature OK (MiLux release key)."
	  unzip -p "$zip" META-INF/com/google/android/update-binary > /tmp/update-binary && chmod 755 /tmp/update-binary &&
		sh /tmp/update-binary 3 1 "$zip"
	  echo "@@DONE $?" ) >> $LOG 2>&1 &
	$UI log "Install MiLux" $LOG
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

c=$($UI menu "MiLux Recovery" "$(status)" "Install MiLux (signed zip)" "Back up partitions (PIN)" "Erase MiLux (factory reset)" "Reboot to MiLux" "Reboot to fastboot" "Power off")
case $c in
	0) install_zip ;;
	1) backup ;;
	2) erase ;;
	3) $UI reboot ;;
	4) $UI reboot bootloader ;;
	5) $UI poweroff ;;
esac
