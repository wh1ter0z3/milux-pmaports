#!/bin/sh
# SPDX-License-Identifier: GPL-3.0-or-later
# Copyright (C) 2026 psigod
# milux-led: the Mi Pad's status LED (LP5521, red/green/blue). The patterns run in the chip's own program engines
# (engine 1 = red, 2 = green, 3 = blue), so they cost no CPU time and keep going while the tablet sleeps in LP0.
#   milux-led init            all off (no kernel triggers: mocha-power sets the charge colour)
#   milux-led charge red|yellow|green|full|off   while plugged in, by battery level (mocha-power, every 10 s):
#                             red < 30 %, yellow < 80 %, green below full, full = slow green breathing
#   milux-led notify on|off   blue breathing: unread notifications while the screen is off
#   milux-led lowbat on|off   a short red blip every ~5 s: battery low and no charger
# Users in the video group may run it (90-mocha-led.rules gives that group the engine and trigger files).
# Program words (LP5521 datasheet): 40xx set PWM xx; 0pssssssdiiiiiii ramp/wait (p prescale 15.6 ms, s step time,
# d down, i steps; i = 0 waits); 0000 back to the start.
L=/sys/class/leds; D=$L/red:status/device
[ -d "$D" ] || exit 0
LOWBAT=4030460040007F007F007F007F007F000000   # engine 1, red: 0.1 s every 5 s
NOTIFY=4000414041C07F007F000000                 # engine 3, blue: 1 s up, 1 s down, 2 s off
FULL=4000424042C07F000000                       # engine 2, green: 2 s up, 2 s down, 1 s off
load() { echo load > "$D/engine$1_mode" && echo "$2" > "$D/engine$1_load" && echo run > "$D/engine$1_mode"; }
engine() {  # number, program (hex words) or "off"
	if [ "$2" != off ]; then load "$1" "$2"; return; fi
	# a stopped engine leaves its channel in the chip's "disabled" mode, where the LED ignores its brightness (and
	# with it the charger trigger); run_engine 0 puts all three channels back in direct mode, so the other pattern,
	# if it was running (the driver reports each engine's mode), is started again
	echo disabled > "$D/engine$1_mode"   # first: the driver's record of the engine; it also sets "disabled"
	r1=$(cat "$D/engine1_mode"); r2=$(cat "$D/engine2_mode"); r3=$(cat "$D/engine3_mode")
	echo 0 > "$D/run_engine"
	[ "$1" != 1 ] && [ "$r1" = run ] && load 1 $LOWBAT
	[ "$1" != 2 ] && [ "$r2" = run ] && load 2 $FULL
	[ "$1" != 3 ] && [ "$r3" = run ] && load 3 $NOTIFY
	return 0
}
rg() {  # direct red and green levels (the green breathing stopped first)
	[ "$(cat "$D/engine2_mode")" = run ] && engine 2 off
	echo "$1" > $L/red:status/brightness; echo "$2" > $L/green:status/brightness
}
case "$1 $2" in
	"init ")
		for c in red green blue; do echo none > $L/$c:status/trigger; echo 0 > $L/$c:status/brightness; done ;;
	"charge red")    rg 255 0 ;;
	"charge yellow") rg 255 70 ;;
	"charge green")  rg 0 255 ;;
	"charge full")   echo 0 > $L/red:status/brightness; engine 2 $FULL ;;
	"charge off")    rg 0 0 ;;
	"notify on")  echo none > $L/blue:status/trigger; engine 3 $NOTIFY ;;
	"notify off") engine 3 off; echo 0 > $L/blue:status/brightness ;;
	"lowbat on")  echo none > $L/red:status/trigger; engine 1 $LOWBAT ;;
	"lowbat off") engine 1 off; echo 0 > $L/red:status/brightness ;;
	*) echo "usage: milux-led init | charge red|yellow|green|full|off | notify on|off | lowbat on|off" >&2; exit 2 ;;
esac
