#!/bin/bash
# SPDX-License-Identifier: GPL-3.0-or-later
# Copyright (C) 2026 psigod
# test-bootlogo.sh: offline tests of the recovery zip's boot logo step. No root, no tablet, no loop devices.
#  A. milux-bootlogo on the stock dumps: it must reproduce exactly the penguin images (RBL 1362bf4b..., boot0
#     5396d9f8..., computed by an independent Python reference), upgrade the first MiLux pictures (v1, on the dev
#     tablet since 2026-12-28: 5e661c6c... / 8070a67a...) to the same bytes, pass an independent check with Python's
#     cryptography (every BCT copy's CMAC, which bytes changed), and say the right "check" on stock, v1, patched
#     and damaged inputs.
#  B. release/recovery/bootlogo.sh, sourced the way update-binary does, on fake block devices (regular files) and a
#     fake /sys/block/<boot0> (force_ro emulated: writes to boot0 fail while it is 1), under dash, busybox ash and
#     bash --posix, with write faults injected.
#
# The stock dumps are Xiaomi's code and never go into a repository: LOGO_ORIG=dir with RBL.img EBT.img boot0.img
# (default ~/Projects/mipad-mocha/linux/bootlogo/orig). Without them the tests are skipped with a notice.
# HELPER=path to a milux-bootlogo binary (default: built natively); HELPER_QEMU=qemu-arm-static for an armv7 one.
# BLTEST=work dir on disk (default ~/.cache/milux-bootlogo-test; about 200 MB). SHELLS="dash busybox bash".
set -u
HERE=$(cd "$(dirname "$0")" && pwd)
REL=$(cd "$HERE/.." && pwd)
LOGO_ORIG=${LOGO_ORIG:-$HOME/Projects/mipad-mocha/linux/bootlogo/orig}
T=${BLTEST:-$HOME/.cache/milux-bootlogo-test}
STOCK_RBL=a5810b329bf8b6e6649ad4d5b74f6998004731a7a6efe740a0cf3fd9815c41e0
STOCK_B0=1f6cb0edb78e7ccec29080d5d6a573b17319b20ce9ba0a6507bce33b5b52bfa7
# the penguin pictures (2026-12-30); V1_*: the first MiLux pictures (2026-12-28, on the dev tablet), upgraded like stock
MILUX_RBL=1362bf4b010e9a22ce87dd372470565871a6c1f6893eb128a35ddef63798220b
MILUX_B0=5396d9f82b243fe320d965dddad16c3cc9046ddb4a5ac50571531561a9ded949
V1_RBL=5e661c6c810799eb496f41e6a2bedd2d0c6ae72757d8da0d319432a84cc52891
V1_B0=8070a67ab93c1b1547e65288a0ab4f1344663a1ace8e2ed20fe5b2f3dab2f6d6
NPASS=0; NFAIL=0
res() {	# res PASS|FAIL NAME DETAILS
	echo "$1  $2${3:+  $3}"
	if [ "$1" = PASS ]; then NPASS=$((NPASS + 1)); else NFAIL=$((NFAIL + 1)); fi
}
sha() { sha256sum "$1" | cut -d ' ' -f 1; }

for f in RBL.img EBT.img boot0.img; do
	if [ ! -f "$LOGO_ORIG/$f" ]; then
		echo "SKIP  boot logo tests: the stock dumps are not here (LOGO_ORIG=$LOGO_ORIG, needs RBL.img EBT.img boot0.img)"
		exit 0
	fi
done
[ "$(sha "$LOGO_ORIG/RBL.img")" = $STOCK_RBL ] && [ "$(sha "$LOGO_ORIG/EBT.img")" = $STOCK_RBL ] &&
	[ "$(sha "$LOGO_ORIG/boot0.img")" = $STOCK_B0 ] || { echo "the dumps in $LOGO_ORIG are not the dev tablet's stock ones" >&2; exit 1; }
rm -rf "$T"; mkdir -p "$T"
O=$T/orig; mkdir -p "$O"; cp "$LOGO_ORIG/RBL.img" "$LOGO_ORIG/EBT.img" "$LOGO_ORIG/boot0.img" "$O/"
gunzip -c "$REL/bootlogo/bootlogo.bin.gz" > "$T/bootlogo.bin"

