# Installing MiLux on the Xiaomi Mi Pad 1

MiLux replaces Android on the **Xiaomi Mi Pad 1** (A0101, `mocha`, NVIDIA Tegra K1, 2 GB RAM). It is a postmarketOS
(Alpine Linux) system with mainline Linux 7.3, a touch shell on Sxmo/sway and its own small apps.

**This is a beta.** It erases Android and everything on the tablet. Take the backup in step 1 and keep it: it is
also where the speaker and sensor firmware comes from (step 5).

## What works

Display and GPU (OpenGL ES 3 on nouveau), touchscreen and keys, Wi-Fi, Bluetooth (also audio), speakers, headphones,
microphones, FM radio (headphone cable as antenna, recording too), both cameras (photos up to the full 8 MP / 5 MP,
video in HD 720p or FHD 1080p at up to 30 fps with hardware H.264 encoding), hardware H.264/MPEG-2 video decoding up
to 3840x2160 for mpv, ffmpeg, GStreamer apps and Smedio (VA-API), auto-rotate, light sensor, battery and charging
(also with the tablet off), suspend and deep sleep, USB networking and USB host (OTG), EasyEye night light.

Known issues: occasional random restart; Wi-Fi drops now and then; the front camera can tear or streak at the top of
the picture when something moves fast; camera image quality is still being tuned (focus, sharpness, colours; rear
corners a little pink under warm light); the display can stay dark after toggling it with the Sxmo power-button menu
(use the power key); H.264 videos with custom scaling matrices are decoded in software, 4096-wide (DCI 4K) videos not
at all; Firefox decodes video in software unless started with `MOZ_DISABLE_RDD_SANDBOX=1` (that runs its media
decoders unsandboxed). Details: [HARDWARE.md](HARDWARE.md).

## You need

- The Mi Pad 1 with its stock bootloader and **Android (MIUI) still installed**: the speaker, Bluetooth and
  camera files are copied from it. Charged above 50 %.
- A TWRP recovery image for the Mi Pad 1 (booted from RAM only, never flashed).
- A computer with `fastboot` and `adb` (Android platform tools) and a USB cable.
- The release files: `u-boot-mocha-upstream.img`, `milux-boot-<date>.simg`, `milux-root-<date>.simg`,
  `SHA256SUMS`, and [`flash.sh`](../image/flash.sh).

## 1. Back up the tablet

Get a TWRP image for the Mi Pad 1 (`flash.sh` needs it in step 3), boot it **from RAM** (`fastboot boot twrp.img`,
don't flash it) and make a full backup of every partition. Copy the backup to your computer: you need it if you ever
want Android back.

## 2. Check the download

```sh
sha256sum -c SHA256SUMS
```

## 3. Flash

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
computer. If the files weren't installed, see section 5 (or `./flash.sh --import ./mocha-stock-firmware` over SSH,
once Remote access is on and your computer's key is added, see below).

## 4. First start

The first boot takes about a minute (Mi logo, MiLux logo, a short vibration, then text, then the desktop; with the
firmware from step 3 it restarts once first). The **setup** opens by itself: Wi-Fi, your PIN, light or dark look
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

## 5. Firmware (if flash.sh didn't install it)

MiLux can't ship Xiaomi's firmware; `flash.sh` installs your tablet's own copy (step 3). Without it the speakers
stay **silent** (the amplifiers only play through their DSP), Bluetooth uses the chip's built-in firmware and the
cameras have no colour calibration. To install it by hand from a TWRP backup instead, copy the System part of the
backup (`system.ext4.win`, or a `system.img`) to the tablet and run, then reboot:

```sh
sudo milux-firmware-import ~/system.ext4.win
```

It installs the speaker and Bluetooth firmware and runs `milux-isp-extract`: the open baseline `isp-ov5693.bin`
(**the cameras show black and white** in this beta until its colour table is calibrated) plus your unit's
`isp-imx179.cal` / `isp-ov5693.cal` colour calibration from `libnvodm_imager.so`. [FIRMWARE.md](FIRMWARE.md) lists
the files and what each is for.

## Using it

- Swipe down from the top edge: quick settings (Wi-Fi, Bluetooth, brightness, volume, EasyEye night light: tap to
  switch, hold for warmer).
- The keys under the screen are Back, Home and Recents.
- Plugging in the charger with the tablet off starts a charger mode (it charges without starting the desktop; hold
  the power key to start).
- Updates: `sudo apk upgrade` updates the Alpine/postmarketOS packages. The packages MiLux patches (kernel, Mesa,
  GStreamer's bad plug-ins, the keyboard, the device package) are pinned and only change with a MiLux update; if
  `apk upgrade` stops because of a pinned package, wait for the next MiLux release instead of forcing it.

## Going back to Android

Flash your TWRP backup back (boot TWRP from RAM, restore all partitions), or flash a stock MIUI fastboot ROM.

## Help

Matrix: `@psigod:tchncs.de`. Source: [milux-kernel](https://github.com/wh1ter0z3/milux-kernel),
[milux-pmaports](https://github.com/wh1ter0z3/milux-pmaports), [milux-shell](https://github.com/wh1ter0z3/milux-shell),
[milux-mesa](https://github.com/wh1ter0z3/milux-mesa).
