# MiLux OrangeFox for the Xiaomi Mi Pad 1 (mocha)

OrangeFox Recovery (`fox_12.1`) on the MiLux mainline kernel, the recovery the MiLux installer zip uses: it sees
the eMMC boot partitions (the boot logo step), reads MiLux's ext4 root and needs the PSCI 0.2 trusted OS the
kernel needs. **Work in progress: not yet booted on a tablet.**

Reference: Artem Bambalov (arttttt), OrangeFox R12.0 for mocha (boot image layout and addresses, recovery
fstab, USB gadget). Layout of this tree: the Galaxy Tab S3 OrangeFox tree of the gts3lwifi-mainline project.

- `BoardConfig.mk`, `twrp_mocha.mk`, `AndroidProducts.mk`, `vendorsetup.sh`: the device tree
  (`device/xiaomi/mocha` in the fox_12.1 checkout).
- `recovery.fstab`, `recovery/root/`: mainline paths (eMMC `700b0600.mmc`, card `700b0400.mmc`, USB
  `ci_hdrc.0`), adb and MTP over FunctionFS.
- `../kernel/recovery.config`: added to the MiLux kernel config (binderfs, SELinux, the USB gadget and
  filesystems built in, LZMA initramfs).
- `repack.py`: the image as the stock bootloader reads SOS (boot image v0 with a separate device tree section;
  AOSP mkbootimg can't make it).
- `build.sh`: on the build host, after the kernel.

Start it without flashing: `fastboot -s <serial> boot OrangeFox-MiLux-mocha-*.img`.
