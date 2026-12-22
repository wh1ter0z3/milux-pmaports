# Patches outside the aports

The aports in `device/` and `temp/` carry the patches that are built. This directory keeps the other patch sets of
the workbench.

- `kernel-series/`: the workbench's kernel series as it was tracked there. **The kernel aport
  (`device/testing/linux-postmarketos-grate/`, 197 patches, r190) is the authoritative set.** 121 patches here are
  byte-identical to the aport's apart from the `From:` line, which both now carry the same way. The rest:
  - in this series only, not built: `0132` (camera I2C bus and front power), `0133` and `0135` (OV5693 AF supply and
    front VCM rail), `0152` (camera ISP test DT) and `dsi-dpms-0001` (MIPI CAL_DONE wait; the aport's `0090` covers the same change);
  - different from the aport's copy: `0013`, `0014`, `0134`, `0202` (the aport has the newer version);
  - the aport has 72 patches this series lacks (audio, sensor hub, suspend, VDE, MSENC, VI/ISP, cameras, ...).
- `mesa-wip/`: Mesa patches parked because they break or are not needed yet; `README.md` says why. The shipped Mesa
  patches are in `temp/mesa/` (the workbench's `mesa-patches/` were identical to them).
- `u-boot/`: patches on upstream U-Boot v2026.07 for the chainloaded Mi Pad build (`image/build-uboot.sh`).
