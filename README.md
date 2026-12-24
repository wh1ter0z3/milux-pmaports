# MiLux pmaports: Xiaomi Mi Pad 1 (mocha)

Package recipes for MiLux on the Xiaomi Mi Pad 1 (codename mocha, NVIDIA Tegra K1): the device package, the
mainline kernel with our patch series, our Mesa fork for the GK20A GPU on nouveau, the Mi Pad-only apps, the image
scripts and the hardware notes. The user interface is the MiLux shell (Sxmo on sway), which lives in its own,
device-independent repository, `milux-shell`.

**Installing MiLux on your tablet?** Read [docs/INSTALL.md](docs/INSTALL.md): backup, flashing, first start and
firmware. The rest of this page is for building the packages and images yourself.

> **Do not mix this repository with postmarketOS's own mocha packages.** The device package keeps the name
> `device-xiaomi-mocha`, because pmbootstrap derives it from the codename. It **replaces** postmarketOS upstream's
> package of the same name (and this `linux-postmarketos-grate` and `temp/mesa` replace theirs). Use the directories
> here instead of upstream's, never next to them: pmbootstrap would pick one of the two at random.

## Layout

| Path | Package / content |
|---|---|
| `device/testing/device-xiaomi-mocha/` | device package: deviceinfo, power and charger services, FM radio (`mocha-fm`), automatic brightness, ALSA UCM2 and PulseAudio profile, tuned profiles, charger theme, MiLux branding, the Sxmo device profile and the MiLux shell's `device.conf` |
| `device/testing/linux-postmarketos-grate/` | kernel: grate (libre-tegra) 7.3.1 at `eab1ff1e` + our series (r203) |
| `temp/mesa/` | Mesa 26.3.1 + our Tegra/nouveau fixes (r70) |
| `milux/milux-mocha/` | meta-package: device package, kernel, milux-shell and the MiLux apps |
| `milux/mocha-radio/` | FM radio app (BCM4354 FM through `mocha-fm`) |
| `milux/milux-video/` | hardware H.264 playback: the NB12 GStreamer GL converter and `vplay` |
| `milux/milux-venc/` | hardware H.264 encoding on MSENC (`/dev/tegra-msenc`), used by milux-camera for recording |
| `milux/gst-plugins-bad/` | gst-plugins-bad with the NB12 mapping in v4l2codecs |
| `patches/` | the workbench kernel series, parked Mesa patches, U-Boot patches (see `patches/README.md`) |
| `image/` | image build, flash, partition check and U-Boot build scripts |
| `docs/` | `HARDWARE.md` (hardware map), `FIRMWARE.md` (what you must extract from your own tablet) |

## What is in it

- **Kernel** (`linux-postmarketos-grate`): the grate commit `eab1ff1e` (7.3.1) plus our patches 0001-0213: GK20A on,
  USB device and OTG host mode, all four CPUs through the TLK, DFLL voltage step, EMC timings, thermal throttling
  (90 C trips, the GPU as a cooling device, TMP451 zone, hardware brown-out protection on the VDD_SYS droop
  comparator and the INA231 battery alert), audio (RT5671, TFA9890), the sensor hub, LP1 suspend, the VDE H.264
  decoder, MSENC, Tegra124 VI/CSI/ISP with the IMX179, OV5693 and AD5823 drivers, and more. It also enables
  nouveau (it needs `PCI=y`) and Tegra124 cpufreq.
- **Mesa** (`temp/mesa`): Alpine's Mesa 26.3.1 with our 18 patches (Tegra wrapper fixes, write-combined and
  GPU-private buffers on Tegra, compressed render targets on GK20A, dmabuf plane offsets). OpenCL (rusticl) is off:
  its bindgen output has 64-bit sizes when cross-compiled.
- **device-xiaomi-mocha**:
  - `deviceinfo_drm` (graphical UIs are hidden without it) and `deviceinfo_kernel_cmdline` (`mem=1612M`, below the VPR).
  - mocha-power: charger /CE and input limit, 80 % hold, INA231 droop alert at 3.4 V, GPU minimum 252 MHz,
    low-battery guard.
  - mocha-powercap: CPU/GPU ceilings per power profile (Power saver 1.02 GHz / 396 MHz, Balanced 1.73 GHz / 612 MHz,
    Performance 2.12 GHz / 852 MHz); reactive capping when the battery sags below 3.42 V; CPU heat cap; live
    battery internal resistance in `/run/mocha-battery-health`.
  - Off-mode charging screen (mocha-charger), no auto-suspend, Wi-Fi power saving off, watchdog.
  - tuned `balanced`, `throughput-performance` and `powersave` profiles with `ondemand` (`schedutil` kept the CPU and
    EMC at their top clocks, and the stock performance profile pinned the CPU at its top clock).
  - `/etc/milux-shell/device.conf` for the MiLux shell: lcd-backlight, DSI-1, scale 2, the maXTouch navigation keys,
    bq27520g4-0 and bq24190-charger, the INA231 meter, no modem, mocha-fm, the cameras.

