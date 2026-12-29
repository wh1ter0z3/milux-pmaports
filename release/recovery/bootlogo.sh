# SPDX-License-Identifier: GPL-3.0-or-later
# Copyright (C) 2026 psigod
#
# bootlogo.sh: the MiLux boot logo step of the recovery installer (sourced by update-binary, last of all, after
# MiLux is written and verified). It replaces the "MI" picture in the stock bootloader's RBL copy and re-signs
# the BCT in eMMC boot0 so the Boot ROM / nvtboot accept the changed RBL. EBT (the other copy of the stock
# bootloader) and its BCT entry are never touched: nvtboot tries RBL first and falls back to EBT.
#
# Plain POSIX sh (mksh, busybox ash, dash). No Xiaomi bytes come from the zip: milux-bootlogo patches this tablet's
# own RBL with MiLux's pixels and signs this tablet's own BCT; it only accepts the stock bootloader MiLux was
# tested with (or the first MiLux pictures of 2026-12-28, which it updates). The offline tests source this file with fake block files (release/test/test-bootlogo.sh).
#
# Input (set by the caller): BL_HELPER (milux-bootlogo), BL_DATA (bootlogo.bin, checked), BL_MILUX_SHA (sha256 of
# the patched RBL), RBL_DEV, EBT_DEV, BOOT0_DEV (block devices), BOOT0_SYS (/sys/block/<boot0>: force_ro),
# BL_BAKDIR (writable directory for the backups, or empty), BL_OPTOUT (1: keep the Mi logo), W (work dir).
# Uses ui, log from the caller. Returns 0 when the tablet is in a good state (logo changed, unchanged, or put back
# exactly as it was); 2 when a write could not be undone: the caller must stop with "DO NOT REBOOT".

bl_skip() { ui "  boot logo unchanged: $*"; return 0; }
bl_sha() { sha256sum "$1" | cut -d ' ' -f 1; }
bl_devsha() { dd if="$1" bs=65536 2>/dev/null | sha256sum | cut -d ' ' -f 1; }
bl_flush() {
	sync
	blockdev --flushbufs "$1" 2>/dev/null
	echo 3 > /proc/sys/vm/drop_caches 2>/dev/null
	return 0
}
bl_ro() {	# bl_ro 0|1: set boot0's force_ro and check it took
	echo "$1" > "$BOOT0_SYS/force_ro" 2>/dev/null
	[ "$(cat "$BOOT0_SYS/force_ro" 2>/dev/null)" = "$1" ]
}

# bl_put WHAT DEV FILE WANT_SHA: write FILE over DEV (all of it, or only the BCT slots for boot0), then read the
# whole device back with caches dropped; up to 3 attempts
bl_put() {
	_t=0
	while [ $_t -lt 3 ]; do
		_t=$((_t + 1))
		if [ "$1" = boot0 ]; then
			for _s in $BL_SLOTS; do
				dd if="$3" of="$2" bs=8192 count=1 skip=$_s seek=$_s conv=notrunc 2>>"$LOG"
			done
		else
			dd if="$3" of="$2" bs=65536 conv=notrunc 2>>"$LOG"
		fi
		bl_flush "$2"
		_h=$(bl_devsha "$2")
		log "bootlogo: $1 write attempt $_t: $_h (want $4)"
		[ "$_h" = "$4" ] && return 0
	done
	# boot0 only: the slots did not take; a last try with the whole image (the backup is a full copy)
	if [ "$1" = boot0 ]; then
		dd if="$3" of="$2" bs=65536 conv=notrunc 2>>"$LOG"
		bl_flush "$2"
		_h=$(bl_devsha "$2")
		log "bootlogo: $1 full-image write: $_h"
		[ "$_h" = "$4" ] && return 0
	fi
	return 1
}

