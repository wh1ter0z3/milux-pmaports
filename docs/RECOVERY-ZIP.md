# MiLux as a recovery-flashable zip

Status: design, builder and installer done; tested offline only (2026-12-28). **Nothing here has run on a real
tablet yet**; the real-device tests are the checklist at the end. Items marked **VERIFY** are not measured.

The release is `MiLux-<version>-mocha-recovery.zip`. The user copies it to a microSD card (or uses `adb sideload`)
and installs it from TWRP or OrangeFox, like any custom ROM. It replaces the fastboot route of [INSTALL.md](INSTALL.md)
(`flash.sh`), which stays as the developer path.

Files: [`release/make-recovery-zip.sh`](../release/make-recovery-zip.sh) (builder, OCI),
[`release/recovery/update-binary`](../release/recovery/update-binary) (the installer),
[`release/audit-rootfs.sh`](../release/audit-rootfs.sh) (release audit of the root image),
[`release/test/test-recovery-zip.sh`](../release/test/test-recovery-zip.sh) (offline test, OCI).
Boot logo step: [`release/recovery/bootlogo.sh`](../release/recovery/bootlogo.sh),
[`release/bootlogo/milux-bootlogo.c`](../release/bootlogo/milux-bootlogo.c) (+ `build-helper.sh`, the pictures),
[`release/test/test-bootlogo.sh`](../release/test/test-bootlogo.sh) (offline test, no root). See
[Boot logo](#boot-logo-rbl--boot0).

## Recommendation in short

- **Replace Android, no dual boot.** The zip writes exactly three partitions, found by their GPT names and checked
  by number and size: **UDA** (p29, MiLux root, ext4), **APP** (p26, MiLux `/boot`, ext2, read by U-Boot's
  extlinux) and **LNX** (p22, plain upstream U-Boot as an Android boot image, started by the stock bootloader).
  This is the same layout `flash.sh` and the running dev tablet use (read on the tablet 2026-12-28: `/` =
  `mmcblk0p29` `pmOS_root`, `/boot` = `mmcblk0p26` `pmOS_boot`, LNX = the `Mocha-UBoot` boot image, whose first
  661504 bytes are byte-identical to `u-boot-mocha-upstream.img` from the 2026-12-23 release build).
- **Never touched:** the partition table (both GPT copies), `mmcblk0boot1`, every bootloader and firmware
  partition (NVC RMB EBT DFI EKS FB WB0 MSC USP MDM MLO MRO BKB PST MDA LOG MRW BKC BKD), LN1, **SOS
  (the recovery itself, so the user can always get back into it)**, BKE, AP1, CAC. The offline test proves it
  byte for byte. Exceptions, each with a backup next to the zip first: **TOS** when it holds another TLK (see
  below), and the **boot logo step** (RBL p4 and the 64 BCT copies in `mmcblk0boot0`, only on the exact stock
  bootloader MiLux was tested with; EBT stays stock as the fallback). The partition table is **not** needed: the stock layout already has the three partitions, and
  the zip refuses to run on any other layout.
- **Payload:** raw filesystem images, cut into 128 MiB slices, each gzip-compressed and stored in the zip;
  written with `dd` straight to the partitions. Root filesystem shrunk to its minimum (rounded up to 128 MiB) and
  grown to the whole UDA by the MiLux initramfs at the first boot. Same filesystem UUIDs as the image, so the
  `pmos_root_uuid`/`pmos_boot_uuid` in `extlinux.conf` match without any rewriting.
- **Safety:** before the first write: device name, the exact 29-entry GPT, partition sizes, the trusted OS (TOS)
  must be a PSCI TLK, battery, the zip must not be on a partition it overwrites, every payload slice's SHA-256,
  everything on the targets unmounted. Any failure there leaves the tablet exactly as it was ("Nothing was
  written"). Afterwards every slice is read back from the eMMC (caches dropped) and compared.
- **Size:** 718 MB for the RC (`MiLux-20261228-rc1-mocha-recovery.zip`, root filesystem 2176 MiB in the zip,
  /boot 512 MiB, U-Boot 20 MiB; 696 MB for the 2026-12-23 test image). No zip64, the zip and
  every entry stay below 2 GiB (the builder refuses otherwise), gzip only.

## How MiLux installs today (for comparison)

`flash.sh` (stock fastboot): optional TWRP RAM boot to copy the stock firmware off Android's system partition, then
`fastboot flash boot u-boot-mocha-upstream.img` (LNX), `flash system milux-boot.simg` (APP, 512 MiB filesystem
because stock fastboot enforces a 640 MiB system size even on tablets whose APP is merged to 1.27 GiB),
`flash userdata milux-root.simg` (UDA, the full 13.7 GB filesystem). The recovery zip writes the same three
partitions with the same filesystems; only the root filesystem is smaller in the zip and grows on the tablet.

## The tablet's eMMC (read-only, dev tablet, 2026-12-28)

`/sys/class/block/mmcblk0p*/{partition,start,size}` and `PARTNAME` from the uevent; 30777344 sectors in all.

| # | name | size | zip |
|---|---|---|---|
| 1-5 | NVC RMB EBT RBL DFI | 2-8 MiB | never, except RBL (p4) in the boot logo step |
| 6 | TOS | 4 MiB | never; **read** to check it is a PSCI TLK |
| 7-21 | EKS FB WB0 MSC USP MDM MLO MRO BKB PST MDA LOG MRW BKC BKD | 1-32 MiB | never (BKB holds the factory Wi-Fi/BT addresses) |
| 22 | **LNX** | 20 MiB | **U-Boot** (Android boot image, zero-padded to the full 20 MiB) |
| 23-25 | LN1 SOS BKE | 20/20/4 MiB | never (SOS = the recovery) |
| 26 | **APP** | 1.27 GiB here (2612431 sectors; 640 MiB on a stock table) | **MiLux /boot**, 512 MiB ext2 at its start |
| 27-28 | AP1 CAC | 4.4 MiB / 384 MiB | never |
| 29 | **UDA** | 13742637056 B (26841088 sectors) | **MiLux root**, ext4 at its start, grown at the first boot |

`mmcblk0boot0`/`boot1` (4 MiB each) exist; boot1 is never opened, boot0 only by the boot logo step. The 64 GB model has a larger UDA (**VERIFY**: same
29 names?); the zip accepts any UDA at least as big as the root image, but the name list must match exactly.

**Trusted OS (TOS, p6).** The dev tablet's TOS holds NVIDIA's TLK built "Feb 16 2017" with
`platform/tegra/monitor/psci_t124.c`; the whole 4 MiB partition hashes to `a43f8267…c7aed4` (the TLK ends at byte
2101613, zeros after). The MiLux kernel's SMP bring-up, C7 and LP0 go through its PSCI 0.2 interface and SIP
`0x82000013` suspend vectors (workbench KERNEL_NOTES.md, patches 0021/0024/0070/0105); the stock 2015 TLK
("tos-psci-0.1") does not provide them.

**What the zip does today: check only, never write.** It accepts TOS when its hash is in the manifest
(`tos-sha256`, the dev tablet's `a43f8267…`), warns for any other TLK containing the PSCI monitor, and refuses a
TOS without it ("Nothing was written"). Writing TOS from the zip (as Artem's LineageOS installer does) was
requested on 2026-12-28 and designed (below), but **not implemented**: adding the secure-firmware write to the
installer was stopped by the session's permission guard, so it needs the user's own explicit decision (open
question 1). Until then the install guide must say: the PSCI 0.2 TLK must already be in TOS, e.g. by installing
Artem's LineageOS 18.1/19.1 for the Mi Pad once.

Proposed TOS write, for the user to decide on: payload `tos.000.gz` = the tested 4 MiB partition image; skip when
the TOS hash already matches; otherwise only if the partition already holds a TLK ("Welcome to TLK"), save the old
TOS next to the zip, write it **last** (after LNX), `sync` + drop caches + read back + compare, up to 3 attempts,
and a loud "do not reboot" on failure (a bad TOS means the tablet does not even reach fastboot or the recovery:
RCM/APX only). The risk window is the ~4 MiB write.

**Where users come from (Artem's LineageOS installer).** His `releasetools.py` (arttttt/android_device_xiaomi_mocha,
commit 760d6b1; read on GitHub, nothing copied) explains it: (1) it writes TOS from `tos-psci-0.2.img`, a TLK
"built in February 2017" from the Shield Tablet's sources **patched by him** (the original copies the encrypted
keys into TZRAM with a length read from DRAM; after a reboot from his kernel that length is garbage and the board
hangs after "Welcome to TLK"; his build refuses lengths beyond TZRAM, and sends TLK's printf to the UART);
original sha256 `a0519543…d2fcf2`, patched `00161e21…593300`, compared over the image length only; (2) it stages
Xiaomi's signed MIUI V9.2.4.0 bootloader blob in USP when any of EBT, RBL, NVC, RMB, WB0, DFI differ, which the
stock fastboot applies on the next normal boot (rewriting EBT/RBL and the BCT hashes, then restarting): his TLK fix
answers V9.2.4.0's nvtboot; (3) it refuses MSC; (4) it found the partitions under
`/dev/block/platform/sdhci-tegra.3/by-name/` or `/dev/block/platform/700b0600.sdhci/by-name/` in TWRP 3.2.1
(omni 7.1.2 base), which has **no** flat `/dev/block/by-name`.
No prefix of the dev tablet's TOS hashes to either of his two values, so the dev tablet runs an earlier build of
the PSCI TLK (the one in LineageOS 19.1-20261125, whose installer found TOS "already" matching on 2026-12-15,
notes/android-tracing.md) — **VERIFY** against that zip's `tos-psci-0.2.img` (the copies are on the work disk,
which was not mounted). Which build to ship, the dev tablet's or his patched one, is part of open question 1.
A copy of the dev tablet's TOS (read-only, 2026-12-28) is in the private workbench
(`mipad-mocha/private/tos-p6-devtablet.bin`), not in any repository.

The bootloaders: the release never writes EBT/RBL/NVC/RMB/WB0/DFI, boot0/boot1 or the BCT, and does not stage the
USP blob (that is a BCT rewrite by fastboot, an RCM risk). Tablets on an older MIUI bootloader than V9.2.4.0:
**VERIFY** whether the PSCI TLK and MiLux need V9.2.4.0 (his installer brings every board to it); the zip could
compare those partitions read-only and warn. Note the dev tablet's EBT was patched on 2026-12-28 (MiLux boot logo,
re-signed BCT), so its EBT hash is no reference.

**Licensing / credit of the TLK binary.** NVIDIA's TLK is open source (Trusted Little Kernel, based on Travis
Geiselbrecht's LK, MIT licence; NVIDIA's parts as published in the L4T `3rdparty/ote_partner/tlk` tree under
MIT/BSD-style terms — **VERIFY** the exact licence files of the tree the 2017 build came from), so redistributing a
build is likely allowed with the licence text; the patched build is Artem's, and his patch source is not known to
be published — **VERIFY** before shipping it. Credit: "Reference: Artem Bambalov (arttttt), TosForPSCI-0.2".

## Zip layout

```
META-INF/com/google/android/update-binary   the installer (POSIX sh)
META-INF/com/google/android/updater-script  dummy (recoveries expect it)
README.txt
milux/manifest          version, device, the expected GPT names, accepted TOS hashes, partitions + minimum sizes,
                        then one line per slice: target, offset and length (MiB), sha256 of the raw slice,
                        sha256 of the .gz entry, entry name; in write order
milux/SHA256SUMS        every file of the zip
milux/selftest.gz       "milux\n", for the gunzip self-test
milux/bin/busybox, milux/bin/ld-musl-armhf.so.1, milux/bin/SOURCES.txt
                        Alpine armv7 busybox 1.38.0-r13 + musl 1.2.6-r7, unmodified, the fallback for any tool
                        a recovery lacks (run as `ld-musl-armhf.so.1 busybox <applet>`, nothing is installed)
milux/payload/uda.NNN.gz, app.NNN.gz, lnx.000.gz    the images, 128 MiB raw per slice, stored (not deflated)
milux/payload/tos.img.gz                            the tested PSCI 0.2 TLK (written only over another TLK)
milux/bootlogo/milux-bootlogo   the logo tool, armv7, static (musl), ~46 KB, built from release/bootlogo/
milux/bootlogo/bootlogo.sh      the logo step, sourced by update-binary
milux/bootlogo/bootlogo.bin.gz  MiLux's two pictures as raw B G R 0 pixels (42 KB); SOURCES.txt
```

The manifest also lists `bootlogo-file NAME SHA256` for the three logo files (checked with the payload, before any
write), `bootlogo-data SHA256` (the unpacked pixels) and `bootlogo-rbl SHA256` (the patched RBL it must produce).
`BOOTLOGO=0` builds a zip without the step.

Write order: UDA, APP, LNX last. Until LNX changes, the stock boot path still points at Android's kernel; if the
install dies earlier, the recovery is untouched either way.

## The installer, step by step

1. Set up `/tmp/milux-install` (`TMPDIR` too: mksh puts here-documents in `/data/local/tmp`, on UDA, otherwise).
   Extract the fallback busybox. Check every tool it uses (`cat cp cut dd grep gunzip gzip head ls mkdir mknod
   mount readlink rm sha256sum sleep stat sync tar tr umount unzip wc`); missing ones, and ones failing a functional
   self-test (sha256 of "abc", gunzip of `selftest.gz`, gzip round trip, `dd bs=1048576 count=2`,
   `stat -c '%t %T' /dev/null`, `readlink -f /`, `tar -cf` + `tar -xOf`), are routed to the zip's busybox (as
   shell functions, so they also work inside pipelines). The screen and the log name them. `tar` is never used
   with `-z`: busybox tar compresses by exec'ing an external `gzip`, which a recovery may lack (found in the test).