## Build

The packages are built with pmbootstrap (3.13 or newer) against a pmaports checkout. The workbench built them on
the Nura pmaports at commit `6f09f17b585752ea23c602102df662f5067c0d18`; postmarketOS pmaports edge should work too.

1. Copy `device/`, `temp/` and `milux/` of this repository over the pmaports checkout (replacing the upstream
   directories of the same names), and the `ui/` and `apps/*` directories of `milux-shell` into it as well (for
   example under `temp/`).
2. Two aports list patches that are not ours and are not in this repository; copy them from Alpine's aports next
   to the APKBUILD before building:
   - `temp/mesa`: `23575.patch` and `riscv64-tls.patch` from Alpine's `main/mesa`;
   - `milux/gst-plugins-bad`: `0001-jifmux-Make-copies-of-parsed-image-buffer-parts.patch` and `test-skip.patch`
     from Alpine's `community/gst-plugins-bad`.
   Their sha512sums are in the APKBUILDs; `abuild verify` tells you if your copy differs.
3. Build:

       pmbootstrap init    # device xiaomi-mocha, UI sxmo-de-sway, systemd
       pmbootstrap build linux-postmarketos-grate mesa device-xiaomi-mocha --arch armv7
       pmbootstrap build milux-shell milux-home milux-lock milux-settings milux-videos milux-camera wvkbd \
           mocha-radio milux-video milux-venc gst-plugins-bad milux-mocha --arch armv7

4. Image: `image/build-image.sh` (read its header: it needs `APORTS`; without a `PASSFILE` the image has no known
   PIN and the first-run setup asks the owner to choose one). It installs `milux-mocha`, runs
   `image/customize-rootfs.sh` (MiLux shell setup for the user, tinydm autologin until a PIN is set, the security
   defaults: SSH off and key-only, firewall, USB networking off, no passwordless sudo; the first-boot import of
   the firmware `flash.sh` adds; optionally the firmware you extracted, see `docs/FIRMWARE.md`), then writes sparse
   images. `image/finish-image.sh` checks and expands them on your computer.

U-Boot: `image/build-uboot.sh` builds plain upstream U-Boot v2026.07 `mocha_defconfig` in the documented chainload
configuration with `patches/u-boot` and a few Kconfig switches, packed as an Android boot image for the stock
bootloader to chainload from LNX. It boots `/extlinux/extlinux.conf` from APP (the boot partition) and falls back
to USB fastboot.

## Flash (stock fastboot)

`image/flash.sh` writes:

| fastboot partition | image |
|---|---|
| `boot` (LNX) | U-Boot |
| `system` (APP) | the boot partition |
| `userdata` (UDA) | the root partition |

The root filesystem is sized for the 16 GB model; on the 64 GB model grow it once after the first boot: `sudo resize2fs /dev/mmcblk0p29`. USB networking is off in
the image; Settings → Developer options → USB networking turns it on (postmarketOS's usual 172.16.42.1, DHCP for the
host from unudhcpd).

Before flashing, take a full backup of every eMMC partition of your own tablet (from TWRP). `image/check-partitions.sh`
compares the tablet against that backup and can restore partitions that differ.

`image/trim.sh` is from the Phosh era: it drops phone apps, printing and GNOME helpers that a Wi-Fi-only tablet
does not need. It is not needed with the MiLux shell.

## Firmware

This repository ships no firmware and no proprietary blobs. The open firmware comes from Alpine/postmarketOS
packages (`linux-firmware-brcm`, `linux-firmware-nvidia`, `firmware-xiaomi-mocha-brcm`). The rest (Bluetooth
patchram, speaker amplifier DSP files, sensor hub application, camera ISP settings) must be extracted from your own
tablet: see `docs/FIRMWARE.md`; `sudo milux-firmware-import <your system backup>` on the tablet installs the speaker and
Bluetooth files. Without them the tablet still boots and runs; the affected parts fall back
(Bluetooth on ROM firmware, speakers in DSP bypass) or stay off (auto-rotate, front camera ISP).

## Known gaps

- `milux-autobrightness` (device package) is a Python daemon that runs for the whole session; the MiLux shell's
  design rules want no Python daemons in always-running parts. It should become C or a shell loop.

## Licence

Our own code (device package scripts and configs, mocha-radio, milux-venc, the image scripts, vplay) is **GPL-3.0-or-later**,
see [LICENSE](LICENSE) and the SPDX header in each file. Third-party code keeps its licence: the kernel and its
patches GPL-2.0-only, Mesa and its patches MIT (Mesa's own terms), gst-plugins-bad GPL/LGPL, the NB12 GStreamer
element LGPL-2.1-or-later (its header), U-Boot patches GPL-2.0+, and the postmarketOS parts of the device package MIT.
[LICENSES.md](LICENSES.md) has the details and what is still open.

## Contact

Matrix: `@psigod:tchncs.de`
