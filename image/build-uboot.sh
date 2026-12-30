#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-3.0-or-later
# Copyright (C) 2026 psigod
# build-uboot.sh: plain upstream U-Boot v2026.07 for the Mi Pad 1 (board/xiaomi/mocha, mocha_defconfig) in the
# chainload configuration of doc/board/xiaomi/mocha.rst, started by the stock bootloader from LNX. No overlay; one
# code change (uboot-patches/0001): honour the stock bootloader's mem= (r2 ATAGs) for U-Boot's RAM and the kernel's
# /memory, so the trusted OS and TSEC carveouts at the top of RAM stay out of Linux on every bootloader version.
# Kconfig values on top of mocha_defconfig:
#  - chainload settings from the doc (TEXT_BASE 0x80A00000, SKIP_LOWLEVEL_INIT, no OF_BOARD_SETUP, TEGRA_PRAM)
#  - data cache on (loading ~21 MB of kernel and initramfs with it off took many seconds of black screen); the
#    CI UDC loses EP0 transfers with it on ("EP0/in FAIL"), so the fallback fastboot turns it off first
#  - no display on a normal boot (uboot-patches/0004: console on serial only): the stock bootloader's boot logo stays
#    on the panel, no U-Boot text and no panel reset; the Volume Down boot menu and the fastboot fallback switch the
#    video console on
#  - stock boot mode forwarded to Linux (uboot-patches/0002): \${mocha_bootargs} = mocha.bootmode=<mode>
#  - no EFI loader: its disk hook runs out of memory on the 30-entry eMMC GPT, which also drops the partition
#    devices ("Couldn't find partition mmc 0#APP"); extlinux needs neither
#  - no TEGRA_GPU or its DT fixup (the stock bootloader sets up the MC/VPR; our DT enables the GPU) and no USB keyboard
#    (it starts the USB host on the OTG port that fastboot needs)
#  - boot command: stock watchdogs off, then extlinux.conf from APP (Nura's boot partition), USB fastboot if that
#    fails (no bootflow scan: it probes the USB host and SD and leaves fastboot broken)
#  - environment nowhere: chainloaded, U-Boot must not write to the eMMC boot partitions
# Packed as a legacy Android boot image (AOSP mkbootimg) for `fastboot boot` / `fastboot flash boot`.
# Usage: run from a work directory (WORK, default: the current one) with an ARM cross compiler (X, default
# arm-linux-gnueabihf-) and AOSP's mkbootimg.py (MKBOOTIMG, default: mkbootimg.py on PATH); the patches are
# taken from ../patches/u-boot next to this script. Output: $WORK/$OUT.
set -euo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
cd "${WORK:-.}"
WORKDIR=$(pwd)
[ -d u-boot-upstream ] || git clone -q --depth 1 --branch v2026.07 https://source.denx.de/u-boot/u-boot.git u-boot-upstream
cd u-boot-upstream && git checkout -q -- . && git clean -qfdx
for p in "$HERE"/../patches/u-boot/*.patch; do git apply "$p"; done
# EXTLINUX/OUT: a test build that boots another extlinux file (fastboot boot only, never flashed)
EXTLINUX=${EXTLINUX:-/extlinux/extlinux.conf}; OUT=${OUT:-u-boot-mocha-upstream.img}
# DIAGARGS: a test build that loads /vmlinuz, the DTB and /initramfs from APP itself and boots them with these
# kernel arguments instead of extlinux.conf (fastboot boot only, never flashed)
DIAGARGS=${DIAGARGS:-}
X=${X:-arm-linux-gnueabihf-}
make CROSS_COMPILE=$X mocha_defconfig > /dev/null
C=scripts/config
$C --set-val TEXT_BASE 0x80A00000 -e SKIP_LOWLEVEL_INIT -d OF_BOARD_SETUP -e TEGRA_PRAM
$C -d SYS_DCACHE_OFF -e CMD_BMP -e BMP_24BPP -d EFI_LOADER -d TEGRA_GPU -d OF_SYSTEM_SETUP -d USB_KEYBOARD
# the stock bootloader arms a Tegra watchdog (~2 min) before jumping to us: unlock + disable WDT0-4 first thing
WDOFF="mw.l 6000510c c45a; mw.l 60005108 2; mw.l 6000512c c45a; mw.l 60005128 2; mw.l 6000514c c45a; mw.l 60005148 2; mw.l 6000516c c45a; mw.l 60005168 2; mw.l 6000518c c45a; mw.l 60005188 2"
ADDRS="setenv kernel_addr_r 0x81000000; setenv fdt_addr_r 0x83000000; setenv ramdisk_addr_r 0x83200000; setenv scriptaddr 0x90000000; setenv pxefile_addr_r 0x90100000; setenv fdt_high ffffffff; setenv initrd_high ffffffff"
LINUX="sysboot mmc 0#APP any 0x90100000 $EXTLINUX"
[ -n "$DIAGARGS" ] && LINUX="load mmc 0#APP \${kernel_addr_r} /vmlinuz; load mmc 0#APP \${fdt_addr_r} /tegra124-xiaomi-mocha.dtb; load mmc 0#APP \${ramdisk_addr_r} /initramfs; setenv bootargs \"$DIAGARGS\"; bootz \${kernel_addr_r} \${ramdisk_addr_r}:\${filesize} \${fdt_addr_r}"
$C --set-str BOOTCOMMAND "$WDOFF; $ADDRS; $LINUX; setenv stdout serial,vidconsole; setenv stderr serial,vidconsole; echo Linux boot failed - USB fastboot; dcache off; fastboot usb 0"
$C -e ENV_IS_NOWHERE -d ENV_IS_IN_MMC -d CMD_SAVEENV -e CMD_SYSBOOT -e CMD_PXE -e CMD_MEMORY
make CROSS_COMPILE=$X olddefconfig > /dev/null
grep -E '^CONFIG_(TEXT_BASE|SKIP_LOWLEVEL_INIT|TEGRA_PRAM|TEGRA_PRAM_SIZE|ENV_IS_NOWHERE|OF_BOARD_SETUP|FASTBOOT|CMD_SYSBOOT|VIDEO|SYS_DCACHE_OFF|CMD_BMP|BMP_24BPP|EFI_LOADER|TEGRA_GPU|USB_KEYBOARD)=' .config
make CROSS_COMPILE=$X -j"$(nproc)" u-boot-dtb.bin > "$WORKDIR"/uboot-upstream-build.log 2>&1 || { tail -30 "$WORKDIR"/uboot-upstream-build.log; exit 1; }
MK=${MKBOOTIMG:-$(command -v mkbootimg.py)}          # a path to mkbootimg.py, or mkbootimg.py on PATH
[ -f "$MK" ] || { echo "mkbootimg.py not found: set MKBOOTIMG=/path/to/mkbootimg.py" >&2; exit 1; }
python3 "$MK" --header_version 0 --kernel u-boot-dtb.bin --base 0x10000000 \
  --kernel_offset 0x00008000 --ramdisk_offset 0x02000000 --second_offset 0x00f00000 --tags_offset 0x00000100 \
  --pagesize 2048 --board Mocha-UBoot --output "$WORKDIR/$OUT"
ls -la "$WORKDIR/$OUT"; sha256sum "$WORKDIR/$OUT"
