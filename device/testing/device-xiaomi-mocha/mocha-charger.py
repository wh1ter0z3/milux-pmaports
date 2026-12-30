#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
# Copyright (C) 2026 psigod
# mocha-charger: the Mi Pad 1's charger mode, before the desktop starts (runs after mocha-power, before greetd).
#
#  - switched on by plugging in a charger (U-Boot passes the stock bootloader's androidboot.mode=charger on as
#    mocha.bootmode=charger): a charging screen at any battery level, like stock Android. The screen goes off after
#    SCREEN_S; a short press of the power key wakes it, a long press (LONG_S) starts the desktop; unplugging the
#    charger powers the tablet off.
#  - switched on with the power key below MIN_PCT: the worn cell cannot carry the desktop's load spike (it browned
#    out ~30 s into each boot), so charge first and start the desktop at START_PCT; without a charger, power off.
# The screen is drawn by the milux Plymouth theme ("plymouth update --status=charger:<pct>:<on>").
# While it runs, the CPU is held at 612 MHz (mocha-powercap honours /run/mocha-charge-gate).
import fcntl, glob, os, select, struct, subprocess, sys, time

BAT = "/sys/class/power_supply/bq27520g4-0"
CHG = "/sys/class/power_supply/bq24190-charger"
CPU = "/sys/devices/system/cpu/cpufreq/policy0/scaling_max_freq"
FLAG = "/run/mocha-charge-gate"
LOG = "/var/log/mocha-power.log"
MIN_PCT = int(os.environ.get("MIN_PCT", 10))
START_PCT = int(os.environ.get("START_PCT", 15))
SCREEN_S, LONG_S = 15, 1.5
KEY_POWER, EV_KEY = 116, 1


def rd(path, default=""):
    try:
        with open(path) as f:
            return f.read().strip()
    except OSError:
        return default


def wr(path, value):
    try:
        with open(path, "w") as f:
            f.write(str(value))
    except OSError:
        pass


def log(msg):
    with open(LOG, "a") as f:
        f.write(time.strftime("%Y-%m-%d %H:%M:%S ") + "charger: " + msg + "\n")
    wr("/dev/kmsg", "mocha-charger: " + msg + "\n")


def battery():
    return (int(rd(BAT + "/capacity", "100") or 100), int(rd(BAT + "/voltage_now", "4000000") or 4000000),
            rd(CHG + "/online", "0") == "1")


def plymouth(*args):
    return subprocess.run(["plymouth", *args], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL).returncode == 0


def show(pct, on, msg):
    # the charging screen is Plymouth's (milux theme); without Plymouth nothing is drawn: no text on the console
    if plymouth("--ping"):
        plymouth("update", "--status=charger:%d:%d" % (pct, on))
        plymouth("display-message", "--text=" + msg)


def power_key_devices():
    """event devices whose KEY bitmap has KEY_POWER (gpio-keys, the PMIC's power button)"""
    devs, name, handlers, keys = [], "", [], ""
    for line in rd("/proc/bus/input/devices").splitlines() + [""]:
        if line.startswith("N: Name="):
            name = line[8:].strip('"')
        elif line.startswith("H: Handlers="):
            handlers = line[12:].split()
        elif line.startswith("B: KEY="):
            keys = line[7:]
        elif not line.strip():
            words = keys.split()
            bit = KEY_POWER
            # the bitmap is printed as hex longs, most significant first; long size is 32 bits on armv7
            idx = len(words) - 1 - bit // 32
            if words and 0 <= idx < len(words) and int(words[idx], 16) >> (bit % 32) & 1:
                devs += ["/dev/input/" + h for h in handlers if h.startswith("event")]
            name, handlers, keys = "", [], ""
    return devs