if [ -z "${HELPER:-}" ]; then
	sh "$REL/bootlogo/build-helper.sh" "$T/milux-bootlogo" native >/dev/null || { echo "build failed" >&2; exit 1; }
	HELPER=$T/milux-bootlogo
fi
if [ -n "${HELPER_QEMU:-}" ]; then
	printf '#!/bin/sh\nexec %s %s "$@"\n' "$HELPER_QEMU" "$HELPER" > "$T/mb"
else
	printf '#!/bin/sh\nexec %s "$@"\n' "$HELPER" > "$T/mb"
fi
chmod 755 "$T/mb"; MB=$T/mb
echo "helper: $HELPER ($(sha "$HELPER" | cut -c 1-16)...)${HELPER_QEMU:+ under $HELPER_QEMU}"

# ---------------------------------------------------------------- A. the helper
[ "$($MB selftest)" = ok ] && res PASS selftest "AES-128 FIPS-197, CMAC RFC 4493 x4, SHA-256 x3" || res FAIL selftest
s=$($MB check "$O/RBL.img" "$O/EBT.img" "$O/boot0.img" 2>/dev/null)
[ "$s" = stock ] && res PASS check-stock || res FAIL check-stock "got '$s'"
$MB patch-rbl "$O/RBL.img" "$T/rbl.new" "$T/bootlogo.bin" >/dev/null 2>"$T/err" &&
	$MB patch-bct "$O/boot0.img" "$T/boot0.new" "$T/rbl.new" >/dev/null 2>>"$T/err"
h1=$(sha "$T/rbl.new" 2>/dev/null); h2=$(sha "$T/boot0.new" 2>/dev/null)
[ "$h1" = $MILUX_RBL ] && [ "$h2" = $MILUX_B0 ] &&
	res PASS reproduce "RBL $h1, boot0 $h2 = the Python reference (penguin pictures)" ||
	res FAIL reproduce "RBL $h1 boot0 $h2 $(cat "$T/err")"
s=$($MB check "$T/rbl.new" "$O/EBT.img" "$T/boot0.new" 2>/dev/null)
[ "$s" = milux ] && res PASS check-milux || res FAIL check-milux "got '$s'"
# the first MiLux pictures (v1; private dumps RBL-milux-v1.img boot0-milux-v1.img next to the stock ones)
V1=0
if [ -f "$LOGO_ORIG/RBL-milux-v1.img" ] && [ -f "$LOGO_ORIG/boot0-milux-v1.img" ] &&
	[ "$(sha "$LOGO_ORIG/RBL-milux-v1.img")" = $V1_RBL ] && [ "$(sha "$LOGO_ORIG/boot0-milux-v1.img")" = $V1_B0 ]; then
	V1=1; cp "$LOGO_ORIG/RBL-milux-v1.img" "$O/RBL-v1.img"; cp "$LOGO_ORIG/boot0-milux-v1.img" "$O/boot0-v1.img"
	s=$($MB check "$O/RBL-v1.img" "$O/EBT.img" "$O/boot0-v1.img" 2>/dev/null)
	[ "$s" = milux-v1 ] && res PASS check-milux-v1 || res FAIL check-milux-v1 "got '$s'"
	$MB patch-rbl "$O/RBL-v1.img" "$T/rbl.v1new" "$T/bootlogo.bin" >/dev/null 2>"$T/err" &&
		$MB patch-bct "$O/boot0-v1.img" "$T/boot0.v1new" "$T/rbl.v1new" >/dev/null 2>>"$T/err"
	cmp -s "$T/rbl.v1new" "$T/rbl.new" && cmp -s "$T/boot0.v1new" "$T/boot0.new" &&
		res PASS upgrade-v1 "v1 -> the same RBL and boot0 as stock -> penguin" || res FAIL upgrade-v1 "$(cat "$T/err")"
	rm -f "$T/rbl.v1new" "$T/boot0.v1new"
else
	echo "NOTE  no v1 dumps (RBL-milux-v1.img, boot0-milux-v1.img) in $LOGO_ORIG: v1 cases skipped"
fi

