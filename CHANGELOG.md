# Changelog

Dates are UTC.

## 2026-12-22: first version as its own repository

Split from the MiLux workbench.

- Licence: our own code is GPL-3.0-or-later (`LICENSE`, SPDX headers); device-xiaomi-mocha r94 is
  `GPL-3.0-or-later AND MIT`, mocha-radio r6 GPL-3.0-or-later, milux-video r3 `LGPL-2.1-or-later AND GPL-3.0-or-later`.
- milux-mocha r1 also pulls in milux-camera.
- Third-party author email addresses kept as in the upstream sources.

- device-xiaomi-mocha r93: installs `/etc/milux-shell/device.conf` for the MiLux shell, the Sxmo device profile,
  the FM radio menu (now the newer one with next/previous station), GeoClue switches for the absent modem and
  GPS, and a drop-in ordering milux-backlight-floor after the lp8556's restored brightness. The Bluetooth patchram
  is no longer shipped (see `docs/FIRMWARE.md`).
- linux-postmarketos-grate r190 and mesa r70, copied from the build host. Patch headers now read
  `From: psigod <@psigod:tchncs.de>`; sha512sums recomputed.
- New meta-package milux-mocha.
- mocha-radio, milux-video and gst-plugins-bad (NB12) moved here from the workbench apps.
- Image scripts work on any build host; `image/build-uboot.sh` is the recipe for the U-Boot image.
