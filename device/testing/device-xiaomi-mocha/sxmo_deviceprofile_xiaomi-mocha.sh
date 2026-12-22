#!/bin/sh
# SPDX-License-Identifier: GPL-3.0-or-later
# Copyright (C) 2026 psigod
# Xiaomi Mi Pad 1 (mocha): power and volume keys are one gpio-keys device
export SXMO_POWER_BUTTON="1:1:gpio-keys"
export SXMO_VOLUME_BUTTON="1:1:gpio-keys"
export SXMO_SWAY_SCALE="2"
export SXMO_NO_MODEM=1
export SXMO_VIBRATE_DEV="/dev/input/by-path/platform-7000c000.i2c-event"   # drv260x haptics