2. Device: `ro.product.device`, `ro.build.product`, `ro.product.name` (getprop, else `/prop.default`,
   `/default.prop`) must say `mocha` (`omni_mocha`, `twrp_mocha`, `fox_mocha` accepted); no name at all is allowed
   (warning) because the next check is stricter; any other name stops.
3. Layout: the disk holding `PARTNAME=UDA` in sysfs (`/sys/class/block/*/uevent`, the kernel's own GPT names, so
   it does not matter whether the recovery makes `/dev/block/by-name`, `/dev/block/platform/sdhci-tegra.3/by-name`
   or neither, or under which names) must be an MMC device with exactly the 29 names above in that order. LNX,
   APP, UDA must be p22/p26/p29 and big enough. Device nodes: `/dev/block/<name>` if its major:minor match sysfs,
   else the installer `mknod`s its own in `/tmp/milux-install/dev`.
4. The zip must not be on internal storage (`/sdcard`, `/data`, `/storage/emulated`, ... or any filesystem whose
   `st_dev` is LNX/APP/UDA). microSD, USB-OTG, `/tmp` and `adb sideload` (`/sideload/package.zip`) are fine.
5. TOS check (above). Battery: at least 50 %, or 25 % with a charger online (`/sys/class/power_supply/*/type`
   Battery/Mains/USB); unreadable = warning only.
