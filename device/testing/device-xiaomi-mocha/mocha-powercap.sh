#!/bin/bash
# SPDX-License-Identifier: GPL-3.0-or-later
# Copyright (C) 2026 psigod
# mocha-powercap: CPU/GPU clock ceilings for the Mi Pad 1 (mocha).
#  - the power profile (Settings / quick settings, via tuned-ppd) sets the ceiling
#  - launch boost (like Android's): a line "boost" written to /run/mocha-powercap.fifo (milux-home does on an app tap)
#    gives the CPU the whole budget for BOOST_S seconds and pins its minimum to that clock (no ramp from 204 MHz):
#    an app starts ~30 % faster at 2.1 GHz than at 1.2 GHz. The budget and the droop/thermal limits still apply.
#  - UI hint: a line "ui" (milux-home, when the quick panel or Recents opens) gives the GPU the budget for UI_S
#    seconds (gpu priority, the CPU keeps at least C_FLOOR_KHZ) and pins CPU, GPU and memory clocks to those ceilings,
#    so the slide's first frames are composited at full speed. Without it an idle desktop is in cpu priority (the
#    suspended GPU is not busy), which leaves the GPU 252 MHz on battery, and the switch to gpu priority comes 1-4 s
#    later (polling + hold): the whole 0.3 s slide ran at the idle ceiling. An app "boost" wins over it.
#  - video playback hint: a line "video" in the same FIFO (a player sends it every few seconds while it plays
#    hardware-decoded video that needs little CPU/GPU) caps the CPU at VIDEO_CPU_KHZ and the GPU at VIDEO_GPU_HZ for
#    VIDEO_S seconds. ondemand and simple_ondemand jump to the ceiling on every short burst (decode, a frame), and
#    1.7 GHz / 612 MHz bursts at their voltages heat the tablet for work that 1 GHz / 396 MHz does in time.
#  - reactive capping against the battery: a worn cell sags hard under load, so when VDD_BAT droops the clocks
#    step down, and they climb back once it has recovered (like NVIDIA's sysedp reactive capping, in userspace)
#  - heat is the kernel's: step-wise trips on soctherm's CPU sensor (85 C) and the TMP451 diode (80/83/90 C), then
#    soctherm's hardware throttle at 90 C, then the 95 C shutdown
#  - battery health: on battery, every load step (>= 0.4 A within 1 s) gives the pack's internal resistance
#    (-dV/dI on VDD_BAT); the running average goes to /run/mocha-battery-health with the fuel gauge's learned capacity,
#    kept across boots in /var/lib/mocha/battery-health. It re-learns by itself after a battery swap.
#  - predictive budget (NVIDIA's sysedp batmon + dynamic capping, simplified): the current the cell can give before
#    VDD_BAT sags to V_MIN is (OCV - V_MIN) / R, OCV from the state of charge (the vendor's OCV table), R measured as
#    above, plus the charger's input while it is online. The budget goes to the unit that is busy: the GPU while it
#    works and the CPU does not (games), the CPU otherwise; both busy get balanced clocks. Every CPU/GPU pair it picks
#    keeps both units' worst case within the budget, so a sudden load on the other unit is covered too. A healthy
#    cell (~100 mOhm) gets full clocks at almost any charge; a worn one gets what it can carry.
#  - the charger can drop out (its output restarts) and the bq24192 then falls back to 500 mA: power-supply uevents
#    wake this loop at once, so the battery-only budget applies within milliseconds, not at the next poll. The charger's
#    share comes back only once the input has held for P_IN_DELAY s: a dropping input tends to drop again (2026-12-13
#    21:59: back after <1 s, clocks back at 2.1 GHz/852 MHz, dropped again, brownout).
#  - the cell's own limits: OCV is the lower of the vendor table at this charge and what VDD_BAT says (V + I*R); a
#    worn cell's gauge reads 100 % at ~4.1 V, the table says 4.35. And the current is capped at I_MAX_MA: a worn pack
#    (or its protection) cuts out above some current long before VDD_BAT sags to V_MIN (this unit: ~2 A, 2026-12).
# Faster droops are caught in hardware: soctherm OC1 (VDD_SYS comparator, ~3.32 V) and OC4 (INA231 alert).
# Tunables: /etc/mocha/power.conf (shipped, stock defaults), then /etc/mocha/power.conf.d/*.conf (local overrides).
for f in /etc/mocha/power.conf /etc/mocha/power.conf.d/*.conf; do [ -r "$f" ] && . "$f"; done
H=$(ls -d /sys/bus/i2c/devices/1-0040/hwmon/hwmon* 2>/dev/null | head -1)
CPU=/sys/devices/system/cpu/cpufreq/policy0; GPU=/sys/class/devfreq/57000000.gpu; EMC=/sys/class/devfreq/6000c800.actmon
PROF=/etc/tuned/active_profile; LOG=/var/log/mocha-powercap.log
BAT=/sys/class/power_supply/bq27520g4-0; CHG=/sys/class/power_supply/bq24190-charger/online
STATUS=/run/mocha-battery-health; KEEP=/var/lib/mocha/battery-health
V_DROP=${V_DROP:-3420}; V_WARN=${V_WARN:-3480}     # mV on VDD_BAT, just above the hardware alarms (OC4 3.40 V, OC1 VDD_SYS 3.32 V)
# capping levels, lowest first: CPU kHz, GPU Hz
LCPU=(612000 816000 1020000 1224000 1428000 1632000 1734000 1938000 2116500)
LGPU=(252000000 252000000 324000000 396000000 468000000 540000000 612000000 708000000 852000000)
TOP=$(( ${#LCPU[@]} - 1 ))
# worst-case power per clock, mW, measured with curves.sh on the battery (charger input in HIZ, 2026-12-12, 64 %):
# four CPU cores busy (612..1734 MHz measured; 2116 MHz extrapolated with f*V^2, that run was throttled) and the GPU
# busy with gpuprobe (252..540 MHz measured, 708/852 extrapolated). The rest of the tablet: BASE (3.25 W measured idle
# at full brightness). MARGIN % covers unit-to-unit variation.
CF=(612000 816000 1020000 1224000 1428000 1632000 1734000 1938000 2116500)
PCPU=(1200 1680 2160 2700 3240 3990 4300 5300 6500)
GF=(252000000 324000000 396000000 468000000 540000000 612000000 708000000 852000000)
PGPU=(1720 2420 3110 3810 4500 5300 6600 8800)
BASE=${BASE_MW:-3000}; MARGIN=${MARGIN_PCT:-10}
for k in ${!PCPU[@]}; do PCPU[k]=$(( PCPU[k] * (100 + MARGIN) / 100 )); done
for k in ${!PGPU[@]}; do PGPU[k]=$(( PGPU[k] * (100 + MARGIN) / 100 )); done
CTOP=$(( ${#CF[@]} - 1 )); GTOP=$(( ${#GF[@]} - 1 ))
C0=2; for k in ${!CF[@]}; do (( CF[k] <= ${C_FLOOR_KHZ:-1020000} )) && C0=$k; done   # CPU floor while the GPU leads
BALC=(0 1 2 3 4 5 6 7 8); BALG=(0 0 1 2 3 4 5 6 7)   # balanced pairs (CPU, GPU index) = the capping levels below
CPU_BUSY=${CPU_BUSY_PCT:-60}                     # % of all four cores: "the CPU is the busy unit"
# P_IN: what the 5 V input adds while it holds (~1.8 A at ~4.3 V, less the charger's losses); the charger can drop out
V_MIN=${V_MIN:-3450}; P_IN=${P_IN:-5000}; R_MIN=${R_MIN:-100}; R_DEFAULT=${R_DEFAULT:-150}
I_MAX=${I_MAX_MA:-3500}; P_IN_DELAY=${P_IN_DELAY:-10}
IN_MA_FILE=/run/mocha-input-ma; in_ma=3000         # mocha-power: the input limit it set (500 mA on a PC's USB port)
on_since=-1000; OM=0                               # SECONDS when the charger last came online; OCV from VDD_BAT (mV)
STAT=${STAT:-/proc/stat}
OCV_SOC=(0 5 10 20 50 80 100); OCV_MV=(3400 3585 3739 3829 3959 4169 4350)   # tegra124-mocha-sysedp.dtsi
# the loop sleeps in read -t (no fork) on a FIFO: power-supply uevents (udevadm writes them in) and boost requests
UDEV="udevadm monitor --kernel --subsystem-match=power_supply"
FIFO=/run/mocha-powercap.fifo; BOOST_S=${BOOST_S:-6}; boost_until=0; bmin=0
UI_S=${UI_S:-3}; ui_until=0; gmin=0; GMIN=$(cat $GPU/min_freq 2>/dev/null || echo 72000000)
VIDEO_S=${VIDEO_S:-8}; VIDEO_CPU=${VIDEO_CPU_KHZ:-1020000}; VIDEO_GPU=${VIDEO_GPU_HZ:-396000000}; video_until=0
rm -f $FIFO; mkfifo -m 0622 $FIFO                  # anyone may ask for a boost: it stays within the budget
exec {T}<> $FIFO                                   # read-write: no EOF when a writer closes
command -v udevadm > /dev/null && { $UDEV > $FIFO 2>/dev/null & }
CMIN=$(cat $CPU/cpuinfo_min_freq 2>/dev/null || echo 204000)
# Memory clock floor. tegra30-devfreq lets the CPU clock pull the EMC up only once the measured memory traffic is
# >= 16 MHz (avg_dependency_threshold), and at the 12.75 MHz bottom step it can never measure that much: with the
# screen off (no scanout vote) the EMC sat there under full CPU load and the screen took 15 s to come back
# (2026-12-27). 40.8 MHz keeps the coupling working; the difference is a few mW and nothing in LP0.
EMC_MIN=${EMC_MIN:-40800000}; EMC_BOOST=${EMC_BOOST:-396000000}
echo $EMC_MIN > $EMC/min_freq 2>/dev/null
log() { printf '%(%F %T)T %s\n' -1 "$*" >> $LOG; }
lvl=$TOP; ok=0; hold=0; tick=0; bc=100; prof=""; cur=""; step=1; online=""; i=0; v=4000; bmsg=""; ev=0
mode=cpu; want=cpu; wsince=0; util=0; cb0=0; ct0=0; bcap_c=${CF[CTOP]}; bcap_g=${GF[GTOP]}; g=${GF[GTOP]}; blog=0
# Polling adapts to the load (each sensor read is an I2C transfer that wakes the CPUs): every 1 s on the charger;
# on battery 2 s while idle, 0.5 s at light load, 0.1 s under load. Fast droop protection is in hardware (soctherm
# OC1/OC4), and a charger change wakes the loop at once (uevents). The screen alone draws ~0.9 A at full brightness,
# so the thresholds sit above it: at 800 mA the idle desktop polled at 10 Hz (~30 I2C interrupts/s, ~5 % CPU).
FAST_MA=${FAST_MA:-1500}; IDLE_MA=${IDLE_MA:-1100}       # battery current (mA): fast above FAST_MA, idle below IDLE_MA
FAST_UTIL=${FAST_UTIL_PCT:-30}; IDLE_UTIL=${IDLE_UTIL_PCT:-10}   # CPU load, % of all four cores
due() { (( prev / $1 != tick / $1 )); }            # crossed a multiple of $1 ticks (0.1 s) this loop
# battery health: last 10 samples (1 s) of V/I, running resistance average R (mOhm) over N load steps
declare -a HV HI; R=0; N=0; mkdir -p ${KEEP%/*}
[ -r $KEEP ] && read -r R N _ < $KEEP
health() {
    local v="unknown" full design cyc
    (( N >= 5 )) && { v=good; (( R >= 120 )) && v=aging; (( R >= 200 )) && v=worn; }
    read -r full < $BAT/charge_full 2>/dev/null; read -r design < $BAT/charge_full_design 2>/dev/null; read -r cyc < $BAT/cycle_count 2>/dev/null
    printf 'battery: %s\ninternal resistance: %d mOhm (pack + wiring, %d load steps; good < 120, aging < 200, worn above)\n' $v $R $N > $STATUS
    printf 'learned capacity: %d mAh of %d mAh design, %d cycles (fuel gauge)\nupdated: %(%F %T)T\n' $((full/1000)) $((design/1000)) $cyc -1 >> $STATUS
    echo "$R $N" > $KEEP
}
health
busy() {     # sets want: cpu | gpu | bal, from CPU utilisation (/proc/stat) and the GPU clock simple_ondemand picked
    local _ u n sy id io irq si st cb ct gc
    read -r _ u n sy id io irq si st _ < $STAT
    cb=$((u + n + sy + irq + si + st)); ct=$((cb + id + io))
    (( ct - ct0 >= 40 )) && { util=$(( (cb - cb0) * 100 / (ct - ct0) )); cb0=$cb; ct0=$ct; }   # >= 0.1 s of 4 CPUs
    local gm gb=0 cbz=0 th=396000000
    read -r gc < $GPU/cur_freq 2>/dev/null || gc=0
    # a runtime-suspended GPU (power-gated when idle) keeps reporting the clock it last ran at: idle, not busy
    # (otherwise an idle desktop after any GPU burst counted as "gpu busy" and flip-flopped the ceilings)
    { read -r grs < $GPU/device/power/runtime_status; } 2>/dev/null || grs=active
    [ "$grs" = active ] || gc=0
    read -r gm < $GPU/max_freq 2>/dev/null || gm=$g               # effective ceiling: ours, or lower under thermal capping
    (( gm < th )) && th=$gm                                       # a GPU capped low is busy when pinned at its cap
    (( gc >= th && gc > 72000000 )) && gb=1
    (( util >= CPU_BUSY )) && cbz=1
    local w=cpu; (( gb && !cbz )) && w=gpu; (( gb && cbz )) && w=bal
    [ "$w" != "$want" ] && { want=$w; wsince=$tick; }
    (( tick - wsince >= 5 )) && mode=$want                        # held for 0.5 s
}
rres() { local r=$R; (( N < 5 )) && r=$R_DEFAULT; (( r < R_MIN )) && r=$R_MIN; echo $r; }
budget() {   # sets bcap_c, bcap_g: what the cell (and the charger) can carry now, given to the busy unit
    local k o r im pb av ci gi x
    o=${OCV_MV[6]}
    for k in 1 2 3 4 5 6; do
        if (( bc <= OCV_SOC[k] )); then
            o=$(( OCV_MV[k-1] + (OCV_MV[k] - OCV_MV[k-1]) * (bc - OCV_SOC[k-1]) / (OCV_SOC[k] - OCV_SOC[k-1]) )); break
        fi
    done
    (( OM > 0 && OM < o )) && o=$OM                               # the cell as measured, if lower than the table
    r=$RR
    im=$(( (o - V_MIN) * 1000 / r )); (( im < 0 )) && im=0; (( im > I_MAX )) && im=$I_MAX
    pb=$(( V_MIN * im / 1000 ))
    if [ "$online" = 1 ] && (( SECONDS - on_since >= P_IN_DELAY )); then
        pi=$(( in_ma * 4300 * 85 / 100000 )); (( pi > P_IN )) && pi=$P_IN   # input limit x ~4.3 V x 85 %
        pb=$((pb + pi))
    fi
    av=$((pb - BASE))
    case $mode in
    gpu)    x=$((av - PCPU[C0])); for (( gi = GTOP; gi > 0; gi-- )); do (( PGPU[gi] <= x )) && break; done
            x=$((av - PGPU[gi])); for (( ci = CTOP; ci > 0; ci-- )); do (( PCPU[ci] <= x )) && break; done ;;
    cpu)    x=$((av - PGPU[0])); for (( ci = CTOP; ci > 0; ci-- )); do (( PCPU[ci] <= x )) && break; done
            x=$((av - PCPU[ci])); for (( gi = GTOP; gi > 0; gi-- )); do (( PGPU[gi] <= x )) && break; done ;;
    *)      for (( k = TOP; k > 0; k-- )); do (( PCPU[BALC[k]] + PGPU[BALG[k]] <= av )) && break; done
            ci=${BALC[k]}; gi=${BALG[k]} ;;
    esac
    bcap_c=${CF[ci]}; bcap_g=${GF[gi]}
    if [ "$bc $online $mode $ci $gi" != "$bmsg" ] && { (( tick - blog >= 50 )) || [ "${bmsg#* }" = "${bmsg}" ] || [ "${bmsg#$bc $online }" = "$bmsg" ]; }; then
        bmsg="$bc $online $mode $ci $gi"; blog=$tick
        log "budget: $bc % (OCV $o mV), R $r mOhm, charger ${online:-?}: $pb mW, $mode busy (CPU $util %) -> CPU $((CF[ci]/1000)) MHz, GPU $((GF[gi]/1000000)) MHz"
    fi
}
RR=$(rres)
while :; do
    case $step in 1) t=0.1 ;; 5) t=0.5 ;; 20) t=2 ;; *) t=1 ;; esac
    prev=$tick
    if read -t $t -u $T line; then
        case $line in
            boost*) (( EPOCHSECONDS >= boost_until )) && log "boost ${BOOST_S} s"; boost_until=$((EPOCHSECONDS + BOOST_S)) ;;
            ui*) ui_until=$((EPOCHSECONDS + UI_S)) ;;
            video*) (( EPOCHSECONDS >= video_until )) && log "video playback: CPU <= $((VIDEO_CPU/1000)) MHz, GPU <= $((VIDEO_GPU/1000000)) MHz"
                    video_until=$((EPOCHSECONDS + VIDEO_S)) ;;
            *) ev=1 ;;                                # a power-supply uevent (charger in or out): act now
        esac
    elif (( $? <= 128 )); then exec {T}<&-; exec {T}<> <(:); log "uevent monitor gone: polling only"
    else tick=$((tick + step)); fi
    boosting=0; (( EPOCHSECONDS < boost_until )) && boosting=1
    uiing=0; (( EPOCHSECONDS < ui_until && !boosting )) && uiing=1
    pc=0
    if due 10 || [ -z "$online" ] || (( ev )); then             # a bq24190 register read: once a second, or now
        o0=$online; read -r online < $CHG; ev=0
        [ -n "$o0" ] && [ "$online" != "$o0" ] && { pc=1; log "charger $o0 -> $online (V $v mV, I $i mA)"; }
        [ "$online" = 1 ] && [ "$o0" = 0 ] && on_since=$SECONDS
    fi
    if due 20 || (( prev == 0 || pc )); then         # every 2 s and on charger changes: profile
        # no tuned (or not started yet): no profile file, so balanced, quietly (a redirection's own error is not
        # covered by a 2>/dev/null after it: it went to the journal every 2 s)
        { read -r p < $PROF; } 2>/dev/null || p=balanced
        { read -r in_ma < $IN_MA_FILE; } 2>/dev/null || in_ma=3000
        case "$p" in
            # GPU up to 852 MHz like the vendor kernel: the kernel's thermal zones (on-die GPU sensor 81 C and TMP451
            # 80 C -> 708 MHz, 83 C -> GPU down to 396 MHz, 90 C hard cap, soctherm hardware throttle at 90 C) hold
            # it below the 95 C shutdown under any load (300 s steady GPU load: 86 C peak)
            # CPU 2.1 GHz on the charger (single-thread work +22 %; all-core load is held by the kernel's 85/88 C
            # trips on the CPU sensor). On battery 1.73 GHz: four cores at 2.1 GHz draw more than a worn cell holds
            # the budget below decides what the battery can carry
            throughput-performance*|performance*) PC=2116500; PG=852000000 ;;
            powersave*)                           PC=1020000; PG=396000000 ;;
            *)                                    PC=1734000; PG=612000000 ;;
        esac
        [ "$p $PC" != "$prof" ] && { prof="$p $PC"; log "profile $p: ceiling CPU $((PC/1000)) MHz, GPU $((PG/1000000)) MHz"; }
    fi
    if [ -n "$H" ] && read -r v < $H/in1_input 2>/dev/null; then
        read -r i < $H/curr1_input
        om=$(( v - i * RR / 1000 )); (( OM == 0 )) && OM=$om || OM=$(( (OM * 15 + om) / 16 ))   # OCV, ~1.6 s average
        k=$((tick % 10)); ov=${HV[$k]}; oi=${HI[$k]}; HV[$k]=$v; HI[$k]=$i
        if [ "$online" = 0 ] && [ -n "$oi" ] && (( step == 1 )); then   # 1 s ago vs now, on battery, fast mode
            di=$((i - oi)); (( di < 0 )) && adi=$((-di)) || adi=$di
            if (( adi >= 400 )); then
                r=$(( (ov - v) * 1000 / -di ))                  # mV / mA -> mOhm; V falls as discharge rises
                if (( r > 20 && r < 2000 )); then
                    (( N == 0 )) && R=$r || R=$(( (R * 7 + r) / 8 )); N=$((N + 1))
                    (( N % 10 == 1 )) && log "battery resistance $R mOhm ($N load steps)"
                fi
                for j in 0 1 2 3 4 5 6 7 8 9; do HI[$j]=$i; HV[$j]=$v; done   # one estimate per step
            fi
        fi
        if (( v < V_DROP )); then
            (( lvl > 0 )) && { lvl=$(( lvl > 1 ? lvl - 2 : 0 )); log "droop $v mV: level $lvl"; }
            ok=0; hold=30
        elif (( v < V_WARN )); then ok=0
        else
            (( hold > 0 )) && hold=$((hold - 1))
            ok=$((ok + 1))
            (( ok >= 10 && hold == 0 && lvl < TOP )) && { lvl=$((lvl + 1)); ok=0; }
        fi
    fi
    if due 100 || (( prev == 0 )); then read -r bc < $BAT/capacity 2>/dev/null || bc=100; fi
    due 100 && RR=$(rres)                                         # every 10 s
    busy; (( boosting )) && mode=cpu; (( uiing )) && mode=gpu; budget   # boost: the CPU gets the budget; ui: the GPU
    c=${LCPU[$lvl]}; g=${LGPU[$lvl]}                              # reactive capping on droop
    (( c > bcap_c )) && c=$bcap_c; (( g > bcap_g )) && g=$bcap_g
    (( c > PC )) && c=$PC; (( g > PG )) && g=$PG
    # video playback hint (a boost, e.g. an app launched over the video, wins)
    if (( EPOCHSECONDS < video_until && !boosting && !uiing )); then (( c > VIDEO_CPU )) && c=$VIDEO_CPU; (( g > VIDEO_GPU )) && g=$VIDEO_GPU; fi
    # mocha-charge-gate holds a nearly empty battery at a low CPU clock until the desktop may start
    [ -r /run/mocha-charge-gate ] && { read -r gc < /run/mocha-charge-gate; (( c > gc )) && c=$gc; }
    if [ "$c $g" != "$cur" ]; then
        (( c < bmin )) && { echo $CMIN > $CPU/scaling_min_freq 2>/dev/null; echo $EMC_MIN > $EMC/min_freq 2>/dev/null; bmin=0; }   # min never above max
        (( g < gmin )) && { echo $GMIN > $GPU/min_freq 2>/dev/null; gmin=0; }
        echo $c > $CPU/scaling_max_freq 2>/dev/null
        echo $g > $GPU/max_freq 2>/dev/null
        cur="$c $g"
    fi
    # boost: the CPU starts at its ceiling at once (ondemand would ramp from 204 MHz); afterwards back to the minimum
    # and the memory clock with it: actmon would take a while to follow from the screen-off floor
    # ui: the GPU too (simple_ondemand would start the slide at whatever clock it last had)
    if (( uiing )); then (( gmin != g )) && { echo $g > $GPU/min_freq 2>/dev/null; gmin=$g; }
    elif (( gmin )); then echo $GMIN > $GPU/min_freq 2>/dev/null; gmin=0; fi
    if (( boosting || uiing )); then (( bmin != c )) && { echo $c > $CPU/scaling_min_freq 2>/dev/null; echo $EMC_BOOST > $EMC/min_freq 2>/dev/null; bmin=$c; }
    elif (( bmin )); then echo $CMIN > $CPU/scaling_min_freq 2>/dev/null; echo $EMC_MIN > $EMC/min_freq 2>/dev/null; bmin=0; fi
    due 600 && health                                     # every minute
    due 3000 && [ $(stat -c %s $LOG 2>/dev/null || echo 0) -gt 1000000 ] && mv $LOG $LOG.1
    # next poll interval; the 1 s V/I ring for the resistance estimate restarts whenever fast mode starts
    if [ "$online" = 1 ]; then n=10
    elif (( -i >= FAST_MA || util >= FAST_UTIL || v < V_WARN + 100 || lvl < TOP || hold > 0 )); then n=1
    elif (( -i < IDLE_MA && util < IDLE_UTIL )); then n=20
    else n=5; fi
    (( boosting || uiing )) && n=1                      # follow the boost closely (and end it on time)
    (( n == 1 && step != 1 )) && { HV=(); HI=(); }
    step=$n
done
