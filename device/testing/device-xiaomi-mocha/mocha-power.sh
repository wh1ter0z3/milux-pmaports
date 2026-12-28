#!/bin/sh
# SPDX-License-Identifier: GPL-3.0-or-later
# Copyright (C) 2026 psigod
# Mi Pad (mocha) power safety: charger setup (bq24192 /CE, input limits, charge hold), the INA231 droop alert, a clean
# shutdown before an empty or worn cell browns out; logs every 10 s.
# Tunables: /etc/mocha/power.conf (shipped, stock defaults), then /etc/mocha/power.conf.d/*.conf (local overrides).
for f in /etc/mocha/power.conf /etc/mocha/power.conf.d/*.conf; do [ -r "$f" ] && . "$f"; done
PS=/sys/class/power_supply; BAT=$PS/bq27520g4-0; CHG=$PS/bq24190-charger; GPU=/sys/class/devfreq/57000000.gpu
TMP451=$(grep -l tmp451-cpu-thermal /sys/class/thermal/thermal_zone*/type 2>/dev/null | head -1 | sed s/type$/temp/)
LOG=/var/log/mocha-power.log; LOW_UV=${LOW_UV:-3500000}
HOLD_HI=${HOLD_HI:-100}; HOLD_LO=${HOLD_LO:-95}   # charge hold: stop at HOLD_HI %, resume at HOLD_LO %
# Charging by battery temperature (JEDEC/JEITA-style). The cell's thermistor goes to the bq27520 gauge only; the
# bq24192's TS pin sees a fixed divider and always reports "normal" (health Good at any temperature), so the charger
# itself never stops for a cold or hot cell. In degrees C: no charging below T_STOP_LO or above T_STOP_HI, again
# T_HYST inside the range; CHG_MA_LIMITED between T_STOP_LO..T_COOL and T_WARM..T_STOP_HI (2 C hysteresis).
T_STOP_LO=${T_STOP_LO:-0}; T_STOP_HI=${T_STOP_HI:-45}; T_HYST=${T_HYST:-3}
T_COOL=${T_COOL:-10}; T_WARM=${T_WARM:-40}; CHG_MA_LIMITED=${CHG_MA_LIMITED:-1024}
# charger input (bq24192 REG00): current limit (100..3000 mA; the board's ILIM resistor caps it near 1.8 A) and VINDPM,
# the input voltage it will not pull below (3880..5080 mV, 80 mV steps; stock 4280)
INPUT_MA=${INPUT_MA:-3000}; VINDPM_MV=${VINDPM_MV:-4280}
# A PC's USB port (the gadget gets enumerated) gives 500 mA: asked for 3 A, its port cuts VBUS, the tablet re-detects
# and the load falls on the battery, up to once a second (2026-12-13, laptop port: ~2000 dropouts in 5 h).
INPUT_MA_HOST=${INPUT_MA_HOST:-500}
# VINDPM is kept VINDPM_MARGIN_MV above the battery: the bq24192 drops its input altogether (sleep mode, PG 0, input
# re-detection at 500 mA) once VBUS falls to VBAT + 40 mV, so a VINDPM below that never gets to hold VBUS up.
VINDPM_MARGIN_MV=${VINDPM_MARGIN_MV:-200}
UDC=$(ls -d /sys/class/udc/* 2>/dev/null | head -1)
r00() {      # REG00 for $1 mA, $2 mV (VINDPM rounded up to its 80 mV step)
    local i=0 k=2 ma v=$2
    for ma in 100 150 500 900 1200 1500 2000 3000; do [ "$ma" -le "$1" ] && k=$i; i=$((i + 1)); done
    [ "$v" -lt 3880 ] && v=3880; [ "$v" -gt 5080 ] && v=5080
    printf '0x%02x' $(( ((v - 3880 + 79) / 80) << 3 | k ))
}
target() {   # sets IN_MA, VD_MV, R00: what the input should be now
    IN_MA=$INPUT_MA
    if [ -n "$UDC" ]; then case "$(cat $UDC/state 2>/dev/null)" in configured|addressed) [ "$IN_MA" -gt "$INPUT_MA_HOST" ] && IN_MA=$INPUT_MA_HOST ;; esac; fi
    local vb vd; vb=$(cat $BAT/voltage_now 2>/dev/null || echo 0); vb=$(( vb / 1000 + VINDPM_MARGIN_MV ))
    vd=$vb; [ "$VINDPM_MV" -gt "$vd" ] && vd=$VINDPM_MV
    vd=$(( 3880 + (vd - 3880) / 80 * 80 ))                       # the step at or below: VBAT + 120..200 mV
    # up at once, down once 40 mV past the step (no flapping between two steps)
    { [ -z "$VD_MV" ] || [ "$vd" -gt "$VD_MV" ] || [ "$vb" -lt $((VD_MV - 40)) ] || [ "$VINDPM_MV" -ge "$VD_MV" ]; } && VD_MV=$vd
    R00=$(r00 $IN_MA $VD_MV)
}
CE=/sys/class/gpio/gpio519                        # bq24192 /CE = Palmas GPIO7 (gpiochip512+7), active low; the driver ignores ce-gpios
charge() {   # on|off via /CE (off: the charger still powers the tablet, the cell just rests)
    [ -d $CE ] || echo 519 > /sys/class/gpio/export
    if [ "$1" = on ]; then echo low > $CE/direction; else echo high > $CE/direction; fi
}
# Battery droop guard: the INA231 on VDD_BAT (U902) drives soctherm OC4 with its ALERT output, and OC4 cuts the CPU
# and GPU clocks in hardware (kernel 0011). Alert below DROOP_MV. Transparent, not latched (the ina2xx driver
# latches it, which would hold the throttle until someone reads the alarm). Fastest conversions (~2 ms).
ina_arm() {
    H=$(ls -d /sys/bus/i2c/devices/1-0040/hwmon/hwmon* 2>/dev/null | head -1); [ -n "$H" ] || return
    echo ${INA_INTERVAL_MS:-2} > $H/update_interval 2>/dev/null
    echo ${DROOP_MV:-3400} > $H/in1_lcrit
    m=$(i2cget -f -y 1 0x40 0x06 w 2>/dev/null) || return            # SMBus word: the two bytes come swapped
    r=$(( ((m & 0xff) << 8) | (m >> 8) )); r=$(( r & ~1 ))            # MASK/ENABLE bit 0 (LEN) off
    i2cset -f -y 1 0x40 0x06 $(( ((r & 0xff) << 8) | (r >> 8) )) w 2>/dev/null
}
# TMP451 (the 95 C shutdown sensor): convert every 125 ms instead of 500, the GPU heats the die too fast for 2 Hz
tmp451_fast() {
    # local (board) sensor THERM limit 120 C as the vendor kernel sets it (power-on default 85 C)
    for h in /sys/class/hwmon/hwmon*; do [ "$(cat $h/name 2>/dev/null)" = tmp451 ] && { echo 125 > $h/update_interval; echo 120000 > $h/temp1_crit; }; done
}
# battery: charge voltage and current from the DT battery node (kernel 0043: 4.352 V, 2.496 A, as stock). A register
# reset of the bq24192 (seen under heavy load) puts them back to its 4.208 V / 2.048 A defaults.
cell() {
    local v c
    v=$(cat $CHG/constant_charge_voltage_max 2>/dev/null); c=$(cat $CHG/constant_charge_current_max 2>/dev/null)
    # without the DT values the maxima are the chip's own (4.4 V, 4.544 A): leave the defaults alone then
    [ "${v:-0}" -gt 0 ] && [ "$v" -le 4352000 ] && echo $v > $CHG/constant_charge_voltage 2>/dev/null
    if [ "${c:-0}" -gt 0 ] && [ "$c" -le 2496000 ]; then
        [ "$T_LIMIT" = 1 ] && [ "$c" -gt $((CHG_MA_LIMITED * 1000)) ] && c=$((CHG_MA_LIMITED * 1000))
        [ "$(cat $CHG/constant_charge_current 2>/dev/null)" != "$c" ] && echo $c > $CHG/constant_charge_current 2>/dev/null
    fi
}
# battery temperature state: T_OFF=1 no charging, T_LIMIT=1 reduced current. An unreadable gauge never lifts a stop
# and limits the current (a deeply drained cell may not power its gauge).
T_OFF=0; T_LIMIT=1; T_BAT=""
temp_check() {
    local t
    t=$(cat $BAT/temp 2>/dev/null)                          # tenths of a degree C
    case "$t" in ''|*[!0-9-]*) T_BAT="?"; T_LIMIT=1; return ;; esac
    T_BAT=$t
    if [ "$T_OFF" = 1 ]; then
        [ "$t" -ge $(((T_STOP_LO + T_HYST) * 10)) ] && [ "$t" -le $(((T_STOP_HI - T_HYST) * 10)) ] && T_OFF=0
    else
        { [ "$t" -lt $((T_STOP_LO * 10)) ] || [ "$t" -gt $((T_STOP_HI * 10)) ]; } && T_OFF=1
    fi
    if [ "$t" -lt $((T_COOL * 10)) ] || [ "$t" -gt $((T_WARM * 10)) ]; then T_LIMIT=1
    elif [ "$t" -ge $(((T_COOL + 2) * 10)) ] && [ "$t" -le $(((T_WARM - 2) * 10)) ]; then T_LIMIT=0
    fi
}
HOLD_OFF=0
ce_apply() {   # /CE: charge only when neither the hold nor the temperature forbids it
    local want=on cur
    { [ "$HOLD_OFF" = 1 ] || [ "$T_OFF" = 1 ]; } && want=off
    cur=$(cat $CE/value 2>/dev/null)
    if [ "$want" = on ] && [ "$cur" != 0 ]; then charge on; return 0
    elif [ "$want" = off ] && [ "$cur" != 1 ]; then charge off; return 0; fi
    return 1
}
limits() {
    tmp451_fast
    # CPU/GPU ceilings and the CPU heat cap: mocha-powercap. Governor and its tunables: the tuned profiles.
    # input limits (the kernel also holds them across input re-detection, from the device tree)
    target
    echo $((IN_MA * 1000)) > $CHG/input_current_limit 2>/dev/null      # the kernel holds it across input re-detection
    i2cset -f -y 1 0x6b 0x00 $R00 2>/dev/null
    echo $IN_MA > /run/mocha-input-ma
    temp_check
    cell
    ce_apply
    ina_arm
    for b in /sys/class/backlight/*; do echo 100 > $b/brightness; done 2>/dev/null
    # GPU: devfreq scales from 72 MHz (idle, -0.1 W vs 252 screen off) up to the ceiling mocha-powercap sets (profile, battery droop); clock changes
    # under load are stable, and the thermal zones cap the clock too (kernel 0009/0010)
    # (do NOT write thermal trip points: soctherm's set_trip blocks forever and locks the zone, 2026-12-08)
    for i in $(seq 60); do [ -w $GPU/min_freq ] && { echo ${GPU_MIN_MHZ:-72}000000 > $GPU/min_freq; break; }; sleep 1; done
}
case "$1" in
start) limits; milux-led init & echo "$(date '+%F %T') boot: limits applied ($(cat $BAT/voltage_now 2>/dev/null) uV, $(cat $BAT/capacity 2>/dev/null)%, battery $T_BAT dC, charge $([ "$T_OFF" = 1 ] && echo off || echo on))" >> $LOG ;;
suspend)   # system-sleep hook: nobody watches the cell temperature while asleep, so charge gently
    [ "$(cat $CHG/online 2>/dev/null)" = 1 ] && { T_LIMIT=1; cell; } ;;
run)
    low=0; last=""; lb=""; cl=""; target; echo $IN_MA > /run/mocha-input-ma
    while sleep 10; do
        v=$(cat $BAT/voltage_now 2>/dev/null || echo 4000000); i=$(cat $BAT/current_now 2>/dev/null || echo 0)
        # input limits: the source (PC port or charger) and the battery voltage decide them; the chip falls back to its
        # defaults after a register reset, and the kernel restores the device tree's values after input re-detection
        o_ma=$IN_MA; target
        [ "$IN_MA" != "$o_ma" ] && { echo $((IN_MA * 1000)) > $CHG/input_current_limit 2>/dev/null; echo $IN_MA > /run/mocha-input-ma; }
        r0=$(i2cget -f -y 1 0x6b 0x00 2>/dev/null)
        if [ "$r0" != $R00 ]; then
            i2cset -f -y 1 0x6b 0x00 $R00 2>/dev/null
            [ "$IN_MA $VD_MV" = "$last" ] && echo "$(date '+%F %T') input limit re-applied ($IN_MA mA, $VD_MV mV; was $r0, status $(i2cget -f -y 1 0x6b 0x08 2>/dev/null) fault $(i2cget -f -y 1 0x6b 0x09 2>/dev/null))" >> $LOG
            cell
        fi
        [ "$IN_MA $VD_MV" != "$last" ] && { echo "$(date '+%F %T') input: $IN_MA mA, VINDPM $VD_MV mV (REG00 $R00)" >> $LOG; last="$IN_MA $VD_MV"; }
        st=$(cat $CHG/status 2>/dev/null); c=$(cat $BAT/capacity 2>/dev/null || echo 50)
        # temperatures (m C): battery (gauge) and the TMP451 die diode (the one the 95 C shutdown uses)
        tc=$(cat $BAT/temp 2>/dev/null)00/$(cat $TMP451 2>/dev/null)
        # charge hold by capacity, charging window by battery temperature; both act on /CE
        o_hold=$HOLD_OFF; o_toff=$T_OFF; o_tlim=$T_LIMIT
        if [ "$c" -ge "$HOLD_HI" ]; then HOLD_OFF=1; elif [ "$c" -le "$HOLD_LO" ]; then HOLD_OFF=0; fi
        temp_check
        cell                                               # charge current: full, or limited near the limits
        ce_apply && echo "$(date '+%F %T') charging $([ "$HOLD_OFF$T_OFF" = 00 ] && echo on || echo off): $c% (hold $HOLD_OFF), battery $T_BAT dC (temp stop $T_OFF)" >> $LOG
        [ "$o_toff$o_tlim" != "$T_OFF$T_LIMIT" ] && echo "$(date '+%F %T') battery $T_BAT dC: temp stop $T_OFF, limited current $T_LIMIT" >> $LOG
        echo "$(date '+%F %T') V=$v I=$i $c% chg=$st cpu=$(cat /sys/devices/system/cpu/cpu0/cpufreq/scaling_cur_freq) gpu=$(cat $GPU/cur_freq 2>/dev/null) T=$tc" >> $LOG
        [ $(stat -c %s $LOG) -gt 2000000 ] && mv $LOG $LOG.1
        # status LED (milux-led). Plugged in: the charge level as a steady colour, red below LED_RED_PCT (30), yellow
        # below LED_GREEN_PCT (80), dark green, bright green when full or held full by the charge limit. On battery:
        # dark (notifications light it blue, milux-shell); LED_LOW_PCT > 0 adds a red low-battery blip.
        o_lb=$lb; o_cl=$cl; lb=off; cl=off
        if [ "$(cat $CHG/online 2>/dev/null)" = 1 ]; then
            if [ "$st" = Full ] || { [ "$st" != Charging ] && [ "$c" -ge "$HOLD_LO" ]; }; then cl=full
            elif [ "$c" -lt "${LED_RED_PCT:-30}" ]; then cl=red
            elif [ "$c" -lt "${LED_GREEN_PCT:-80}" ]; then cl=yellow
            else cl=green; fi
        elif [ "$c" -le "${LED_LOW_PCT:-0}" ]; then lb=on; fi       # on battery: dark (LED_LOW_PCT=15 for a blip)
        [ "$lb" != "$o_lb" ] && milux-led lowbat $lb
        [ "$cl" != "$o_cl" ] && milux-led charge $cl
        if [ "$v" -lt "$LOW_UV" ] && [ "$st" != "Charging" ] && [ "$(cat $CHG/online 2>/dev/null)" != 1 -o "$(cat $BAT/current_now 2>/dev/null || echo 0)" -lt -300000 ]; then low=$((low + 1)); else low=0; fi
        if [ $low -ge 3 ]; then echo "$(date '+%F %T') LOW BATTERY ($v uV): clean shutdown" >> $LOG; sync; systemctl poweroff; fi
    done ;;
esac