class Screen:
    def __init__(self):
        self.lights = [b for b in glob.glob("/sys/class/backlight/*")]
        self.saved = {b: rd(b + "/brightness") for b in self.lights}
        self.on_until = 0
        self.wake()

    def wake(self):
        for b in self.lights:
            wr(b + "/bl_power", 0)
            wr(b + "/brightness", max(1, int(int(rd(b + "/max_brightness", "100")) * 0.4)))
        self.on_until = time.monotonic() + SCREEN_S

    def tick(self):
        if self.on_until and time.monotonic() > self.on_until:
            for b in self.lights:
                wr(b + "/brightness", 0)
                wr(b + "/bl_power", 4)
            self.on_until = 0

    def restore(self):
        for b, v in self.saved.items():
            wr(b + "/bl_power", 0)
            wr(b + "/brightness", v)


def main():
    charger_boot = "mocha.bootmode=charger" in rd("/proc/cmdline").split()
    pct, uv, online = battery()
    if not charger_boot and pct >= MIN_PCT:
        return 0
    mode = "charger" if charger_boot else "gate"
    # a normal boot has no Plymouth (milux-plymouth-charger-only.conf): the low-battery screen starts it
    if mode == "gate" and not plymouth("--ping"):
        subprocess.run(["plymouthd", "--mode=boot"], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        plymouth("show-splash")
    log("%s mode at %d%% (%d uV), charger %s" % (mode, pct, uv, "on" if online else "off"))

    old_cpu = rd(CPU)
    wr(FLAG, 612000)
    wr(CPU, 612000)
    screen = Screen()
    keys = []
    for path in power_key_devices():
        try:
            keys.append(os.open(path, os.O_RDONLY | os.O_NONBLOCK))
        except OSError:
            pass
    ev = struct.Struct("llHHi")      # struct input_event on 32-bit ARM: timeval (2 longs), type, code, value
    pressed_at, unplugged_at, last_show = 0, 0, 0
    result = "desktop"

    while True:
        pct, uv, online = battery()
        now = time.monotonic()
        if mode == "charger":
            msg = "Hold the power key to start" if online else "Charger removed: powering off"
        else:
            msg = ("Battery low: starting at %d %%" % START_PCT if online
                   else "Battery empty: connect the charger")
        if now - last_show >= 2:
            show(pct, int(online and pct < 100), msg)
            last_show = now

        if mode == "gate" and pct >= START_PCT:
            log("battery at %d%%: starting the desktop" % pct)
            break
        if not online:
            unplugged_at = unplugged_at or now
            if now - unplugged_at >= (5 if mode == "charger" else 20):
                result = "poweroff"
                break
        else:
            unplugged_at = 0

        r, _, _ = select.select(keys, [], [], 0.5)
        for fd in r:
            try:
                data = os.read(fd, ev.size * 16)
            except OSError:
                continue
            for i in range(0, len(data) - ev.size + 1, ev.size):
                _, _, typ, code, value = ev.unpack_from(data, i)
                if typ != EV_KEY or code != KEY_POWER:
                    continue
                if value == 1:
                    pressed_at = time.monotonic()
                    screen.wake()
                elif value == 0:
                    pressed_at = 0
        if pressed_at and time.monotonic() - pressed_at >= LONG_S:
            if mode == "charger" or pct >= 3:
                log("power key held at %d%%: starting the desktop" % pct)
                break
            pressed_at = 0
            screen.wake()
        screen.tick()

    for fd in keys:
        os.close(fd)
    if result == "poweroff":
        log("no charger at %d%% (%d uV): powering off" % (pct, uv))
        show(pct, 0, "Powering off.")
        subprocess.run(["sync"])
        subprocess.run(["systemctl", "poweroff"])
        return 0
    try:
        os.unlink(FLAG)
    except OSError:
        pass
    wr(CPU, old_cpu)
    screen.restore()
    if plymouth("--ping"):
        plymouth("display-message", "--text=")
        plymouth("update", "--status=boot")
    return 0


if __name__ == "__main__":
    sys.exit(main())
