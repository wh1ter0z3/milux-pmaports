#!/bin/sh
# SPDX-License-Identifier: GPL-3.0-or-later
# Copyright (C) 2026 psigod
# mocha-btaddr: give the BCM4354 its own Bluetooth address. Its firmware default (43:50:C0:00:00:00) is flagged
# invalid by the kernel, which leaves the controller unconfigured until an address is set. Xiaomi stores the
# unit's address in the BKB eMMC partition: "XIAOMIBT!" then 6 bytes, least significant first.
BKB=/dev/disk/by-partlabel/BKB
for i in $(seq 30); do [ -e /sys/class/bluetooth/hci0 ] && break; sleep 1; done
[ -e /sys/class/bluetooth/hci0 ] || { echo "mocha-btaddr: no hci0"; exit 0; }
tag=$(dd if=$BKB bs=1 count=9 status=none 2>/dev/null)
if [ "$tag" = "XIAOMIBT!" ]; then
    set -- $(dd if=$BKB bs=1 skip=9 count=6 status=none | od -An -tx1)
    addr=$(echo "$6:$5:$4:$3:$2:$1" | tr a-f A-F)
fi
case "$addr" in
    ""|00:00:00:00:00:00|FF:FF:FF:FF:FF:FF)
        # no factory address (some units): a stable locally administered one from the serial number
        s=$(cat /sys/firmware/devicetree/base/serial-number 2>/dev/null || cat /etc/machine-id)
        h=$(printf '%s' "$s" | sha256sum | cut -c1-10)
        addr=$(echo "C2${h}" | sed 's/../&:/g; s/:$//' | tr a-f A-F) ;;
esac
# hci0 appears before the patchram download finishes (~6 s at 3 Mbaud): retry until the controller takes it
for i in $(seq 20); do
    btmgmt --index 0 public-addr "$addr" > /dev/null 2>&1 && { echo "mocha-btaddr: $addr"; exit 0; }
    sleep 2
done
echo "mocha-btaddr: could not set $addr"