if python3 -c 'import cryptography' 2>/dev/null; then
	out=$(python3 - "$O/RBL.img" "$T/rbl.new" "$O/boot0.img" "$T/boot0.new" "$T/bootlogo.bin" <<'PY'
import struct, sys
from cryptography.hazmat.primitives.cmac import CMAC
from cryptography.hazmat.primitives.ciphers import algorithms
def cm(d):
    c = CMAC(algorithms.AES(bytes(16))); c.update(d); return c.finalize()
rbl, new, b0, b0n, data = (open(p, "rb").read() for p in sys.argv[1:6])
pix = [(0x831d0 + 12, 128 * 120 * 4), (0x921f8 + 12, 506 * 656 * 4)]
ok = len(new) == len(rbl)
ok &= new[pix[0][0]:pix[0][0] + pix[0][1]] + new[pix[1][0]:pix[1][0] + pix[1][1]] == data
masked = bytearray(new)
for o, n in pix: masked[o:o + n] = rbl[o:o + n]
ok &= bytes(masked) == rbl
offs = [0, 0x2000] + [0x4000 * i for i in range(1, 63)]
e2, e3 = 0x1b4c + 2 * 0x12c + 0x1c, 0x1b4c + 3 * 0x12c + 0x1c
nc = cm(new[:0x400000]); sc = cm(rbl[:0x400000])
diff = sum(1 for i in range(len(b0)) if b0[i] != b0n[i])
allowed = set()
for o in offs: allowed |= set(range(o + 0x310, o + 0x320)) | set(range(o + e2, o + e2 + 16))
ok &= all(b0[i] == b0n[i] for i in range(len(b0)) if i not in allowed)
for o in offs:
    c = b0n[o:o + 0x2000]
    ok &= cm(c[0x6b0:]) == c[0x310:0x320] and c[e2:e2 + 16] == nc and c[e3:e3 + 16] == sc
print("ok" if ok else "BAD", diff)
PY
)
	case $out in ok*) res PASS python-crosscheck "64 copies signed, entry 2 = CMAC(new RBL), entry 3 = stock, ${out#ok } bytes changed in boot0, RBL changed only in the pixels" ;;
		*) res FAIL python-crosscheck "$out" ;; esac
else
	echo "NOTE  python3 cryptography missing: independent cross-check skipped"
fi

# damaged inputs: all must be "unknown"
pyflip() { python3 -c "import sys; p,o,x=sys.argv[1],int(sys.argv[2],0),int(sys.argv[3],0); d=bytearray(open(p,'rb').read()); d[o]^=x; open(p,'wb').write(d)" "$@"; }
resign() {	# resign FILE COPY_INDEX|all OFFSET XOR: change a byte in BCT copies, then sign them again (valid signature)
	python3 - "$@" <<'PY'
import sys
from cryptography.hazmat.primitives.cmac import CMAC
from cryptography.hazmat.primitives.ciphers import algorithms
p, which, off, x = sys.argv[1], sys.argv[2], int(sys.argv[3], 0), int(sys.argv[4], 0)
d = bytearray(open(p, "rb").read())
offs = [0, 0x2000] + [0x4000 * i for i in range(1, 63)]
for i, o in enumerate(offs):
    if which != "all" and int(which) != i: continue
    d[o + off] ^= x
    c = CMAC(algorithms.AES(bytes(16))); c.update(bytes(d[o + 0x6b0:o + 0x2000])); d[o + 0x310:o + 0x320] = c.finalize()
open(p, "wb").write(d)
PY
}
unk() {	# unk NAME RBL EBT BOOT0
	s=$($MB check "$2" "$3" "$4" 2>"$T/why")
	[ "$s" = unknown ] && res PASS "check-$1" "unknown ($(head -n 1 "$T/why"))" || res FAIL "check-$1" "got '$s'"
}
D=$T/damaged; mkdir -p "$D"
cp "$O/RBL.img" "$D/rbl-tail"; pyflip "$D/rbl-tail" 0x600000 1; unk rbl-1byte-tail "$D/rbl-tail" "$O/EBT.img" "$O/boot0.img"
cp "$O/RBL.img" "$D/rbl-code"; pyflip "$D/rbl-code" 0x1000 1; unk rbl-1byte-code "$D/rbl-code" "$O/EBT.img" "$O/boot0.img"
cp "$O/EBT.img" "$D/ebt"; pyflip "$D/ebt" 0x1000 1; unk ebt-1byte "$O/RBL.img" "$D/ebt" "$O/boot0.img"
cp "$O/boot0.img" "$D/b0-sig"; pyflip "$D/b0-sig" $((0x4000 * 6 + 0x310)) 1; unk bct-badsig-copy7 "$O/RBL.img" "$O/EBT.img" "$D/b0-sig"
cp "$O/boot0.img" "$D/b0-body"; pyflip "$D/b0-body" $((0x2000 + 0x1000)) 1; unk bct-body-copy1 "$O/RBL.img" "$O/EBT.img" "$D/b0-body"
if python3 -c 'import cryptography' 2>/dev/null; then
	cp "$O/boot0.img" "$D/b0-c63"; resign "$D/b0-c63" 63 0x1000 1; unk bct-copy63-differs-signed "$O/RBL.img" "$O/EBT.img" "$D/b0-c63"
	cp "$O/boot0.img" "$D/b0-attr"; resign "$D/b0-attr" all $((0x1b4c + 2 * 0x12c + 24)) 1; unk bct-entry2-attr-signed "$O/RBL.img" "$O/EBT.img" "$D/b0-attr"
	cp "$O/boot0.img" "$D/b0-blk"; resign "$D/b0-blk" all $((0x1b4c + 2 * 0x12c + 4)) 2; unk bct-entry2-block-signed "$O/RBL.img" "$O/EBT.img" "$D/b0-blk"
