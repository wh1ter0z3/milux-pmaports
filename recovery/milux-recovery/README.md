# MiLux Recovery for the Xiaomi Mi Pad 1 (mocha)

A small recovery of its own instead of TWRP/OrangeFox: the MiLux mainline recovery kernel (`../kernel`, slim
enough for the stock bootloader's fixed layout) and a plain Linux initramfs, about 8.7 MB in the 20 MiB SOS.
No Android userland, so none of its demands on the kernel (ashmem, VNDK, watchdogd, SELinux).

- `milux-recovery-ui.c`: the screens (framebuffer, touchscreen; Volume Up/Down + Power work too). `font.h` is
  DejaVu Sans rendered by `mkfont.py`.
- `init`, `main.sh`: boot and the menu: install MiLux (signed zips only), back up partitions (PIN), erase MiLux
  (discard), reboot to MiLux / fastboot, power off.
- `zip-signing.pub`: the ed25519 release key. A zip is installed only with `<zip>.sig`, the signature over its
  sha256 (hex, no newline): `printf %s "$(sha256sum Z | cut -d' ' -f1)" > h; openssl pkeyutl -sign -inkey KEY -rawin -in h -out Z.sig`.
  The private key is not in any repository.
- PIN: actions that read or export data ask for the MiLux PIN, checked against `/boot/milux-recovery.pin`
  (a crypt hash MiLux writes when the PIN is set; not implemented on the MiLux side yet).
- USB is off: no adb, no shell for whoever plugs in a cable.
- `build.sh` (build host): the initramfs from the pmbootstrap apk cache; `../orangefox/repack.py` makes the
  image (stock bootloader layout, device tree section).
