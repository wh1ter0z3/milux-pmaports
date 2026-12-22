#!/bin/sh
# SPDX-License-Identifier: GPL-3.0-or-later
# Copyright (C) 2026 psigod
# Mi Pad 1 (Wi-Fi only, no modem, no printing): drop Nura's phone and desktop extras. Safe to run again.
# Run on the tablet as the desktop user (uses sudo).
set -e
# phone apps (no modem) and printing: optional extras in /etc/apk/world, so they can go
sudo apk del -q calls chatty vvmplayer cups 2>/dev/null || true
for n in gnome-calls chatty vvmplayer vvmd; do for p in $(pgrep -x "$n"); do kill "$p" 2>/dev/null || true; done; done
# required by the base UI packages, so switch them off: modem manager and mDNS/network discovery
sudo systemctl disable --now ModemManager.service avahi-daemon.service avahi-daemon.socket 2>/dev/null || true
sudo systemctl mask ModemManager.service avahi-daemon.service avahi-daemon.socket
# firmware updates (LVFS) have nothing for this tablet
sudo systemctl mask fwupd.service fwupd-refresh.timer 2>/dev/null || true
# GNOME settings-daemon parts with nothing to do here (Color stays: it runs Night Light)
for g in PrintNotifications Smartcard Sharing UsbProtection Wwan Wacom; do
  sudo systemctl --global mask "org.gnome.SettingsDaemon.$g.service" 2>/dev/null || true
done
# no online accounts: keep goa-daemon from being D-Bus activated, and its gvfs volume monitor from starting
sudo mkdir -p /usr/local/share/dbus-1/services
printf '[D-BUS Service]\nName=org.gnome.OnlineAccounts\nExec=/bin/false\n' | sudo tee /usr/local/share/dbus-1/services/org.gnome.OnlineAccounts.service >/dev/null
printf '[D-BUS Service]\nName=org.gnome.Identity\nExec=/bin/false\n' | sudo tee /usr/local/share/dbus-1/services/org.gnome.Identity.service >/dev/null
sudo systemctl --global mask gvfs-goa-volume-monitor.service
for n in fwupd goa-daemon goa-identity-se gsd-print-notif gsd-printer gsd-smartcard gsd-sharing gsd-usb-protect gsd-wwan; do
  for p in $(pgrep -x "$n"); do kill "$p" 2>/dev/null || true; done
done
echo "trimmed; log out and back in (or reboot) for the session part to take full effect"
