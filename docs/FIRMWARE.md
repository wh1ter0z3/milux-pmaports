# Firmware you extract from your own Mi Pad 1

MiLux ships no proprietary firmware. Everything below comes from the stock MIUI system of **your own** tablet; copy
it only to that tablet and never publish an image that contains it. Without these files the tablet still runs; the
last column says what you lose.

Get the stock files from a dump of your own system partition (for example a TWRP backup or a fastboot `system.img`
of the ROM your unit shipped with): `simg2img system.img system.raw`, then
`debugfs -R "rdump /etc /vendor /lib/hw <outdir>" system.raw` copies the directories out without mounting.
**The easy way:** copy your backup to the tablet and run `sudo milux-firmware-import <backup>`, where `<backup>` is
the stock system as a folder, an ext4 image (`system.raw`, `APP.img`) or a TWRP archive (`system.ext4.win`). It
installs the speaker and Bluetooth files below under the right names, the sensor hub image when the backup has one
under a sensor hub name, and runs `milux-isp-extract` to install the camera ISP configuration (`isp-ov5693.bin`
open baseline + per-sensor `isp-imx179.cal` and `isp-ov5693.cal` CCM calibration from `vendor/lib/libnvodm_imager.so`);
then reboot. Nothing leaves the tablet.

Data that lives on the tablet itself (factory calibration, the Bluetooth address) is read on the tablet at runtime
and needs no extraction.

| Installed as | What it is | Where it comes from | Without it |
|---|---|---|---|
| `/usr/lib/firmware/brcm/BCM4354.xiaomi,mocha.hcd` | BCM4354 Bluetooth patchram (the name btbcm asks for on this board) | the workbench used the patchram LineageOS ships for the Mi Pad (BCM4354_003.001.012.0387, also in the libre-tegra firmware collection); the stock system has the board-tuned original, `/system/etc/firmware/BCM4350C0.hcd` | Bluetooth runs on the chip's ROM firmware |
| `/usr/lib/firmware/tfa9890/tfa9890_{left,right}*` and `tfa9890.config` | NXP TFA9890 speaker amplifier DSP patch, config, speaker files, presets and EQ | the stock TFA9890 files in your system dump (search it for `tfa9890`); the factory calibration is read from the tablet at runtime | the amplifiers run in DSP bypass |
| `/usr/lib/firmware/xiaomi/mocha-sensorhub.bin` | the STM32 sensor hub application (accelerometer, gyroscope, magnetometer) | the stock sensor hub firmware in your system dump | no motion sensors, no auto-rotate |
| `/usr/lib/firmware/nvidia/tegra124/isp-ov5693.bin` | Tegra124 ISP configuration container (both cameras) | generated locally by `milux-isp-extract` (run automatically by `milux-firmware-import`): clean open baseline with BT.601 matrices, linear tone LUT, identity CCM and flat LSC (monochrome until chroma LUT `0x903` is calibrated or replaced with a tuned file) | cameras fail `STREAMON` (`-ENOENT`) |
| `/usr/lib/firmware/nvidia/tegra124/isp-imx179.cal`, `isp-ov5693.cal` | per-sensor CCM calibration sidecars | parsed locally by `milux-isp-extract` from `/system/vendor/lib/libnvodm_imager.so` in your own backup | default identity colour matrix |

`image/customize-rootfs.sh` installs the files it finds in an `INPUTS` directory laid out as `tfa9890/*`,
`xiaomi/mocha-sensorhub.bin`, `camera-isp/isp-ov5693.bin` and `brcm/BCM4354.xiaomi,mocha.hcd`
(`INPUTS=/path image/build-image.sh`). On a running system copy them to the paths in the first column and reboot.

Not shipped and not needed: TOS/TLK and bootloader images (the stock bootloader and trusted OS stay on the tablet;
MiLux chainloads U-Boot from LNX, built with `image/build-uboot.sh`), and any other stock binaries.
