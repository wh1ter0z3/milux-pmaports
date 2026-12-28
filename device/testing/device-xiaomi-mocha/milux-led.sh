#!/bin/sh
# SPDX-License-Identifier: GPL-3.0-or-later
# Copyright (C) 2026 psigod
# milux-led: the Mi Pad's status LED (LP5521, red/green/blue), always steady.
#   milux-led init                          all off
#   milux-led charge red|yellow|green|full|off   the charge level while plugged in (mocha-power, every 10 s):
#                                           red < 30 %, yellow < 80 %, green below full, full (power.conf thresholds)
#   milux-led notify on|off                 unread notifications while the screen is off; wins over the charge colour
#   milux-led color STATE '#RRGGBB'         the colour of a state (red yellow green full notify), kept in
#                                           /etc/milux/led-colors (needs root), shown at once if that state is on
#   milux-led set '#RRGGBB'                 that colour now, until the next state change
#   milux-led colors                        the colours in use
#   milux-led lowbat on|off                 a short red blip every ~5 s (only with power.conf LED_LOW_PCT > 0)
# What is shown comes from /run/milux-led-charge and /run/milux-led-notify (tmpfiles: writable by everyone, so the
# root power daemon and the user's notification hook share them). The video group may write the LED files
# (90-mocha-led.rules). The blip runs in the chip's program engine 1: no CPU time, keeps going in LP0.
L=/sys/class/leds; D=$L/red:status/device
CONF=/etc/milux/led-colors; CS=/run/milux-led-charge; NF=/run/milux-led-notify
[ -d "$D" ] || exit 0
RED='#ff0000'; YELLOW='#ff4600'; GREEN='#008000'; FULL='#00ff00'; NOTIFY='#000080'
[ -r "$CONF" ] && . "$CONF"
LOWBAT=4030460040007F007F007F007F007F000000   # engine 1, red: 0.1 s every 5 s

hex() {	# '#RRGGBB' -> "R G B" (0-255), or fail
	h=${1#\#}
	case $h in [0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F]) ;; *) return 1 ;; esac
	printf '%d %d %d' "0x$(echo "$h" | cut -c1-2)" "0x$(echo "$h" | cut -c3-4)" "0x$(echo "$h" | cut -c5-6)"
}
rgb() {
	v=$(hex "$1") || { echo "milux-led: not a colour: $1 (use #RRGGBB)" >&2; return 2; }
	set -- $v
	echo "$1" > $L/red:status/brightness; echo "$2" > $L/green:status/brightness; echo "$3" > $L/blue:status/brightness
}
show() {	# what belongs on the LED now
	if [ "$(cat $NF 2>/dev/null)" = 1 ]; then rgb "$NOTIFY"; return; fi
	case $(cat $CS 2>/dev/null) in
		red) rgb "$RED" ;; yellow) rgb "$YELLOW" ;; green) rgb "$GREEN" ;; full) rgb "$FULL" ;; *) rgb '#000000' ;;
	esac
}
load() { echo load > "$D/engine$1_mode" && echo "$2" > "$D/engine$1_load" && echo run > "$D/engine$1_mode"; }

case "$1" in
	init)
		for c in red green blue; do echo none > $L/$c:status/trigger; done
		echo off > $CS 2>/dev/null; echo 0 > $NF 2>/dev/null; show ;;
	charge)
		case "$2" in red|yellow|green|full|off) ;; *) echo "milux-led: charge red|yellow|green|full|off" >&2; exit 2 ;; esac
		echo "$2" > $CS; show ;;
	notify)
		case "$2" in on) echo 1 > $NF ;; off) echo 0 > $NF ;; *) exit 2 ;; esac
		show ;;
	color)
		st=$(echo "$2" | tr a-z A-Z)
		case $st in RED|YELLOW|GREEN|FULL|NOTIFY) ;; *) echo "milux-led: color red|yellow|green|full|notify '#RRGGBB'" >&2; exit 2 ;; esac
		hex "$3" > /dev/null || { echo "milux-led: not a colour: $3 (use #RRGGBB)" >&2; exit 2; }
		mkdir -p "${CONF%/*}" 2>/dev/null && touch "$CONF" 2>/dev/null || { echo "milux-led: run it with sudo to change $CONF" >&2; exit 1; }
		grep -v "^$st=" "$CONF" > "$CONF.new"; echo "$st='$3'" >> "$CONF.new"; mv "$CONF.new" "$CONF"
		eval "$st='$3'"; show ;;
	set) rgb "$2" ;;
	colors) printf 'red %s\nyellow %s\ngreen %s\nfull %s\nnotify %s\n' "$RED" "$YELLOW" "$GREEN" "$FULL" "$NOTIFY" ;;
	lowbat)
		case "$2" in
			on) load 1 $LOWBAT ;;
			off) echo disabled > "$D/engine1_mode"; echo 0 > "$D/run_engine"; show ;;
		esac ;;
	*) echo "usage: milux-led init | charge STATE | notify on|off | color STATE '#RRGGBB' | set '#RRGGBB' | colors | lowbat on|off" >&2; exit 2 ;;
esac