fi
head -c 4190208 "$O/boot0.img" > "$D/b0-short"; unk boot0-short "$O/RBL.img" "$O/EBT.img" "$D/b0-short"
unk new-rbl-old-bct "$T/rbl.new" "$O/EBT.img" "$O/boot0.img"
unk old-rbl-new-bct "$O/RBL.img" "$O/EBT.img" "$T/boot0.new"
# the patch commands refuse anything but the tested inputs, and write nothing then
rm -f "$D/out"
$MB patch-rbl "$D/rbl-code" "$D/out" "$T/bootlogo.bin" >/dev/null 2>&1 || [ -e "$D/out" ] || r1=ok
cp "$T/bootlogo.bin" "$D/data"; pyflip "$D/data" 100 1
$MB patch-rbl "$O/RBL.img" "$D/out" "$D/data" >/dev/null 2>&1 || [ -e "$D/out" ] || r2=ok
$MB patch-bct "$D/b0-sig" "$D/out" "$T/rbl.new" >/dev/null 2>&1 || [ -e "$D/out" ] || r3=ok
$MB patch-bct "$O/boot0.img" "$D/out" "$O/RBL.img" >/dev/null 2>&1 || [ -e "$D/out" ] || r4=ok
$MB patch-bct "$T/boot0.new" "$D/out" "$T/rbl.new" >/dev/null 2>&1 || [ -e "$D/out" ] || r5=ok
[ "${r1:-}${r2:-}${r3:-}${r4:-}${r5:-}" = okokokokok ] && res PASS patch-refuses "non-stock RBL, damaged data, bad BCT signature, stock RBL as NEWRBL, already patched BCT" ||
	res FAIL patch-refuses "${r1:-r1} ${r2:-r2} ${r3:-r3} ${r4:-r4} ${r5:-r5}"
rm -rf "$D"