6. Read every payload entry once and compare its SHA-256 with the manifest.
7. Unmount everything on LNX/APP/UDA (by major:minor of each `/proc/mounts` source, plus sdcardfs/FUSE views of
   `/data` on `/sdcard`, `/storage`, `/mnt/runtime`), deepest first. A busy mount stops the install here; never a
   lazy unmount (a lazily detached `/data` would flush old writes into the new root later).
8. Firmware: mount APP read-only; if it is Android's system (MIUI `etc/firmware/tfa9890_boot.patch`, also
   `system/…` and `vendor/…` layouts), pack `etc/firmware` and `vendor/lib/libnvodm_imager.so` into
   `milux-stock-firmware.tar.gz` (in RAM, and a copy next to the zip on the card).
9. **Write** each slice: `unzip -p | gunzip -c | dd of=<partition> bs=65536 seek=<offset>` (64 KiB blocks: with `bs=1M` toybox dd failed reading the pipe, EFAULT, in the fox_12.1 sandbox under qemu).
10. `sync`, `blockdev --flushbufs`, `echo 3 > /proc/sys/vm/drop_caches`, read every slice back and compare it with
    its raw SHA-256 (this also catches a truncated pipeline, whose exit status `sh` would hide).
11. Mount the new APP (ext2) read-write and add `milux-stock-firmware.tar.gz`; the image's
    `milux-firmware-firstboot.service` installs it at the first boot (`milux-firmware-import`), deletes it and
    restarts once. The same hand-off `flash.sh` uses.
12. Boot logo, last of all (see [Boot logo](#boot-logo-rbl--boot0)): only on the tested stock bootloader, with
    backups next to the zip; every other case prints "boot logo unchanged: <reason>" and the install still succeeds.
13. Print what to do next; save the log next to the zip when the card is writable.

Errors before step 9 print "Nothing was written. The tablet is as it was." After that: a loud message that Android
is gone, the recovery and bootloader are intact, run the zip again or restore the backup.

POSIX details that matter on these shells: no shell arithmetic on byte counts (mksh's is 32-bit; everything is in
sectors or MiB), `/proc/self/fd/$OUTFD` for `ui_print` (mksh cannot redirect to fd > 9), no `local`, no arrays,
`while read; done < file` (no pipeline subshells), no GNU options.

## Boot logo (RBL + boot0)

The power-on "MI" picture lives inside Xiaomi's bootloader (no logo partition; research in the workbench,
`notes/boot-logo.md`). The installer replaces it with the MiLux logo (128x120, and the 506x656 fastboot picture) on
every tablet that runs the exact stock bootloader the dev tablet runs, as the last step of the install. Done by hand
on the dev tablet on 2026-12-28: the MiLux logo shows at power-on (so nvtboot tries RBL first and accepts the
re-signed BCT).

**No Xiaomi code in the zip.** The zip ships MiLux's own pixels (`bootlogo.bin.gz`, = `release/bootlogo/*.png` as
B G R 0), the tool and the expected hashes. `milux-bootlogo` patches the tablet's own RBL and re-signs the tablet's
own BCT. AES-128, AES-CMAC and SHA-256 are in the tool (from FIPS-197, RFC 4493, FIPS 180-4; known-answer self-test
on every run), no libraries.

