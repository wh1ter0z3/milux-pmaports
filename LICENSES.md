# Licences

Our own code is GPL-3.0-or-later ([LICENSE](LICENSE), full text). Third-party code keeps its licence, headers and
author lines. Each own file says which applies in its `SPDX-License-Identifier` line.

| Component | Licence | Notes |
|---|---|---|
| `device/testing/device-xiaomi-mocha`: our scripts (mocha-power, mocha-powercap, mocha-charger, mocha-fm, mocha-fm-rds, mocha-top, mocha-btaddr, milux-autobrightness, the install scripts, the Sxmo profile and radio menu, `make-assets.py`) and configs | GPL-3.0-or-later | SPDX headers on the scripts |
| `device/testing/device-xiaomi-mocha`: `deviceinfo` and the APKBUILD skeleton | MIT | from postmarketOS; package `license="GPL-3.0-or-later AND MIT"` |
| `milux/mocha-radio` | GPL-3.0-or-later | |
| `milux/milux-video`: `gstnb12glconvert.c` | LGPL-2.1-or-later | its own header (kept) |
| `milux/milux-video`: `vplay`, `vbench.sh`, `Makefile` | GPL-3.0-or-later | package `license="LGPL-2.1-or-later AND GPL-3.0-or-later"` |
| `milux/milux-video/nb12-egltest.c` | MIT | its own header (kept; a test tool, not packaged) |
| `milux/milux-mocha` | GPL-3.0-or-later | meta-package |
| `image/` | GPL-3.0-or-later | SPDX headers |
| `device/testing/linux-postmarketos-grate` (APKBUILD, config, patches), `patches/kernel-series` | GPL-2.0-only | the Linux kernel |
| `temp/mesa`, `patches/mesa-wip` | MIT AND SGI-B-2.0 AND BSL-1.0 | Mesa; patches follow the files they change |
| `milux/gst-plugins-bad` | GPL-2.0-or-later LGPL-2.0-or-later | GStreamer |
| `patches/u-boot` | GPL-2.0+ | U-Boot |

## Open questions

1. **Charger theme and splash** (`charger-theme/`): `make-assets.py` builds the images from postmarketOS's pmos-spin
   logo and Tux (Larry Ewing's Linux logo, which asks for an acknowledgement), and `mocha-charge.script` extends the
   pmos-spin Plymouth script. They have no header; their licence and attribution are TBD.
2. **`gstnb12glconvert.c` and `nb12-egltest.c`** are our own code but already had LGPL-2.1-or-later and MIT headers;
   they were kept. Change them to GPL-3.0-or-later too? (LGPL is the usual choice for GStreamer elements.)
3. **Artwork** (charger theme images, and the boot logo pictures in `release/bootlogo/`: `logo-milux-128x120.png`,
   `fastboot-milux-506x656.png` and their raw pixels `bootlogo.bin.gz`, made from the same MiLux splash art): origin
   recorded above, licence TBD. `release/bootlogo/milux-bootlogo.c` and `release/recovery/bootlogo.sh` are
   GPL-3.0-or-later (SPDX headers).
