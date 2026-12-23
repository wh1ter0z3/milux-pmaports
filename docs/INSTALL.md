# Installing MiLux on the Xiaomi Mi Pad 1

MiLux replaces Android on the **Xiaomi Mi Pad 1** (A0101, `mocha`, NVIDIA Tegra K1, 2 GB RAM). It is a postmarketOS
(Alpine Linux) system with mainline Linux 7.3, a touch shell on Sxmo/sway and its own small apps.

**This is a beta.** It erases Android and everything on the tablet. Take the backup in step 1 and keep it: it is
also where the speaker and sensor firmware comes from (step 5).

## What works

Display and GPU (OpenGL ES 3 on nouveau), touchscreen and keys, Wi-Fi, Bluetooth (also audio), speakers, headphones,
microphones, FM radio (headphone cable as antenna, recording too), both cameras (photos and 720p30 video with
hardware H.264 encoding), hardware H.264/MPEG-2 video decoding (up to 4K), auto-rotate, light sensor, battery and
charging (also with the tablet off), suspend and deep sleep, USB networking and USB host (OTG), EasyEye night light.

Known issues: occasional random restart; Wi-Fi drops now and then; camera image quality is still being tuned
(focus, sharpness, colours); the display can stay dark after toggling it with the Sxmo power-button menu (use the
power key); H.264 videos with custom scaling matrices are decoded in software. Details: [HARDWARE.md](HARDWARE.md).

## You need

- The Mi Pad 1 with its stock bootloader (any MIUI version), charged above 50 %.
- A computer with `fastboot` and `adb` (Android platform tools) and a USB cable.
- The release files: `u-boot-mocha-upstream.img`, `milux-boot-<date>.simg`, `milux-root-<date>.simg`,
  `SHA256SUMS`, and [`flash.sh`](../image/flash.sh).

## 1. Back up the tablet

Boot TWRP for the Mi Pad 1 **from RAM** (`fastboot boot twrp.img`, don't flash it) and make a full backup of every
partition, at least **System**. Copy the backup to your computer. You need the System backup in step 5, and the
whole backup if you ever want Android back.

## 2. Check the download

```sh
sha256sum -c SHA256SUMS
```

## 3. Flash

Hold **Volume Down + Power** with the tablet off until the fastboot screen shows, connect USB, then:

```sh
./flash.sh /path/to/the/release/files
```

It shows what it will write (U-Boot to `boot`, MiLux to `system` and `userdata`) and asks you to type `yes`.
Nothing else on the tablet is touched; the stock bootloader stays as it is.

## 4. First start

The first boot takes about a minute (Mi logo, MiLux logo, a short vibration, then text, then the desktop). The
**setup** opens by itself: Wi-Fi, your PIN, light or dark look and a wallpaper; every step can be skipped.

- The starting PIN is **147147**. Change it in the setup (step "PIN") or later in Settings → PIN & encryption.
- 64 GB model: grow the root filesystem once: `sudo resize2fs /dev/mmcblk0p29` (in the Console/Foot terminal).

## 5. Firmware from your own backup

MiLux can't ship Xiaomi's firmware. Without it the speakers run without their tuning (quieter, flatter), Bluetooth
uses the chip's built-in firmware and there are no motion sensors (no auto-rotate). Copy the System part of your
backup (TWRP: `system.ext4.win`, or a `system.img`) to the tablet, then run in a terminal:

```sh
sudo milux-firmware-import ~/system.ext4.win
```

and reboot. [FIRMWARE.md](FIRMWARE.md) lists the files and what each is for.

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