**What changes.** RBL (p4, one of the two identical 8 MiB copies of the stock bootloader): the pixels of the two
picture records (0x831dc.., 0x92204..; 1,389,184 bytes; headers and code untouched), giving exactly the image tested
on the dev tablet (sha256 `5e661c6c…`). boot0: in each of the 64 BCT copies (0x0, 0x2000, then every 0x4000 to
0xf8000) the CMAC field of bootloader entry 2 (RBL, at 0x1da4 + 0x1c) = AES-CMAC (zero key) of the new RBL's first
4 MiB, and the BCT signature at 0x310 = CMAC over [0x6b0, 0x2000); 32 bytes per copy, nothing else (the tool asserts
it). EBT (p3) and BCT entry 3 (EBT's CMAC) stay stock: nvtboot falls back to EBT if RBL is rejected.

**Checks before any write** (any failure = "boot logo unchanged", nothing written, install succeeds):
- an empty file `milux-keep-mi-logo` next to the zip: skipped (keep the Mi logo);
- the zip is on a writable microSD card / USB stick (the backups go there; `adb sideload` skips the logo);
- the logo files' sha256 match the manifest; the tool runs and passes its self-test;
- EBT = p3 at sector 12288, RBL = p4 at 28672, both 16384 sectors; `<disk>boot0` and `boot1` are 8192 sectors
  (the BCT addresses the bootloader by block number counted from the start of boot0);
- `milux-bootlogo check RBL EBT BOOT0` says `stock`: EBT and RBL sha256 = the stock `a5810b32…` (all 8 MiB); all 64
  BCT copies identical and each signature valid with the zero key (this also proves the key and offsets are right
  for this unit); entries 2 and 3 have the tested block numbers (1408, 896), length 4 MiB, load/entry 0x80108000
  and attributes (9, 8); both hold CMAC(stock) = `d554334c…`. `milux` (already done) skips quietly; anything else is
  `unknown` and skipped;
- `ro_lock_until_next_power_on` of boot0 is 0, and `force_ro` can be set to 0 and back to 1;
- the patched RBL hashes to the manifest's value, the new BCT passes `check` as `milux`;
- the backups are written next to the zip and read back: `milux-rbl-backup-<sha12>.img` (8 MiB) and
  `milux-boot0-backup-<sha12>.img` (4 MiB), named after the first 12 hex digits of their sha256 (`a5810b329bf8`,
  and `1f6cb0edb78e` for the dev tablet's boot0);
- RBL and boot0 are read a second time and must still match.

**Writes**, in this order: RBL (all 8 MiB), `sync`, `blockdev --flushbufs`, drop caches, read back and compare, up
to 3 attempts. Then `echo 0 > /sys/block/mmcblk0boot0/force_ro`, the 64 BCT slots (8 KiB each, nothing between
them), read back all 4 MiB, up to 3 attempts (and one whole-image write), `force_ro` back to 1. Order rationale:
until boot0 changes, the BCT still holds the stock RBL's CMAC, so a half-written or patched RBL is rejected and
nvtboot starts EBT; EBT and its BCT entry are stock in every intermediate state. If RBL does not verify: the
backup goes back (verified) and the install ends normally with the Mi logo. If boot0 does not verify: boot0's
backup, then RBL's go back. If a restore does not verify either: "DO NOT REBOOT" with the exact restore commands,
and the installer exits with an error (MiLux itself is installed by then).

**Restore the Mi logo** (TWRP / OrangeFox terminal, in the folder with the backups, e.g. `cd /external_sd`; the
names carry the hashes of the backups, the installer prints them):

```sh
echo 0 > /sys/block/mmcblk0boot0/force_ro
dd if=milux-boot0-backup-1f6cb0edb78e.img of=/dev/block/mmcblk0boot0 bs=65536
echo 1 > /sys/block/mmcblk0boot0/force_ro
dd if=milux-rbl-backup-a5810b329bf8.img of=/dev/block/mmcblk0p4 bs=65536     # p4 = RBL
sync
sha256sum /dev/block/mmcblk0boot0 /dev/block/mmcblk0p4    # must equal the hashes in the two file names (full)
```

Do it in this order and without a reboot in between (between the two writes RBL is rejected and EBT starts, the
same intermediate state as during the install). A TWRP backup does not include RBL or boot0, so keep the two files.
(Flashing a MIUI fastboot ROM from the stock fastboot probably rewrites the bootloader and BCT too: **VERIFY**.)

**Residual risk.**
- Power loss during the RBL write: the BCT still hashes the stock RBL, so nvtboot rejects the half-written RBL and
  starts the stock EBT ("Instance[%d] bootloader is corrupted trying for next Instance !"). This fallback is in
  nvtboot's strings but **was not tested on hardware** (VERIFY: on the dev tablet, stock boot0 + MiLux RBL must boot
  with the Mi logo from EBT).
- Power loss during the boot0 write (64 x 8 KiB, well under a second): copies are mixed old/new; the Boot ROM
  uses the first copy whose signature verifies and a torn copy fails its signature, so it boots with either the
  old BCT (RBL rejected -> EBT) or the new one (MiLux RBL). Only if no copy verified would the tablet stay in APX;
  then the recovery is RCM (`tegrarcm` with the backup BCT, needs the motherboard test pad), not something a user
  can do easily.
- RBL rejected for another reason (a unit whose nvtboot checks differently): nvtboot falls back to the untouched
  stock EBT (same VERIFY as above).
- The patched RBL itself is byte-identical to the one running on the dev tablet; only the pixels differ from stock.

**Tests.** `release/test/test-bootlogo.sh` (no root; the stock dumps from `LOGO_ORIG`, private, never committed;
skipped with a notice without them): the tool reproduces the dev tablet's images exactly (RBL `5e661c6c…`, boot0
`8070a67a…`, the Python reference `make-boot-logo.py`'s output), an independent Python `cryptography` check of every
BCT copy, `check` on 12 damaged inputs (all `unknown`), the patch commands refuse non-tested inputs; then
`bootlogo.sh` on fake block files under dash, busybox ash and bash --posix, with force_ro emulated (boot0 writes fail
while it is 1) and injected write faults (RBL / boot0 write corrupt once -> originals back; always -> "DO NOT
REBOOT"). `make-recovery-zip.sh` runs it on the armv7 tool under qemu when `LOGO_ORIG` is set.
`test-recovery-zip.sh` adds full-install cases logo-stock (OrangeFox profile), logo-stock-bb (TWRP 3 busybox),
logo-milux, logo-unknown, logo-badbct (minimal busybox) and logo-optout.

## First boot

- **Filesystem size:** the MiLux initramfs (postmarketOS `init_2nd.sh`: `check_filesystem` = `e2fsck -p`, then
  `resize_root_filesystem` = `resize2fs` on the root partition) grows UDA's ext4 to the partition on every boot.
  resize2fs only does it if the filesystem was checked after its last mount: on the dev tablet's current boots it
  prints "Please run 'e2fsck -f' first" (the 2026-12-23 image was mounted after its last check). The builder
  therefore runs `e2fsck -f` last; the offline test runs exactly `e2fsck -p` + `resize2fs` on the written partition
  and gets the full 3355136 blocks. The recoveries cannot do it: their e2fsprogs predate `orphan_file`
  (e2fsprogs 1.47), which the image uses, and their 3.10 kernels cannot mount it read-write (`metadata_csum`)
  — which also protects the new root from the recovery afterwards.
- **machine-id:** absent in the 2026-12-23 image, so systemd treats the first boot as first boot and writes a new
  one (per tablet: also the stable Wi-Fi MAC). An `uninitialized` file would be the documented form
  (open question 4).
- **SSH host keys:** none in the image; sshd generates them the first time the owner turns SSH on.
- **No dev keys, PIN, encryption:** the release image must come from `build-image.sh` *without* `PASSFILE`: random
  password nobody knows, `/etc/milux/pin-unset`, the first-run setup asks for the PIN, SSH and USB networking off;
  file encryption is set up from the setup/Settings (milux-lock). `audit-rootfs.sh` enforces this and the builder
  refuses a failing image.

## Recoveries

The installer must run in all three: (1) the official TWRP for mocha, (2) Artem's TWRP, (3) Artem's OrangeFox.

| | official TWRP | Artem's TWRP | Artem's OrangeFox |
|---|---|---|---|
| version | 3.4.0-0 (2020-06-12), dl.twrp.me/mocha | **VERIFY** which build: his LineageOS installer was tested in TWRP 3.2.1 (omni_mocha 7.1.2 base); the workbench used `twrp-3.1.1-psci0.2-mtp.img`; his tree also builds twrp-12.1 | R12.0, 25.11.26 (`fox_12.1` branch of arttttt/android_device_xiaomi_mocha) |
| base | omni 5.1 (TeamWin/android_device_xiaomi_mocha has only `android-5.1`, 2016) | omni 7.1.2 (3.2.1, per his releasetools.py) | twrp-12.1 / Android 12 |
| kernel | prebuilt in the tree (stock-era 3.10) | 3.10 SmokeR24.1 (PSCI) | 3.10 SmokeR24.1 (PSCI), LZMA ramdisk |
| runs with the PSCI TOS? | **VERIFY** (a PSCI-0.2 rebuild of TWRP 3.1.1 exists for that reason) | yes (built for it) | yes |
| shell, tools | busybox (`/sbin/sh`, applets incl. unzip, gunzip, sha256sum, tar; **VERIFY** the applet list of 3.4.0) | **VERIFY** | mksh, toybox 0.8.x (dd gunzip zcat sha256sum tar stat readlink mknod mount blockdev...), `unzip` = Android `ziptool`, awk, toolbox `getprop`, e2fsprogs 1.46 (e2fsck, mke2fs, resize2fs, tune2fs), no busybox |
| partition links | `/dev/block/platform/sdhci-tegra.3/by-name/` with names `boot system userdata recovery cache` in its fstab (**VERIFY**: the stock kernel's GPT names are LNX/APP/UDA, as in every LineageOS fstab) | 3.2.1: `/dev/block/platform/sdhci-tegra.3/by-name/` and `700b0600.sdhci/by-name/` (a symlink), GPT names; **no** `/dev/block/by-name` | `/dev/block/platform/sdhci-tegra.3/by-name/{LNX,APP,UDA,...}`, no `/dev/block/by-name`, no `bootdevice` |
| card / OTG | `/external_sd` (`sdhci-tegra.2/by-num/p1`), `/usb-otg` | **VERIFY** | `/external_sd` (`sdhci-tegra.2/mmcblk1p1`), `/usb-otg` |
| /data | ext4, `/sdcard` on /data | | ext4 or f2fs (LineageOS 18/19 use f2fs), `/sdcard` on /data |
| SELinux | permissive (`androidboot.selinux=permissive`) | | permissive |
| props | `ro.product.device=mocha` (omni_mocha) **VERIFY** | **VERIFY** | `ro.product.device=mocha` |

Sources: the device trees on GitHub (TeamWin/android_device_xiaomi_mocha `android-5.1`: BoardConfig.mk, twrp.fstab;
arttttt/android_device_xiaomi_mocha `fox_12.1`: BoardConfig.mk, vendorsetup.sh, recovery.fstab, twrp.flags —
reference only, nothing copied), dl.twrp.me/mocha, and a fox_12.1 ramdisk built from the same OrangeFox sources
for another tablet (the Tab S3 project), unpacked and run under qemu. The real images of the three recoveries were
not downloaded (that needs the user's go-ahead); their applet lists are open until then.

How the installer copes with the differences, instead of trusting any of them:

- partitions by the kernel's GPT names in sysfs, never by link names; its own device nodes when needed;
- only tools both busybox and toybox have, with the options both support (`dd bs= seek= skip= count= conv=notrunc`,
  `unzip -p`, `gunzip -c`, `gzip -c`, `stat -c`, `tar -cf/-xOf`, `head -n`, `cut -d -f`); anything missing or broken comes
  from the zip's busybox, so even a recovery without `sha256sum` or with a broken `gunzip` works (tested);
- `getprop` optional (prop files, then the layout check);
- no zip64, entries < 2 GiB: TWRP on Android 5.1 reads zips with the old minzip (**VERIFY** its limit on a 32-bit
  recovery; the zip is ~0.7-1 GB);
- no compression the recoveries may lack (xz/zstd): gzip, which busybox, toybox and the fallback all have;
- `/tmp` only for small things (busybox 1.2 MB, the TOS copy 4 MiB, the firmware tarball, logs): never the images.
  The zip is never copied to RAM; without a card, `adb sideload` streams it.

OrangeFox/TWRP behaviour after a zip, to check on the device (**VERIFY**): OrangeFox's "disable DM-verity / forced
encryption" and similar boot-image patching must be off (it would patch LNX, now U-Boot); TWRP's "Install TWRP
app" on reboot must be declined (it writes into /system, now APP); after the install the recoveries cannot mount
UDA (ext4 features too new) and may say "no OS installed" — expected; "Format Data"/"Factory reset" would erase
MiLux's root.

## What a recovery can read or change on a MiLux tablet (security)

Honest answer to "TWRP has no access to the data partition": it has, in every way that matters.

- **Mounting:** the recoveries' 3.10 kernels cannot mount MiLux's root filesystem (ext4 with `metadata_csum_seed`,
  an incompatible feature from Linux 4.4, plus `orphan_file`, `metadata_csum`), so TWRP/OrangeFox show Data as
  unmountable and their file manager sees nothing (**VERIFY** on the device). That is a side effect, not
  protection.
- **Raw access:** the recovery runs as root with the whole eMMC as a block device: `dd` of UDA to a card, `adb
  pull` of `/dev/block/mmcblk0p29`, then any modern Linux reads every unencrypted file. It can also format or
  overwrite any partition, or install anything. A recovery built on a newer kernel (or a `fastboot boot` of any
  image: the bootloader is unlocked and the stock fastboot accepts unsigned images) mounts and edits the root
  filesystem directly.
- **What is protected:** only what milux-lock's file encryption covers: the user's home, moved into an fscrypt
  directory (Adiantum by default, `/etc/milux/fscrypt-policy`) whose key is wrapped by the PIN protector and a
  recovery-passphrase protector (fscrypt's passphrase hashing). Raw reads of those files give ciphertext and
  encrypted names. Everything else on UDA — the system, `/etc` (Wi-Fi passwords in NetworkManager's
  system-connections, Bluetooth pairings), `/var`, logs — is plain.
- **Limits even with encryption:** a 4-8 digit PIN can be brute-forced offline from a raw copy (the hashing makes
  each guess slow, not impossible); the system is not verified at boot, so someone with the tablet for a few minutes
  can modify the plain system (an "evil maid") to capture the PIN later; while the user is logged in the files are
  unlocked.
- **Recommendation for the release:** turn file encryption on in the first-run setup by default (with the PIN, and
  offer a longer password for people who need real protection), say plainly in the guide that anyone with physical
  access to an unlocked Mi Pad can read unencrypted data and replace the system, and that a lost tablet with a PIN
  only protects the encrypted home. Locking the bootloader again is not possible with MiLux (unsigned U-Boot).

## Dual boot?

Not for 16 GB. MiLux needs a boot filesystem (~200 MB with two kernels) and a root (~3 GB, growing); Android
needs APP (system) and UDA (data). The only free spaces are CAC (384 MiB, Android's cache) and LN1 (20 MiB):
dual boot would mean MiLux's root as a loop image inside Android's f2fs/ext4 /data (slow, fragile across Android
resets, LP0/encryption interplay untested), a second kernel slot and a boot menu in U-Boot, all for a 2014 tablet
with 2 GB RAM. Replace Android; the way back is the recovery backup.

## Getting back to Android

1. Before installing: in TWRP/OrangeFox, **Backup** every partition offered (Boot, System, Data, and in OrangeFox
   also System Image / all) to the microSD card or a computer. `flash.sh`'s TWRP route and
   `image/check-partitions.sh` do the same from fastboot.
2. To go back: boot the recovery (Power + Volume Up; the zip never touches it), **Restore** the backup (Boot =
   LNX, System = APP, Data = UDA), reboot. The Mi logo comes back only with the two bootloader backups (see
   [Boot logo](#boot-logo-rbl--boot0)); Android does not need it. Or flash a MIUI fastboot ROM from the stock fastboot mode, or reinstall
   LineageOS for the Mi Pad from the recovery.

## Building and testing (OCI)

```sh
# on the laptop
rsync -a ~/Projects/milux-pmaports/release/ oci:milux-recovery-zip/src/
# on OCI (no pmbootstrap call, so no pmb.lock needed; check df -h / first)
cd ~/milux-recovery-zip
VERSION=20261228-rc1 BOOT=rc/out/milux-boot-20261228.img ROOT=rc/out/milux-root-20261228.img \
  UBOOT=~/milux-rel/out/u-boot-mocha-upstream.img OUT=~/milux-recovery-zip/rc/zip sh src/make-recovery-zip.sh
OUT=~/milux-recovery-zip/rc/zip SRCROOT=~/milux-recovery-zip/rc/out/milux-root-20261228.img \
  sudo -E bash src/test/test-recovery-zip.sh
```

Outputs in `~/milux-recovery-zip/out`: the zip and its `.sha256`, `audit-<version>.txt`, the three payload images
(`milux-{uda,app,lnx}-<version>.img`) with `payload-<version>.sha256` (also the source images' hashes), and
`../test/results-<version>.txt`. The builder runs in 2.5 minutes for a 2 GB root.

`UBOOT` is the hook for the LNX image: any Android boot image of U-Boot (the boot-branding work produces the next
one); the zip pads it to 20 MiB and the read-back proves it landed. The RC uses the U-Boot the dev tablet runs
(`milux-rel/out/u-boot-mocha-upstream.img`, sha256 `48b51f74…`, equal to the first 661504 bytes of its LNX).

**RC image (2026-12-28).** `image/build-image.sh` without `PASSFILE` (random password, PIN unset), run on OCI
under `pmb.lock` with its own work dir (`~/milux-recovery-zip/rc/`, wrapper `rc/build-rc.sh`): kernel
7.3.1-r222, device-xiaomi-mocha 1-r122, Mesa 26.3.1-r74, milux-shell r33, milux-home r44, milux-lock r15,
milux-settings r24, 944 packages. Alpine edge has moved libdisplay-info to 0.4 (new soname) while the MiLux mpv
0.42.0-r51 and wlroots0.20 0.20.3-r53 still link `libdisplay-info.so.3`: the install could not be solved, so the
wrapper offers Alpine's libdisplay-info 0.3.0-r1 (from pmbootstrap's apk cache) in the image's local repository.
mpv and wlroots0.20 need a rebuild against 0.4 before a final release (and until then `apk upgrade` on the tablet
will be held back by that dependency).

### Offline test (2026-12-28, RC zip `MiLux-20261228-rc1-mocha-recovery.zip`)

`test/results-20261228-rc1.txt`, all **10/10 PASS** (times are under qemu, so slower than a tablet):

| case | recovery profile | result |
|---|---|---|
| fox-ok | OrangeFox fox_12.1 userland (mksh, toybox, ziptool) | installed (218 s); untouched areas byte-identical; LNX = payload; UDA = payload root image; APP = payload files + `milux-stock-firmware.tar.gz` holding exactly the fake stock files (6 firmware files + libnvodm_imager.so); TOS hash accepted ("tested TLK" path); first boot emulated: `e2fsck -p` rc 0, `resize2fs` rc 0 to 3355136 of 3355136 blocks, `e2fsck -fn` clean, same files as the build's root image (`rsync -anc -HAX`) |
| twrp3-ok | busybox (TWRP 3.x) | installed (157 s); no Android on APP; APP **bit-identical** to the payload; `/data` + `/sdcard` bind unmounted by the installer |
| minimal-ok | busybox without sha256sum/tar/stat, broken gunzip, no getprop | installed (153 s); fallback used for gzip, sha256sum, stat, tar, gunzip; firmware hand-off correct |
| wrong-device | fox, `ro.product.device=hammerhead` | refused, nothing changed |
| zip-internal | twrp3, zip on `/sdcard` | refused, nothing changed |
| corrupt | fox, one byte flipped in `uda.003.gz` | refused at the checksum pass, nothing changed |
| tos-stock | twrp3, TOS without PSCI | refused, nothing changed |
| battery | fox, 20 %, no charger | refused, nothing changed |
| busy | twrp3, a process inside `/data` | "cannot unmount /data (busy)", nothing changed |
| layout | twrp3, p27 renamed | "unexpected partition table", nothing changed |

"Nothing changed" = sha256 of the primary and backup GPT, all 29 partitions in full (TOS, LNX, APP, UDA
included). For the installs: both GPT copies, p1-p21, p23-p25, p27, p28, APP past 512 MiB and the last 64 MiB of
UDA unchanged. Bugs the test found and fixed on the way: busybox `tar -z` needs an external gzip; toybox `dd bs=1M`
from a pipe returned EFAULT under qemu (now 64 KiB blocks); toybox `umount` frees loop devices (a sandbox-only
effect, handled in the harness); an empty device name was not recognised.

Shrink check: the RC's payload root filesystem holds exactly the files of the build's 13.7 GB image
(`rsync -anc -HAX`, 0 differences, also done for the 2026-12-23 test image).

### Image audits (`release/audit-rootfs.sh`)

**RC 2026-12-28 (`MiLux-20261228-rc1`): 0 failures.** OK: no machine-id (created at the first boot), no SSH host
keys, no authorized_keys or ~/.ssh, no PEM private keys, no NOPASSWD sudo, no unrestricted nopass doas, root
locked, PIN unset (random password), no empty passwords, no Wi-Fi/Bluetooth profiles, no histories, no journal,
USB networking and SSH off, milux-firmware-firstboot present, extlinux.conf boots the root UUID, no proprietary
firmware. WARN (to review, not blockers by the script's rules):
- **`milux-repo` is not installed**: `/etc/apk/keys` lacks `milux-6b2cca03.rsa.pub` and there is no
  `/lib/apk/repositories.d/milux.list`, so the tablet would not get MiLux updates (docs/REPOSITORY.md) — add
  `milux-repo` (and `milux-pins`) to `build-image.sh`'s `ADD` for the release. **Release blocker in my view.**
- apk trusts `pmos@local-6b1838b6.rsa.pub` (the build host's throw-away pmbootstrap key) and
  `build.postmarketos.org.rsa.pub`: anything signed with the OCI local key would install.
- 23 command-limited `nopass` doas rules from Sxmo (poweroff, reboot, wake locks, rtcwake, ...); polkit rules
  returning YES: `00-sxmo.rules`, `01-sensor-claim.rules`, `50-org.freedesktop.NetworkManager.rules`.
- `/etc/machine-info` (pretty hostname "Xiaomi Mi Pad", chassis): same on every install, harmless.

**2026-12-23 image (`milux-rel/out/milux-root-20261223.img`): 4 failures**, so it is not a release image:
built with `PASSFILE` (no `/etc/milux/pin-unset`: the user has a password chosen at build time), the SSH server
enabled (`multi-user.target.wants/sshd.service`), no `milux-firmware-firstboot.service` (predates it), and (old
rule) Sxmo's nopass doas. It was also changed after its build (file mtime 09:43 vs. `raw.sha256` 08:38 on
2026-12-23; its sha256 is now `2229c8c5…`, not the recorded `f8142f6a…`).

## Real-device test checklist (with the user)

Common to every recovery, before the first test: full backup of all partitions to the card and the laptop;
`sha256sum` of the zip against the published value; battery > 50 %, charger in; note the TOS and LNX hashes
(`adb shell sha256sum /dev/block/platform/sdhci-tegra.3/by-name/{TOS,LNX}` or by mmcblk0pN).

Per recovery (official TWRP 3.4.0, Artem's TWRP, Artem's OrangeFox R12.0):

1. Boot it (RAM boot `fastboot boot` is enough; nothing needs flashing). Record: `getprop ro.product.device`,
   `ls -l /dev/block/by-name /dev/block/platform/*/by-name`, `cat /proc/mounts`, `df /tmp`,
   `ls -l /sbin/sh /system/bin/sh`, `busybox --list` / `toybox` output, `unzip` (which one), and
   `grep PARTNAME /sys/class/block/mmcblk0p2[29]/uevent`. Fill in the VERIFY cells above.
2. Refusal tests first (nothing must change; compare TOS/LNX/APP/UDA hashes after each):
   zip on internal storage (`/sdcard`) -> "on internal storage"; a zip with one corrupted byte (made with
   `release/test`'s method) -> "checksum mismatch"; with /data busy (`adb shell` with `cd /sdcard`) -> "busy".
3. Install from the microSD card. Watch the screen: version, partitions (LNX/APP/UDA with mmcblk0p22/26/29), TOS
   line, "N image parts OK", firmware line, "every part reads back correctly". Time it.
4. Before rebooting: `sha256sum` of LNX = `milux-lnx-<v>.img`; the first N MiB of UDA = `milux-uda-<v>.img`
   (`dd if=... bs=1M count=N | sha256sum`); TOS hash unchanged; `/tmp/milux-install.log` copied off. In
   OrangeFox: check that no post-install patching touched LNX (hash again after leaving the install screen).
   Decline "Install TWRP app".
5. Reboot -> System: U-Boot splash, MiLux boots; journal shows "Resize 'ext4' root filesystem" and `df /` the full
   UDA; firmware first boot installs the speaker/Bluetooth/camera files and restarts once; setup asks for the PIN;
   `/etc/machine-id` new, `ssh` off.
6. Way back: restore the backup from step 0 in the same recovery and boot Android once.
7. Sideload once (`adb sideload MiLux-…zip`) in one recovery that supports it.
8. Boot logo (on a tablet with the stock bootloader; the dev tablet already has it and must print "MiLux
   (already)"): before installing note `sha256sum /dev/block/mmcblk0p3 /dev/block/mmcblk0p4 /dev/block/mmcblk0boot0`
   and `cat /sys/block/mmcblk0boot0/force_ro`; after the install the screen shows "boot logo: MiLux (written and
   verified)", the two backups are on the card with the noted hashes, p3 is unchanged, force_ro is 1 again; power on
   shows the MiLux logo. Run once with `milux-keep-mi-logo` next to the zip (nothing changes). Prove the EBT
   fallback once on the dev tablet before the release (see the residual risk in [Boot logo](#boot-logo-rbl--boot0)).

## Open questions

1. **TOS (needs the user's decision).** MiLux needs the PSCI 0.2 TLK in TOS; a stock-MIUI tablet has the 2015 TLK,
   and the zip refuses it. Options: (a) the zip writes the tested TLK (design above; implementing it was stopped
   by the session's permission guard, so it waits for an explicit go-ahead from the user); (b) require Artem's
   LineageOS 18.1/19.1 to have been installed once, which writes his TLK (and brings the bootloaders to
   V9.2.4.0); (c) boot the secondaries through the stock TLK (workbench "later task"). Also: ship the dev
   tablet's TLK build or his later patched one (reboot-hang fix), and the licence check of the binary.
2. Which "Artem's TWRP" build the users have (3.1.1 PSCI-0.2 MTP, or a twrp-12.1 build), and whether the official
   TWRP 3.4.0 even boots on a PSCI-TOS tablet.
3. The RC image lacks `milux-repo`/`milux-pins` (no MiLux updates) and carries libdisplay-info 0.3 for mpv and
   wlroots0.20: add the two packages to `build-image.sh`'s `ADD` and rebuild mpv/wlroots against libdisplay-info 0.4.
4. `customize-rootfs.sh` could write `/etc/machine-id` as `uninitialized` (systemd's documented first-boot
   marker) instead of leaving it absent; both work.
5. 64 GB model: same GPT names? (The zip accepts a bigger UDA, but not other names.)
6. Should the zip also save a copy of LNX/TOS hashes or a mini-backup (e.g. LNX, 20 MiB) to the card before
   writing? Cheap insurance; currently the guide relies on the recovery backup.


## Update 2026-12-28 (evening): TOS is written; two recoveries checked

- **TOS write approved by the user** and implemented (installer step 4 + the last write): the tested 4 MiB PSCI 0.2 TLK
  (`a43f8267…`, the dev tablet's TOS; Reference: Artem Bambalov (arttttt), TosForPSCI-0.2) ships as
  `milux/payload/tos.img.gz` (manifest `tos-image RAW GZ FILE`). Kept when TOS already matches; written over any other
  NVIDIA TLK ("Welcome to TLK": stock MIUI's 2015 TLK or another PSCI build) after a verified backup
  (`milux-tos-backup-<hash>.bin`) next to the zip (the zip must be on the microSD/USB card); written **last**, after
  every other part read back correctly; read back after drop_caches, 3 attempts, then a loud "DO NOT REBOOT" with the
  restore command. A TOS without a TLK is an unknown state: refused, nothing written. Tests: `tos-stock` (installs,
  TOS = tested TLK, backup message, nothing else outside the targets changed) and `tos-notlk` (refused, unchanged).
  Redistribution terms of this TLK build: still **VERIFY** before 1.0.
- **Official TWRP 3.4.0-0** (dl.twrp.me/mocha, sha256 `d9c7d18e…`, matches the published value): BusyBox 1.22.1 with
  every tool the installer uses (sha256sum, unzip, gunzip/gzip, tar, blockdev, stat, getprop, e2fsck, resize2fs,
  losetup, make_ext4fs); `/sbin/sh -> /sbin/busybox`; fstab names boot/system/userdata/recovery/cache under
  `/dev/block/platform/sdhci-tegra.3/by-name`. Whether it boots on a PSCI-TOS tablet: still VERIFY on the device.
- **Artem's OrangeFox R12.0 Unofficial (mocha)**, the user's copy from Telegram (sha256 `91645ce7…`, 18 MB):
  LZMA ramdisk, cmdline `vpr_resize androidboot.selinux=permissive loglevel=4`; `sh` (mksh), toybox, toolbox, ziptool
  `unzip`, sha256sum, gzip/gunzip, tar, blockdev, stat, dd, e2fsck, resize2fs, getprop; no busybox (the zip's
  busybox covers anything missing). Matches the `fox-ok` test profile.
