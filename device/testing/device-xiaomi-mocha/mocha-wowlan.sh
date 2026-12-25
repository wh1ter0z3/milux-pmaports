#!/bin/sh
# SPDX-License-Identifier: GPL-3.0-or-later
# Copyright (C) 2026 psigod
# Wake on Wi-Fi ("sleep with Wi-Fi wake"): arm WoWLAN on the BCM4354 so that the tablet stays associated in deep
# sleep and wakes on traffic for it: any unicast frame to its current MAC (SSH, push notifications, ping), a magic
# packet, a disconnect or a failed group rekey. ARP requests are answered by the firmware while asleep (ARP offload),
# so peers keep reaching the tablet. The kernel arms the matching LP0 wake event (wake6) by itself (r217).
#   mocha-wowlan arm      arm now if enabled in /etc/mocha/wowlan.conf and wlan0 is associated (MAC changes per network)
#   mocha-wowlan disarm   disarm
#   mocha-wowlan status   show the current setting
# Called by the systemd sleep hook (pre) and the NetworkManager dispatcher (wlan0 up), so NetworkManager sees WoWLAN
# armed when it decides whether to take Wi-Fi down for sleep. Off by default (WOWLAN=0).
WOWLAN=0
UNICAST=1
TRIGGERS="magic-packet disconnect gtk-rekey-failure"
IF=wlan0
for f in /etc/mocha/wowlan.conf /etc/mocha/wowlan.conf.d/*.conf; do
	[ -r "$f" ] && . "$f"
done

log() { logger -t mocha-wowlan "$*" 2>/dev/null; echo "mocha-wowlan: $*" >&2; }

phy=$(basename "$(readlink -f /sys/class/net/$IF/phy80211 2>/dev/null)" 2>/dev/null)
[ -n "$phy" ] && [ "$phy" != . ] || { log "no $IF"; exit 0; }

case "$1" in
arm)
	if [ "$WOWLAN" != 1 ]; then
		exit 0
	fi
	if ! iw dev "$IF" link 2>/dev/null | grep -q '^Connected'; then
		iw phy "$phy" wowlan disable 2>/dev/null
		exit 0
	fi
	mac=$(cat /sys/class/net/$IF/address)
	pat=
	[ "$UNICAST" = 1 ] && pat="patterns $mac"
	# shellcheck disable=SC2086
	if iw phy "$phy" wowlan enable $TRIGGERS $pat 2>/dev/null ||
	   iw phy "$phy" wowlan enable magic-packet disconnect $pat; then
		log "armed on $phy ($TRIGGERS${pat:+, unicast to $mac})"
	else
		log "arming failed on $phy"
		exit 1
	fi
	;;
disarm)
	iw phy "$phy" wowlan disable && log "disarmed on $phy"
	;;
status|"")
	echo "WOWLAN=$WOWLAN UNICAST=$UNICAST TRIGGERS=\"$TRIGGERS\" phy=$phy"
	iw phy "$phy" wowlan show
	;;
*)
	echo "usage: mocha-wowlan arm|disarm|status" >&2
	exit 2
	;;
esac
