#!/bin/sh
# SPDX-License-Identifier: GPL-3.0-or-later
# Copyright (C) 2026 psigod
# mocha-wifi-watchdog: keeps the Mi Pad's Wi-Fi (BCM4354, brcmfmac over SDIO) connected, so the tablet stays reachable
# (SSH) with nobody near it. Every INTERVAL s:
#  - Wi-Fi enabled in NetworkManager but wlan0 not connected for GRACE s: a rescan, then `nmcli connection up` of the
#    most recently used auto-connect Wi-Fi network; retried with a growing pause (GRACE .. RETRY_MAX s). NetworkManager
#    gives up on its own after a few failed attempts, and the driver's scheduled scans can fail ("Failed to initiate
#    sched scan"): 2026-12-24 the link dropped at 03:53 and only came back at 05:15.
#  - the driver is dead: wlan0 gone, or unavailable in NetworkManager, for DEAD s, or the firmware halted ("brcmf_sdio_dpc:
#    failed backplane access over SDIO, halting operation" in the kernel log since the last check) while not connected:
#    brcmfmac is reloaded; the next reload waits at least RELOAD_MIN s, doubling up to RELOAD_MAX s, back to the minimum
#    after an hour connected. The halt message alone (connected) is only logged: it shows once at almost every boot
#    with Wi-Fi working fine afterwards.
# Airplane mode / Wi-Fi switched off (radio disabled): nothing is done. A deliberate disconnect is respected too:
# Settings > Wi-Fi > Disconnect and `nmcli device disconnect wlan0` clear the device's autoconnect in NetworkManager
# (GENERAL.AUTOCONNECT "no" until a connection is started by hand), and /run/mocha-wifi-watchdog.hold (or
# /etc/mocha/wifi-watchdog.hold) holds the watchdog off as long as it exists: then no reconnect and no driver reload
# (a reload would make a fresh device with autoconnect on, undoing the disconnect). Everything it does goes to the
# journal.
# Tunables: /etc/mocha/wifi-watchdog.conf (INTERVAL GRACE RETRY_MAX DEAD RELOAD_MIN RELOAD_MAX).
INTERVAL=20 GRACE=60 RETRY_MAX=300 DEAD=180 RELOAD_MIN=120 RELOAD_MAX=1800
[ -r /etc/mocha/wifi-watchdog.conf ] && . /etc/mocha/wifi-watchdog.conf
IF=wlan0
HALT="failed backplane access over SDIO, halting operation"
HOLD="/run/mocha-wifi-watchdog.hold /etc/mocha/wifi-watchdog.hold"
held=
log() { echo "$*"; }

bad_since=0       # when wlan0 stopped being connected (0: connected)
dead_since=0      # when wlan0 went missing / unavailable
next_try=0        # earliest next reconnect attempt
pause=$GRACE      # pause between attempts
last_reload=0 reload_gap=$RELOAD_MIN good_since=$(date +%s)
since=$(date +%s)

reconnect() {
	uuid=$(nmcli -t -f UUID,TYPE,AUTOCONNECT,TIMESTAMP connection show 2>/dev/null |
		awk -F: '$2 == "802-11-wireless" && $3 == "yes" { if ($4 + 0 >= best) { best = $4 + 0; u = $1 } } END { print u }')
	log "Wi-Fi not connected for $(( now - bad_since )) s: rescanning${uuid:+, connecting $uuid}"
	nmcli device wifi rescan ifname $IF >/dev/null 2>&1
	sleep 4
	if [ -n "$uuid" ]; then
		if out=$(nmcli --wait 40 connection up uuid "$uuid" ifname $IF 2>&1); then log "reconnected: $out"
		else log "connection up failed: $(echo "$out" | tail -n 1)"; fi
	fi
}

reload() {
	log "reloading brcmfmac ($1)"
	modprobe -r brcmfmac_wcc brcmfmac 2>&1 | sed 's/^/modprobe: /'
	sleep 2
	modprobe brcmfmac 2>&1 | sed 's/^/modprobe: /'
	last_reload=$now
	reload_gap=$(( reload_gap * 2 )); [ $reload_gap -gt $RELOAD_MAX ] && reload_gap=$RELOAD_MAX
	dead_since=0; bad_since=$now; next_try=$(( now + GRACE )); pause=$GRACE
}

log "watching $IF (every $INTERVAL s, reconnect after $GRACE s, reload after $DEAD s dead)"
while :; do
	sleep $INTERVAL
	now=$(date +%s)
	halted=0
	journalctl -k -q --no-pager --since "@$since" -g "$HALT" 2>/dev/null | grep -q . && halted=1
	since=$now
	radio=$(nmcli -t -f WIFI general 2>/dev/null)
	state=$(nmcli -t -f DEVICE,STATE device 2>/dev/null | awk -F: -v i=$IF '$1 == i { print $2 }')
	[ "$radio" = enabled ] || { bad_since=0; dead_since=0; [ $halted = 1 ] && log "firmware halt logged (Wi-Fi off)"; continue; }
	# a deliberate disconnect: NetworkManager's autoconnect for wlan0 off, or a hold file
	why=
	for h in $HOLD; do [ -e "$h" ] && why="$h exists"; done
	if [ -z "$why" ] && [ "$state" != connected ] && [ -e /sys/class/net/$IF ] &&
	   [ "$(nmcli -g GENERAL.AUTOCONNECT device show $IF 2>/dev/null)" = no ]; then why="$IF disconnected by hand (autoconnect off)"; fi
	if [ -n "$why" ]; then
		[ "$held" = "$why" ] || log "left alone: $why"
		held=$why; bad_since=0; dead_since=0; pause=$GRACE
		continue
	fi
	[ -n "$held" ] && { log "watching again"; held=; }
	if [ "$state" = connected ]; then
		[ $bad_since -gt 0 ] && log "Wi-Fi connected again after $(( now - bad_since )) s"
		[ $halted = 1 ] && log "firmware halt logged, but Wi-Fi is connected: left alone"
		bad_since=0; dead_since=0; pause=$GRACE
		[ $good_since -eq 0 ] && good_since=$now
		[ $(( now - good_since )) -ge 3600 ] && reload_gap=$RELOAD_MIN
		continue
	fi
	good_since=0
	[ $bad_since -eq 0 ] && { bad_since=$now; next_try=$(( now + GRACE )); log "Wi-Fi not connected (${state:-no $IF})"; }
	if [ ! -e /sys/class/net/$IF ] || [ "$state" = unavailable ]; then [ $dead_since -eq 0 ] && dead_since=$now
	else dead_since=0; fi
	why=
	[ $halted = 1 ] && why="firmware halted"
	[ $dead_since -gt 0 ] && [ $(( now - dead_since )) -ge $DEAD ] && why="$IF ${state:-missing} for $(( now - dead_since )) s"
	if [ -n "$why" ]; then
		if [ $(( now - last_reload )) -ge $reload_gap ] || [ $last_reload -eq 0 ]; then reload "$why"; continue; fi
	fi
	if [ $now -ge $next_try ] && [ -e /sys/class/net/$IF ]; then
		reconnect
		pause=$(( pause * 2 )); [ $pause -gt $RETRY_MAX ] && pause=$RETRY_MAX
		next_try=$(( $(date +%s) + pause ))
	fi
done