# ---------------------------------------------------------------- B. bootlogo.sh on fake block files
cat > "$T/driver.sh" <<'EOF'
# driver.sh CASE_DIR FAULT: what update-binary does around bootlogo_step, with files for the block devices
C=$1; FAULT=$2
W=$C/w; LOG=$C/log; mkdir -p "$W"; : > "$LOG"
ui() { printf '%s\n' "$*"; printf '%s\n' "$*" >> "$LOG"; }
log() { printf '%s\n' "$*" >> "$LOG"; }
blockdev() { return 0; }
RBL_DEV=$C/dev/RBL; EBT_DEV=$C/dev/EBT; BOOT0_DEV=$C/dev/boot0; BOOT0_SYS=$C/sys
BL_HELPER=$MB; BL_DATA=$BLDATA; BL_MILUX_SHA=$MILUX_RBL
BL_BAKDIR=$C/sd; [ -f "$C/nobak" ] && BL_BAKDIR=""
BL_OPTOUT=0; [ -f "$C/sd/milux-keep-mi-logo" ] && BL_OPTOUT=1
corrupt() { printf 'CORRUPTCORRUPT!!' | command dd of="$1" bs=1 seek=$2 conv=notrunc 2>/dev/null; }
# the kernel refuses writes to boot0 while force_ro is 1; faults are injected after the real write
dd() {
	_if=""; _of=""
	for _a in "$@"; do case $_a in if=*) _if=${_a#if=} ;; of=*) _of=${_a#of=} ;; esac; done
	if [ "$_of" = "$BOOT0_DEV" ] && [ "$(cat "$BOOT0_SYS/force_ro")" != 0 ]; then
		echo "dd: $BOOT0_DEV: Operation not permitted" >&2; echo "boot0 write while force_ro=1" >> "$C/violations"; return 1
	fi
	[ "$_of" = "$EBT_DEV" ] && { echo "write to EBT" >> "$C/violations"; return 1; }
	case $_of in "$RBL_DEV"|"$BOOT0_DEV") echo "write $_of <- $_if (force_ro $(cat "$BOOT0_SYS/force_ro"))" >> "$C/writes" ;; esac
	command dd "$@"; _r=$?
	case "$FAULT:$_of:$_if" in
		rbl-new:"$RBL_DEV":*bl-rbl.new|rbl-all:"$RBL_DEV":*) corrupt "$RBL_DEV" 1048576 ;;
		boot0-new:"$BOOT0_DEV":*bl-boot0.new|boot0-all:"$BOOT0_DEV":*) corrupt "$BOOT0_DEV" 33552 ;;
	esac
	return $_r
}
. "$BLSCRIPT"
bootlogo_step
echo "rc=$?" >> "$C/rc"
ls "$W" | grep '^bl-' > "$C/leftovers"
EOF

