#!/bin/bash
# SPDX-License-Identifier: GPL-3.0-or-later
# Copyright (C) 2026 psigod
# check-partitions.sh [--fix]: with the Mi Pad RAM-booted into TWRP, hash every eMMC partition except APP (p26) and
# UDA (p29) on the tablet and compare with your own full backup taken earlier (BACKUP: a directory with one
# pNN-NAME.img per partition and their SHA256SUMS.local, as `sha256sum pNN-*.img`). Prints OK / DIFFERS per partition.
# --fix: write the backup image back to every partition that differs (p01-p25, p27), then hash it again.
#        CAC (p28, Android cache) is only reported; MiLux does not use it.
# Nothing is written without --fix. APP and UDA are written by the image install (flash.sh).
# Usage: SERIAL=<adb serial> BACKUP=/path/to/backup/raw ./check-partitions.sh [--fix]
set -u
S=${SERIAL:?set SERIAL to the adb serial of the tablet}
A="adb -s $S"
BK=${BACKUP:?set BACKUP to the directory of your partition backup}
FIX=0
[ "${1:-}" = --fix ] && FIX=1
$A get-state 2>/dev/null | grep -q recovery || { echo "adb $S is not in recovery (TWRP)" >&2; exit 1; }

devhash() { $A shell "dd if=/dev/block/mmcblk0p$1 bs=4194304 2>/dev/null | sha256sum" | cut -d' ' -f1 | tr -d '\r'; }

bad=()
for f in "$BK"/p[0-9][0-9]-*.img; do
	b=$(basename "$f" .img)          # p22-LNX
	n=$((10#${b:1:2}))
	case $n in 26|29) continue ;; esac
	want=$(awk -v f="$b.img" '$2 == f { print $1 }' "$BK/SHA256SUMS.local")
	have=$(devhash $n)
	if [ "$want" = "$have" ]; then
		printf '%-8s OK\n' "$b"
	else
		printf '%-8s DIFFERS (tablet %s, backup %s)\n' "$b" "${have:0:12}" "${want:0:12}"
		[ "$n" != 28 ] && bad+=("$b")
	fi
done
[ ${#bad[@]} = 0 ] && { echo "nothing to restore"; exit 0; }
echo "to restore: ${bad[*]}"
[ $FIX = 1 ] || { echo "(run again with --fix to write them back)"; exit 2; }

rc=0
for b in "${bad[@]}"; do
	n=$((10#${b:1:2}))
	echo "writing $b.img -> mmcblk0p$n"
	$A push "$BK/$b.img" /tmp/restore.img >/dev/null || { echo "push failed"; exit 1; }
	$A shell "dd if=/tmp/restore.img of=/dev/block/mmcblk0p$n bs=4194304 2>/dev/null; sync; rm -f /tmp/restore.img"
	want=$(awk -v f="$b.img" '$2 == f { print $1 }' "$BK/SHA256SUMS.local")
	have=$(devhash $n)
	if [ "$want" = "$have" ]; then echo "  $b verified"; else echo "  $b MISMATCH after write ($have)"; rc=1; fi
done
exit $rc
