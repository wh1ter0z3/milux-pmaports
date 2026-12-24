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
#  - the firmware is up but cannot finish a connection: JOIN_N 4-way handshake timeouts (wpa_supplicant
#    "CTRL-EVENT-DISCONNECTED ... reason=15"), or JOIN_ACT "Activation: failed" from NetworkManager while the network is
#    in range, within JOIN_WINDOW s, for a network that connected fine within the last JOIN_KNOWN s (so a wrong or
#    changed password is not "fixed" by reloads): brcmfmac is reloaded and the network activated again right away.
#    Same reload pacing as above, and at most JOIN_RELOADS such reloads until Wi-Fi has connected again. Seen
#    2026-12-24: after a suspend with WoWLAN armed the firmware stayed in its WoWLAN state and every join failed with
#    reason=15 for 3.5 hours; a reload fixed it at once.
# Airplane mode / Wi-Fi switched off (radio disabled, also reading mode's radio off): nothing is done. A deliberate
# disconnect is respected too:
# Settings > Wi-Fi > Disconnect and `nmcli device disconnect wlan0` clear the device's autoconnect in NetworkManager
# (GENERAL.AUTOCONNECT "no" until a connection is started by hand), and /run/mocha-wifi-watchdog.hold (or
# /etc/mocha/wifi-watchdog.hold) holds the watchdog off as long as it exists: then no reconnect and no driver reload
# (a reload would make a fresh device with autoconnect on, undoing the disconnect). Everything it does goes to the
# journal.
# Tunables: /etc/mocha/wifi-watchdog.conf (INTERVAL GRACE RETRY_MAX DEAD RELOAD_MIN RELOAD_MAX JOIN_N JOIN_ACT
# JOIN_WINDOW JOIN_KNOWN JOIN_RELOADS; JOIN_N=0 switches the join check off).
INTERVAL=20 GRACE=60 RETRY_MAX=300 DEAD=180 RELOAD_MIN=120 RELOAD_MAX=1800
JOIN_N=4 JOIN_ACT=3 JOIN_WINDOW=600 JOIN_KNOWN=604800 JOIN_RELOADS=3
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
hs_times= act_times= join_reloads=0   # handshake timeouts / failed activations (epoch s) within JOIN_WINDOW
jsince=$since                         # join failures are read from the journal from here on

# epoch seconds of the journal lines of identifier $1 matching $2 since $jsince
events() {
	journalctl -q --no-pager -o short-unix -t "$1" --since "@$jsince" -g "$2" 2>/dev/null | awk '{ printf "%d ", $1 }'
}
# keep the times of list $1 that are within JOIN_WINDOW
recent() { for t in $1; do [ $(( now - t )) -le $JOIN_WINDOW ] && printf '%s ' "$t"; done; }
count() { set -- $1; echo $#; }

# the auto-connect Wi-Fi connection used last: "uuid timestamp" (timestamp: last time it was connected)
last_wifi() {
	nmcli -t -f UUID,TYPE,AUTOCONNECT,TIMESTAMP connection show 2>/dev/null |
		awk -F: '$2 == "802-11-wireless" && $3 == "yes" { if ($4 + 0 >= best) { best = $4 + 0; l = $1 " " $4 } } END { print l }'
}

reconnect() {
	uuid=$(last_wifi | cut -d' ' -f1)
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
	hs_times= act_times=
}

# the firmware cannot finish a join (see the top): reload, then activate the network again at once
join_failing() {
	[ "$JOIN_N" -gt 0 ] 2>/dev/null || return 1
	hs_times=$(recent "$hs_times $(events wpa_supplicant 'CTRL-EVENT-DISCONNECTED .*reason=15( |$)')")
	act_times=$(recent "$act_times $(events NetworkManager 'Activation: failed for connection')")
	jsince=$now
	hs=$(count "$hs_times"); act=$(count "$act_times")
	[ "$hs" -ge "$JOIN_N" ] || [ "$act" -ge "$JOIN_ACT" ] || return 1
	set -- $(last_wifi)
	uuid=$1 ts=${2:-0}
	[ -n "$uuid" ] && [ $(( now - ts )) -le $JOIN_KNOWN ] || return 1
	ssid=$(nmcli -g 802-11-wireless.ssid connection show uuid "$uuid" 2>/dev/null)
	# failed activations alone only count while the network is in range (not just a hotspot switched off)
	if [ "$hs" -lt "$JOIN_N" ]; then
		nmcli -t -f SSID device wifi list ifname $IF --rescan no 2>/dev/null | grep -qxF "$ssid" || return 1
	fi
	why="$hs handshake timeouts, $act failed activations in $JOIN_WINDOW s for '$ssid' (connected fine $(( (now - ts) / 60 )) min ago)"
	return 0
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
	[ "$radio" = enabled ] || { bad_since=0; dead_since=0; hs_times= act_times= jsince=$now; [ $halted = 1 ] && log "firmware halt logged (Wi-Fi off)"; continue; }
	# a deliberate disconnect: NetworkManager's autoconnect for wlan0 off, or a hold file
	why=
	for h in $HOLD; do [ -e "$h" ] && why="$h exists"; done
	if [ -z "$why" ] && [ "$state" != connected ] && [ -e /sys/class/net/$IF ] &&
	   [ "$(nmcli -g GENERAL.AUTOCONNECT device show $IF 2>/dev/null)" = no ]; then why="$IF disconnected by hand (autoconnect off)"; fi
	if [ -n "$why" ]; then
		[ "$held" = "$why" ] || log "left alone: $why"
		held=$why; bad_since=0; dead_since=0; pause=$GRACE; hs_times= act_times= jsince=$now
		continue
	fi
	[ -n "$held" ] && { log "watching again"; held=; }
	if [ "$state" = connected ]; then
		[ $bad_since -gt 0 ] && log "Wi-Fi connected again after $(( now - bad_since )) s"
		[ $halted = 1 ] && log "firmware halt logged, but Wi-Fi is connected: left alone"
		bad_since=0; dead_since=0; pause=$GRACE; hs_times= act_times= jsince=$now join_reloads=0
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
	elif [ -e /sys/class/net/$IF ] && join_failing; then
		if [ $join_reloads -ge $JOIN_RELOADS ]; then
			[ $join_reloads -eq $JOIN_RELOADS ] && log "joins keep failing after $JOIN_RELOADS reloads: no more reloads until Wi-Fi connects ($why)"
			join_reloads=$(( JOIN_RELOADS + 1 ))
		elif [ $(( now - last_reload )) -ge $reload_gap ] || [ $last_reload -eq 0 ]; then
			join_reloads=$(( join_reloads + 1 ))
			reload "joins failing: $why"
			# activate again as soon as the new device is there (NetworkManager's own retries may have given up)
			for i in 1 2 3 4 5 6 7 8 9 10; do
				[ "$(nmcli -t -f DEVICE,STATE device 2>/dev/null | awk -F: -v i=$IF '$1 == i { print $2 }')" = disconnected ] && break
				sleep 2
			done
			now=$(date +%s); reconnect
			continue
		fi
	fi
	if [ $now -ge $next_try ] && [ -e /sys/class/net/$IF ]; then
		reconnect
		pause=$(( pause * 2 )); [ $pause -gt $RETRY_MAX ] && pause=$RETRY_MAX
		next_try=$(( $(date +%s) + pause ))
	fi
done