# run_step SHELL NAME SETUP FAULT EXPECT_RC EXPECT_RBL EXPECT_B0 PATTERN BACKUPS(0|1); RBL/B0: sha, same or any
run_step() {
	sh_=$1 name=$2 setup=$3 fault=$4 xrc=$5 xrbl=$6 xb0=$7 pat=$8 xbak=$9
	C=$T/step/$sh_-$name; rm -rf "$C"; mkdir -p "$C/dev" "$C/sys" "$C/sd"
	cp "$O/RBL.img" "$C/dev/RBL"; cp "$O/EBT.img" "$C/dev/EBT"; cp "$O/boot0.img" "$C/dev/boot0"
	echo 1 > "$C/sys/force_ro"; echo 0 > "$C/sys/ro_lock_until_next_power_on"
	case $setup in
		milux) cp "$T/rbl.new" "$C/dev/RBL"; cp "$T/boot0.new" "$C/dev/boot0" ;;
		v1) cp "$O/RBL-v1.img" "$C/dev/RBL"; cp "$O/boot0-v1.img" "$C/dev/boot0" ;;
		unknown) pyflip "$C/dev/RBL" 0x600000 1 ;;
		badbct) pyflip "$C/dev/boot0" $((0x4000 * 6 + 0x310)) 1 ;;
		optout) : > "$C/sd/milux-keep-mi-logo" ;;
		nobak) : > "$C/nobak" ;;
		locked) echo 1 > "$C/sys/ro_lock_until_next_power_on" ;;
		rostuck) chmod 444 "$C/sys/force_ro" ;;
	esac
	r0=$(sha "$C/dev/RBL"); b0=$(sha "$C/dev/boot0")
	case $sh_ in dash) cmd="dash" ;; busybox) cmd="busybox ash" ;; bash) cmd="bash --posix" ;; esac
	MB=$MB BLDATA=$T/bootlogo.bin MILUX_RBL=$MILUX_RBL BLSCRIPT=$REL/recovery/bootlogo.sh \
		$cmd "$T/driver.sh" "$C" "$fault" > "$C/out" 2>"$C/err"
	rc=$(sed -n 's/^rc=//p' "$C/rc" 2>/dev/null)
	v=PASS; why=""
	[ "$rc" = "$xrc" ] || { v=FAIL; why="$why rc=$rc (want $xrc);"; }
	grep -q -- "$pat" "$C/out" || { v=FAIL; why="$why message '$pat' missing;"; }
	[ "$xrbl" = same ] && xrbl=$r0; [ "$xb0" = same ] && xb0=$b0
	[ "$xrbl" = any ] || [ "$(sha "$C/dev/RBL")" = "$xrbl" ] || { v=FAIL; why="$why RBL $(sha "$C/dev/RBL" | cut -c 1-12);"; }
	[ "$xb0" = any ] || [ "$(sha "$C/dev/boot0")" = "$xb0" ] || { v=FAIL; why="$why boot0 $(sha "$C/dev/boot0" | cut -c 1-12);"; }
	[ "$(sha "$C/dev/EBT")" = $STOCK_RBL ] || { v=FAIL; why="$why EBT CHANGED;"; }
	[ "$(cat "$C/sys/force_ro")" = 1 ] || { v=FAIL; why="$why force_ro left at $(cat "$C/sys/force_ro");"; }
	[ -s "$C/violations" ] && { v=FAIL; why="$why $(head -n 1 "$C/violations");"; }
	[ -s "$C/leftovers" ] && { v=FAIL; why="$why leftovers in W;"; }
	nb=$(ls "$C/sd" | grep -c '^milux-.*-backup-')
	if [ "$xbak" = 1 ]; then
		[ "$nb" = 2 ] && [ "$(sha "$C/sd/milux-rbl-backup-${r0:0:12}.img")" = "$r0" ] &&
			[ "$(sha "$C/sd/milux-boot0-backup-${b0:0:12}.img")" = "$b0" ] || { v=FAIL; why="$why backups wrong;"; }
	else
		[ "$nb" = 0 ] || { v=FAIL; why="$why unexpected backups;"; }
	fi
	# device writes (RBL and boot0 only; a write to EBT is a violation above)
	nw=$(grep -c . "$C/writes" 2>/dev/null); nw=${nw:-0}
	# a clean run writes RBL once and the 64 BCT slots of boot0 once, nothing else
	[ "$fault" = none ] && [ "$xbak" = 1 ] && [ "$nw" != 65 ] && { v=FAIL; why="$why $nw device writes (want 65);"; }
	[ "$v" = PASS ] && rm -rf "$C/dev"
	res "$v" "step-$name ($sh_)" "rc=$rc, $nw device writes, $(grep -m 1 -o -- "$pat" "$C/out")${why:+ |$why}"
}
SHELLS=${SHELLS:-"dash busybox bash"}
for s in $SHELLS; do
	case $s in busybox) command -v busybox >/dev/null || { echo "NOTE  no busybox: skipped"; continue; } ;;
		*) command -v $s >/dev/null || { echo "NOTE  no $s: skipped"; continue; } ;; esac
	run_step $s logo-stock stock none 0 $MILUX_RBL $MILUX_B0 "boot logo: MiLux (written and verified)" 1
	run_step $s logo-milux milux none 0 same same "boot logo: MiLux (already)" 0
	[ $V1 = 1 ] && run_step $s logo-v1-upgrade v1 none 0 $MILUX_RBL $MILUX_B0 "boot logo: MiLux (written and verified)" 1
	run_step $s logo-unknown unknown none 0 same same "not the one MiLux was tested with" 0
	run_step $s logo-badbct badbct none 0 same same "not the one MiLux was tested with" 0
	run_step $s logo-optout optout none 0 same same "milux-keep-mi-logo" 0
	run_step $s logo-nobackup nobak none 0 same same "no place for a backup" 0
	run_step $s logo-wplocked locked none 0 same same "write-protected" 0
	run_step $s logo-forcero-stuck rostuck none 0 same same "cannot unlock boot0" 0
	run_step $s logo-rbl-fault stock rbl-new 0 same same "the original was put back" 1
	run_step $s logo-rbl-fault-hard stock rbl-all 2 any same "DO NOT REBOOT" 1
	run_step $s logo-boot0-fault stock boot0-new 0 same same "both originals were put back" 1
	run_step $s logo-boot0-fault-hard stock boot0-all 2 $MILUX_RBL any "DO NOT REBOOT" 1
done
echo "summary: $NPASS passed, $NFAIL failed"
[ "$NFAIL" = 0 ]
