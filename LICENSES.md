# Licences

Every package keeps the licence it had; nothing was relicensed. Unclear cases are listed as questions instead of
guessed.

## Known

| Component | Licence | Source of the information |
|---|---|---|
| `device/testing/linux-postmarketos-grate` (APKBUILD, config, patches) | GPL-2.0-only | `license=` (the Linux kernel); a few patched files keep their own compatible SPDX lines |
| `temp/mesa` | MIT AND SGI-B-2.0 AND BSL-1.0 | `license=` (Mesa); our patches follow the files they change |
| `milux/gst-plugins-bad` | GPL-2.0-or-later LGPL-2.0-or-later | `license=` (GStreamer) |
| `milux/milux-video` | LGPL-2.1-or-later | `license=`, SPDX line in `gstnb12glconvert.c` |
| `milux/milux-video/nb12-egltest.c` | MIT | SPDX line (a test tool, not packaged) |
| `milux/mocha-radio` | MIT | `license=` |
| `device/testing/device-xiaomi-mocha` | MIT | `license=` (postmarketOS device package convention) |
| `patches/kernel-series`, `patches/mesa-wip` | as the kernel / Mesa above | |
| `patches/u-boot` | GPL-2.0+ (U-Boot) | the files they change |

## Open questions

1. **device-xiaomi-mocha** says MIT for the whole package, but it contains our own scripts and configs (mocha-power,
   mocha-powercap, mocha-charger, mocha-fm, milux-autobrightness, the UCM2 profile, ...) without licence headers.
   Is MIT meant for all of them?
2. **Charger theme and splash** (`charger-theme/`): `make-assets.py` builds them from postmarketOS's pmos-spin logo
   and Tux (Larry Ewing's Linux logo, which asks for an acknowledgement in its documentation). Which licence and
   attribution should the README carry?
3. **`milux/milux-video/vplay`, `vbench.sh`, `Makefile`**: no header; covered by the package's LGPL-2.1-or-later?
4. **`image/` scripts and `docs/`**: no licence stated.
5. **`milux/milux-mocha`** (new meta-package, no content): the APKBUILD says MIT like the device package; confirm.
6. **Third-party author lines**: by the rule "no email addresses", the Armbian Mesa patch (`temp/mesa/0001`, Igor
   Pecovnik) and the TFA9890 driver's author line (Xiaomi, patch `0056`) keep the authors' names without their
   email addresses, and the APKBUILDs name their upstream maintainers without addresses. If upstream submission or
   GPL notice-keeping needs the original lines back, restore them from the upstream sources.