bl_danger() {	# bl_danger PART: a write failed and the original could not be put back
	ui " "
	ui "!!! The bootloader ($1) did not read back correctly. DO NOT REBOOT. !!!"
	ui "Restore the backups from the recovery's terminal (Advanced > Terminal):"
	if [ "$1" = boot0 ]; then
		ui "  echo 0 > $BOOT0_SYS/force_ro"
		ui "  dd if=$BL_BOOT0_BAK of=$BOOT0_DEV bs=65536"
		ui "  echo 1 > $BOOT0_SYS/force_ro"
	fi
	ui "  dd if=$BL_RBL_BAK of=$RBL_DEV bs=65536"
	ui "  sync"
	ui "Then check: sha256sum $RBL_DEV must print $BL_RBL_SHA"
	[ "$1" = boot0 ] && ui "  and sha256sum $BOOT0_DEV must print $BL_BOOT0_SHA"
	return 2
}

bootlogo_step() {
	if [ "$BL_OPTOUT" = 1 ]; then bl_skip "milux-keep-mi-logo is next to the zip"; return 0; fi
	[ -n "$BL_BAKDIR" ] || { bl_skip "the zip is not on a writable microSD card or USB stick (no place for a backup)"; return 0; }
	[ "$("$BL_HELPER" selftest 2>>"$LOG")" = ok ] || { bl_skip "the logo tool does not run in this recovery"; return 0; }
	BL_SLOTS=$("$BL_HELPER" slots 2>>"$LOG")
	[ -n "$BL_SLOTS" ] || { bl_skip "the logo tool does not run in this recovery"; return 0; }

	# ---- read this tablet's bootloader and BCT; decide
	dd if="$RBL_DEV" of="$W/bl-rbl.img" bs=65536 2>>"$LOG" &&
		dd if="$EBT_DEV" of="$W/bl-ebt.img" bs=65536 2>>"$LOG" &&
		dd if="$BOOT0_DEV" of="$W/bl-boot0.img" bs=65536 2>>"$LOG" ||
		{ rm -f "$W"/bl-*; bl_skip "cannot read the bootloader"; return 0; }
	BL_STATE=$("$BL_HELPER" check "$W/bl-rbl.img" "$W/bl-ebt.img" "$W/bl-boot0.img" 2>>"$LOG")
	log "bootlogo: check = $BL_STATE"
	case $BL_STATE in
		milux) rm -f "$W"/bl-*; ui "  boot logo: MiLux (already)"; return 0 ;;
		stock) ;;
		milux-v1) ui "  boot logo: updating the first MiLux pictures to the penguin" ;;
		*) rm -f "$W"/bl-*; bl_skip "this tablet's bootloader is not the one MiLux was tested with"; return 0 ;;
	esac
	BL_RBL_SHA=$(bl_sha "$W/bl-rbl.img")
	BL_BOOT0_SHA=$(bl_sha "$W/bl-boot0.img")
	log "bootlogo: RBL $BL_RBL_SHA boot0 $BL_BOOT0_SHA"

	# ---- boot0 must be unlockable (force_ro) and not write-protected by the eMMC itself
	BL_LK=$(cat "$BOOT0_SYS/ro_lock_until_next_power_on" 2>/dev/null)
	[ -z "$BL_LK" ] || [ "$BL_LK" = 0 ] || { rm -f "$W"/bl-*; bl_skip "boot0 is write-protected ($BL_LK)"; return 0; }
	if ! bl_ro 0 || ! bl_ro 1; then
		bl_ro 1
		rm -f "$W"/bl-*; bl_skip "cannot unlock boot0 (force_ro)"; return 0
	fi

	# ---- the new images, checked before any write
	"$BL_HELPER" patch-rbl "$W/bl-rbl.img" "$W/bl-rbl.new" "$BL_DATA" >>"$LOG" 2>&1 &&
		[ "$(bl_sha "$W/bl-rbl.new")" = "$BL_MILUX_SHA" ] &&
		"$BL_HELPER" patch-bct "$W/bl-boot0.img" "$W/bl-boot0.new" "$W/bl-rbl.new" >>"$LOG" 2>&1 &&
		[ "$("$BL_HELPER" check "$W/bl-rbl.new" "$W/bl-ebt.img" "$W/bl-boot0.new" 2>>"$LOG")" = milux ] ||
		{ rm -f "$W"/bl-*; bl_skip "the patched images did not verify"; return 0; }
	BL_BOOT0_NEW=$(bl_sha "$W/bl-boot0.new")
	log "bootlogo: new RBL $BL_MILUX_SHA new boot0 $BL_BOOT0_NEW"
	rm -f "$W/bl-ebt.img"

	# ---- backups next to the zip, read back
	BL_RBL_BAK=$BL_BAKDIR/milux-rbl-backup-$(printf %.12s "$BL_RBL_SHA").img
	BL_BOOT0_BAK=$BL_BAKDIR/milux-boot0-backup-$(printf %.12s "$BL_BOOT0_SHA").img
	cp "$W/bl-rbl.img" "$BL_RBL_BAK" 2>>"$LOG" && cp "$W/bl-boot0.img" "$BL_BOOT0_BAK" 2>>"$LOG" && sync &&
		[ "$(bl_sha "$BL_RBL_BAK")" = "$BL_RBL_SHA" ] && [ "$(bl_sha "$BL_BOOT0_BAK")" = "$BL_BOOT0_SHA" ] ||
		{ rm -f "$W"/bl-*; bl_skip "cannot save a backup of the bootloader next to the zip"; return 0; }

	# ---- the partitions must still be what was checked (and read the same twice)
	[ "$(bl_devsha "$RBL_DEV")" = "$BL_RBL_SHA" ] && [ "$(bl_devsha "$BOOT0_DEV")" = "$BL_BOOT0_SHA" ] ||
		{ rm -f "$W"/bl-*; bl_skip "the bootloader read differently a second time"; return 0; }

	# ---- write RBL first. Until boot0 changes, the BCT still holds the stock RBL's CMAC: a half-written or
	# patched RBL is rejected and nvtboot starts EBT (stock, its BCT entry unchanged).
	ui "  boot logo: writing the MiLux logo into the bootloader (RBL, boot0). Do not turn the tablet off."
	if ! bl_put RBL "$RBL_DEV" "$W/bl-rbl.new" "$BL_MILUX_SHA"; then
		if bl_put RBL "$RBL_DEV" "$BL_RBL_BAK" "$BL_RBL_SHA"; then
			rm -f "$W"/bl-*; bl_skip "the bootloader write did not verify; the original was put back"; return 0
		fi
		rm -f "$W"/bl-*; bl_danger RBL; return 2
	fi

	# ---- then the 64 BCT copies in boot0 (entry 2 = the new RBL's CMAC, re-signed; entry 3 = EBT unchanged)
	if ! bl_ro 0; then
		bl_ro 1
		if bl_put RBL "$RBL_DEV" "$BL_RBL_BAK" "$BL_RBL_SHA"; then
			rm -f "$W"/bl-*; bl_skip "cannot unlock boot0; RBL was put back"; return 0
		fi
		rm -f "$W"/bl-*; bl_danger RBL; return 2
	fi
	if ! bl_put boot0 "$BOOT0_DEV" "$W/bl-boot0.new" "$BL_BOOT0_NEW"; then
		if bl_put boot0 "$BOOT0_DEV" "$BL_BOOT0_BAK" "$BL_BOOT0_SHA"; then
			bl_ro 1 || log "bootlogo: force_ro not set back to 1 (it is 1 again after a reboot)"
			if bl_put RBL "$RBL_DEV" "$BL_RBL_BAK" "$BL_RBL_SHA"; then
				rm -f "$W"/bl-*; bl_skip "the boot0 write did not verify; both originals were put back"; return 0
			fi
			# boot0 is stock again, so the patched RBL is rejected and EBT starts; still, say so loudly
			rm -f "$W"/bl-*; bl_danger RBL; return 2
		fi
		bl_ro 1
		rm -f "$W"/bl-*; bl_danger boot0; return 2
	fi
	bl_ro 1 || log "bootlogo: force_ro not set back to 1 (it is 1 again after a reboot)"
	rm -f "$W"/bl-*
	ui "  boot logo: MiLux (written and verified)"
	ui "  (backups of the Mi bootloader next to the zip: ${BL_RBL_BAK##*/}, ${BL_BOOT0_BAK##*/}; keep them)"
	return 0
}
