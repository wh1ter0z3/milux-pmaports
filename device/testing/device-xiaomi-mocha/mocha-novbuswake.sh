#!/bin/sh
# SPDX-License-Identifier: GPL-3.0-or-later
# Copyright (C) 2026 psigod
# systemd-shutdown hook ($1 = poweroff|reboot|halt|kexec), run right before the kernel powers off.
# A charger plugged into the switched-off tablet wakes the PMIC (the palmas-usb extcon leaves the
# VBUS interrupt unmasked), but that boot then stalls on a black screen until a 30 s power-key
# reset (2026-12-11; not APX, nothing on USB). Until off-mode charging works, VBUS must not wake
# it: mask INT3 VBUS + VBUS_OTG (Palmas 0x59 reg 0x1b). A dead cell still powers up on the
# charger (PMIC power-on reset), and the power key works as usual.
[ "$1" = poweroff ] || exit 0
v=$(i2cget -f -y 3 0x59 0x1b 2>/dev/null) || exit 0
i2cset -f -y 3 0x59 0x1b $(( v | 0xc0 )) 2>/dev/null
exit 0
