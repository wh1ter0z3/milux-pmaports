# Installing MiLux on the Xiaomi Mi Pad 1

MiLux replaces Android on the **Xiaomi Mi Pad 1** (A0101, `mocha`, NVIDIA Tegra K1, 2 GB RAM). It is a postmarketOS
(Alpine Linux) system with mainline Linux 7.3, a touch shell on Sxmo/sway and its own small apps.

**This is a release candidate**, tested on one tablet. It erases Android and everything on the tablet. Take the backup first and keep it: you need it to go
back to Android, and it is a second source for the speaker and sensor firmware ([Firmware](#firmware-if-the-installer-didnt-add-it)).

## What works

Display and GPU (OpenGL ES 3 on nouveau), touchscreen and keys, Wi-Fi, Bluetooth (also audio), speakers, headphones,
microphones, FM radio (headphone cable as antenna, recording too), both cameras (photos up to the full 8 MP / 5 MP,
video in HD 720p or FHD 1080p at up to 30 fps with hardware H.264 encoding), hardware H.264/MPEG-2 video decoding up
to 3840x2160 for mpv, ffmpeg, GStreamer apps and Smedio (VA-API), auto-rotate, light sensor, battery and charging
(also with the tablet off), suspend and deep sleep, USB networking and USB host (OTG), EasyEye night light.

Known issues: occasional random restart; Wi-Fi drops now and then; the front camera can tear or streak at the top of
the picture when something moves fast; camera image quality is still being tuned (focus, sharpness, colours; rear
corners a little pink under warm light); the display can stay dark after toggling it with the Sxmo power-button menu
(use the power key); after powering off with the charger connected, re-plugging it does not show the charging screen
(start it with the power key); the screen blinks once when Linux takes over the display; H.264 videos with custom scaling matrices are decoded in software, 4096-wide (DCI 4K) videos not
at all; Firefox decodes video in software unless started with `MOZ_DISABLE_RDD_SANDBOX=1` (that runs its media
decoders unsandboxed). Details: [HARDWARE.md](HARDWARE.md).

## Install with the recovery zip

The release is one file, `MiLux-<version>-mocha-recovery.zip`, installed once from the recovery like a custom ROM.
It works in MiLux Recovery, the official TWRP 3.4.0, Artem's TWRP and Artem's OrangeFox R12.

### Before you start: LineageOS 19.1 first

**Install LineageOS 19.1 by Artem (Artemka2008 on XDA) first, then MiLux.** MiLux was developed on a tablet set up
that way, and it needs two things that LineageOS 19.1's installer gives the tablet:

- **The MIUI V9.2.4.0 bootloader.** MiLux does not start on older bootloaders (the tablet stops after the Mi logo).
  LineageOS's installer brings the bootloader and nvtboot to V9.2.4.0. The MiLux installer checks this and stops
  with "Nothing was written" on any other version. Don't flash bootloader files separately.
- **The merged system partition.** Stock MIUI splits the system space in two (`system` and `system1`); LineageOS
  19.1 needs them merged into one large partition, and so does MiLux. The installer checks the partition table and
  refuses any other layout. Merge it as Artem's LineageOS guide describes, then install LineageOS.

Coming straight from stock MIUI: merging the partitions empties the system partition, so MIUI's firmware files are
gone and the installer has nothing to copy. Take a TWRP backup of MIUI's System **before merging** and keep it: it is
the source for the firmware if the installer finds none ([Firmware](#firmware-if-the-installer-didnt-add-it)). From
LineageOS, the installer copies the files from its system partition when they are there (it looks under `etc/firmware`
and `vendor`) and lists what it found.

### You need

- The Mi Pad 1 with **LineageOS 19.1 installed** (see above). The installer copies the tablet's own speaker,
  Bluetooth and camera files from its system partition. Charged above 50 % (or 25 % with the charger in).
- One of the recoveries above, flashed or booted from RAM (`fastboot boot twrp.img`).
- The zip on a **microSD card or USB stick**, or sent with **`adb sideload`** from a computer. Internal storage is
  refused: the install erases it. On a card the installer also saves backups next to the zip (the old trusted OS,
  the bootloader before the boot logo change); with `adb sideload` there is no place for them, so the boot logo
  stays Mi, and a trusted OS that has to be replaced is replaced without a backup.

### Steps

1. **Back up.** In the recovery, Backup every partition it offers to the card, and copy the backup to a computer.
   You need it to go back to Android.
2. **Check the download** on the computer: `sha256sum -c MiLux-<version>-mocha-recovery.zip.sha256`. Copy the zip
   to the card.
3. **Install** → choose the zip → swipe. It checks the device, the partition table, the bootloader and nvtboot
   (V9.2.4.0), the trusted OS, the battery and every checksum first; if anything fails it stops with "Nothing was written". Then it writes MiLux
   (`LNX` = U-Boot, `APP` = `/boot`, `UDA` = the system), reads every part back, and adds your firmware.
   - If the tablet has another NVIDIA trusted OS (TOS), such as stock MIUI's, than the PSCI 0.2 TLK that MiLux
     needs, the installer replaces it; a TOS partition without an NVIDIA TLK is refused
     (Reference: Artem Bambalov (arttttt), TosForPSCI-0.2). On a card the old one goes next to the zip as
     `milux-tos-backup-<hash>.bin`.
   - Last, on the stock V9.2.4.0 bootloader and with the zip on a card, it puts the **MiLux penguin** into the
     bootloader in place of the Mi logo (one of the two bootloader copies; the other stays stock as a fallback).
     Backups go next to the zip:
     `milux-rbl-backup-<hash>.img` and `milux-boot0-backup-<hash>.img`. **Keep all backup files.** To keep the Mi
     logo, put an empty file named `milux-keep-mi-logo` next to the zip before installing.
4. **Before you reboot:** decline "Install TWRP app"; in OrangeFox leave the dm-verity / forced-encryption
   options off (they would patch U-Boot). The recovery may say "no OS installed" afterwards: that is expected,
   it can't read MiLux's filesystem. Never use Format Data or Factory reset in the recovery from now on: that
   erases MiLux.
5. Reboot → System. Continue with [First start](#first-start).

The installer's log, `milux-install.log`, is saved next to the zip when it is on a card or stick, as
`/boot/milux-install.log` once MiLux is written, and as `/tmp/milux-install.log` in recovery until you reboot. Details of every check and write:
[RECOVERY-ZIP.md](RECOVERY-ZIP.md).

## Developer route: fastboot and flash.sh

Instead of the zip, the separate image files can be flashed from a computer.

### You need

- The Mi Pad 1 with its stock bootloader and **Android (MIUI) still installed**: the speaker, Bluetooth and
  camera files are copied from it. Charged above 50 %.
- A TWRP recovery image for the Mi Pad 1 (booted from RAM only, never flashed).
- A computer with `fastboot` and `adb` (Android platform tools) and a USB cable.
- The release files: `u-boot-mocha-upstream.img`, `milux-boot-<date>.simg`, `milux-root-<date>.simg`,
  `SHA256SUMS`, and [`flash.sh`](../image/flash.sh).

### Back up the tablet

Get a TWRP image for the Mi Pad 1 (`flash.sh` needs it below), boot it **from RAM** (`fastboot boot twrp.img`,
don't flash it) and make a full backup of every partition. Copy the backup to your computer: you need it if you ever
want Android back.

### Check the download

```sh
sha256sum -c SHA256SUMS
```

### Flash

Hold **Volume Down + Power** with the tablet off until the fastboot screen shows, connect USB, then:

```sh
./flash.sh -t /path/to/twrp.img /path/to/the/release/files
```

1. It boots TWRP **from RAM** (nothing is written) and copies the tablet's own speaker, Bluetooth and camera files
   from Android's system partition to `./mocha-stock-firmware` on your computer. Keep that folder. If the files
   aren't there (Android already gone), it stops before writing anything.
2. It shows what it will write (U-Boot to `boot`, MiLux to `system` and `userdata`) and asks you to type `yes`.
   Nothing else on the tablet is touched; the stock bootloader stays as it is.
3. It puts a copy of those files on the MiLux boot partition before writing it. MiLux's first boot installs them
   (`milux-firmware-import`), deletes the copy and restarts once by itself. No cable, network or password needed.

It needs `debugfs` (e2fsprogs) and `simg2img`/`img2simg` (android-sdk-libsparse-utils or android-tools) on your
computer. If the files weren't installed, see *Firmware* below (or `./flash.sh --import ./mocha-stock-firmware` over SSH,
once Remote access is on and your computer's key is added, see below).

## First start

At power-on the tablet shows the bootloader's logo (the MiLux penguin, or the Mi logo if you kept it), then the MiLux
penguin until the desktop appears, without any text; a normal boot takes about 11 seconds. After the `flash.sh` route,
the first boot installs the firmware and then restarts once by itself. The **setup** opens by itself: Wi-Fi, your PIN, light or dark look
and a wallpaper.

- **There is no default PIN.** The setup asks you to choose one (4 to 8 digits) before it goes on; until then the
  tablet logs you in by itself, without a lock screen. The PIN unlocks the lock screen and is your password for
  `sudo`. If you close the setup early, it opens again at the next start; Settings → Security & lock screen →
  Choose your PIN does the same.
- **SSH is off.** Turn it on in Settings → Remote access (only after the PIN is set). It accepts keys only, no
  passwords: add your computer's public key there (copy the line of `~/.ssh/id_ed25519.pub` to the tablet's
  clipboard and tap *Add a key from the clipboard*), or tap *Allow password login for 10 minutes* and run
  `ssh-copy-id user@<address>` from your computer (the PIN is the password). The firewall opens port 22 only while
  the SSH server runs.
- **USB networking is off.** Developers turn it on in Settings → Developer options (tap About → Version seven
  times first) → USB networking; the tablet is then at 172.16.42.1 over the cable.
- 64 GB model: grow the root filesystem once: `sudo resize2fs /dev/mmcblk0p29` (in the Console/Foot terminal).

## Firmware (if the installer didn't add it)

MiLux can't ship Xiaomi's firmware; the zip installer and `flash.sh` add your tablet's own copy from Android's system
partition (and keep it when you reinstall MiLux). Without it the speakers stay **silent** (the amplifiers only play
through their DSP), Bluetooth uses the chip's built-in firmware, the cameras have no colour calibration, and without
the sensor hub image the accelerometer, gyroscope and compass are off (no auto-rotate; the hub is held in reset so it
cannot disturb the backlight and speakers on the same bus). The installer says which files it found; if it found
none (for example when the system partition is empty or LineageOS did not include them), add them by hand. To install it by hand from a TWRP backup instead, copy the System part of the
backup (`system.ext4.win`, or a `system.img`) to the tablet and run, then reboot:

```sh
sudo milux-firmware-import ~/system.ext4.win
```

It installs the speaker and Bluetooth firmware and runs `milux-isp-extract`: the open baseline `isp-ov5693.bin`
(**the cameras show black and white** in this release until its colour table is calibrated) plus your unit's
`isp-imx179.cal` / `isp-ov5693.cal` colour calibration from `libnvodm_imager.so`. [FIRMWARE.md](FIRMWARE.md) lists
the files and what each is for.

## Using it

- Swipe down from the top edge: quick settings (Wi-Fi, Bluetooth, brightness, volume, EasyEye night light: tap to
  switch, hold for warmer).
- The keys under the screen are Back, Home and Recents.
- Plugging in the charger with the tablet off shows the charging screen (a ring with the charge level; it charges
  without starting the desktop). Hold the power key to start MiLux.
- Updates: `sudo apk upgrade` updates the Alpine/postmarketOS packages. The packages MiLux patches (kernel, Mesa,
  GStreamer's bad plug-ins, the keyboard, the device package) are pinned and only change with a MiLux update; if
  `apk upgrade` stops because of a pinned package, wait for the next MiLux release instead of forcing it.

## Going back to Android

Restore your recovery backup (all partitions), or flash a stock MIUI fastboot ROM. The recovery backup does not
include the trusted OS or the bootloader: if the installer replaced them, put them back from the recovery's
terminal with the backup files from the card (exact commands: [RECOVERY-ZIP.md](RECOVERY-ZIP.md#boot-logo-rbl--boot0);
the trusted OS: `dd if=milux-tos-backup-<hash>.bin of=/dev/block/mmcblk0p6`).

## Help

Matrix: `@psigod:tchncs.de`. Source: [milux-kernel](https://github.com/wh1ter0z3/milux-kernel),
[milux-pmaports](https://github.com/wh1ter0z3/milux-pmaports), [milux-shell](https://github.com/wh1ter0z3/milux-shell),
[milux-mesa](https://github.com/wh1ter0z3/milux-mesa).
