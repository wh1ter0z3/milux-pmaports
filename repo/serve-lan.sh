#!/bin/sh
# SPDX-License-Identifier: GPL-3.0-or-later
# Copyright (C) 2026 psigod
# serve-lan.sh [DIR] [PORT]: test the repository before publishing: fetch the built tree from the build host and
# serve it over HTTP on the LAN (the tablet reaches the laptop through the phone hotspot). Large packages are left
# out unless FULL=1 (apk update and small test installs need only the index and the small packages).
# On the tablet (as root), point milux.list at it, then refresh:
#   echo 'set milux_mirror=http://LAPTOP-IP:PORT' > /etc/apk/repositories.d/00-milux-mirror.list
#   apk update && apk upgrade --simulate
# Remove /etc/apk/repositories.d/00-milux-mirror.list afterwards.
set -eu
DIR=${1:-$HOME/milux-repo-test}
PORT=${2:-8080}
BUILD_HOST=${BUILD_HOST:-oci}
mkdir -p "$DIR"
if [ "${FULL:-0}" = 1 ]; then rsync -a --delete "$BUILD_HOST:milux-repo/site/" "$DIR/"
else rsync -a --delete --max-size=1m "$BUILD_HOST:milux-repo/site/" "$DIR/"; fi
echo "serve-lan: http://$(ip -4 -o route get 1.1.1.1 | sed -n 's/.* src \([0-9.]*\).*/\1/p'):$PORT/  (Ctrl-C stops)"
cd "$DIR" && exec python3 -m http.server "$PORT" --bind 0.0.0.0
