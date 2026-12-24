#!/bin/sh
# SPDX-License-Identifier: GPL-3.0-or-later
# Copyright (C) 2026 psigod
# build-repo.sh: assemble the signed MiLux apk repository from the packages pmbootstrap built (run on the build
# host, OCI). Nothing is uploaded: the result is a directory that publish.sh (or any static web server) serves.
#
#   1. collect: the newest package of every MiLux origin (origins.list) from pmbootstrap's local repository
#   2. re-sign each package with the MiLux key (pmbootstrap signs with its local throw-away key)
#   3. index: apk index -> APKINDEX.tar.gz, verified against the MiLux public key only
#   4. sign the index with the MiLux key
#   5. swap the new tree in atomically; the public key and a small index.html go to the top
#
# Layout (what /lib/apk/repositories.d/milux.list points at):  $OUT/edge/armv7/{APKINDEX.tar.gz,*.apk}
#
# Environment: PKGDIR (pmbootstrap packages, default ~/.local/var/pmbootstrap/packages/edge/armv7),
#   OUT (default ~/milux-repo/site), MILUX_REPO_KEY (private key, default ~/.milux-repo-key/milux-*.rsa),
#   APK (default pmbootstrap's apk.static).
set -eu
HERE=$(cd "$(dirname "$0")" && pwd)
ARCH=armv7
PKGDIR=${PKGDIR:-$HOME/.local/var/pmbootstrap/packages/edge/$ARCH}
OUT=${OUT:-$HOME/milux-repo/site}
APK=${APK:-$HOME/.local/var/pmbootstrap/apk.static}
export APK
KEY=${MILUX_REPO_KEY:-$(ls "$HOME"/.milux-repo-key/milux-*.rsa 2>/dev/null | head -n 1)}
[ -r "$KEY" ] || { echo "build-repo: no private key (MILUX_REPO_KEY)" >&2; exit 1; }
[ -r "$KEY.pub" ] || { echo "build-repo: $KEY.pub missing" >&2; exit 1; }
KEYNAME=$(basename "$KEY")

NEW=$OUT/edge/$ARCH.new
rm -rf "$NEW"
mkdir -p "$NEW"
python3 "$HERE/milux-repo-tool.py" select "$PKGDIR" "$HERE/origins.list" > "$NEW/.files"
[ -s "$NEW/.files" ] || { echo "build-repo: no packages selected" >&2; exit 1; }
while read -r f; do cp -p "$PKGDIR/$f" "$NEW/"; done < "$NEW/.files"
echo "build-repo: $(wc -l < "$NEW/.files") packages"

python3 "$HERE/apk-sign.py" package "$KEY" "$NEW"/*.apk

# the index is built and checked with only the MiLux public key trusted: a package that is not signed by it fails
KD=$(mktemp -d)
trap 'rm -rf "$KD"' EXIT
cp "$KEY.pub" "$KD/"
( cd "$NEW" && "$APK" index --no-warnings --keys-dir "$KD" --rewrite-arch "$ARCH" \
	-d "MiLux edge $(date -u +%Y-%m-%d)" -o APKINDEX.tar.gz ./*.apk )
python3 "$HERE/apk-sign.py" index "$KEY" "$NEW/APKINDEX.tar.gz"
"$APK" verify --keys-dir "$KD" "$NEW/APKINDEX.tar.gz" "$NEW"/*.apk > "$NEW/.verify" 2>&1 ||
	{ cat "$NEW/.verify" >&2; echo "build-repo: verification failed" >&2; exit 1; }
rm -f "$NEW/.files" "$NEW/.verify"

# swap in (the old tree is kept as $ARCH.old until the next run)
rm -rf "$OUT/edge/$ARCH.old"
[ -d "$OUT/edge/$ARCH" ] && mv "$OUT/edge/$ARCH" "$OUT/edge/$ARCH.old"
mv "$NEW" "$OUT/edge/$ARCH"
install -m 644 "$KEY.pub" "$OUT/$KEYNAME.pub"
install -m 644 "$HERE/../milux/milux-repo/milux.list" "$OUT/milux.list" 2>/dev/null || true

{
	echo '<!doctype html><meta charset="utf-8"><meta name="viewport" content="width=device-width">'
	echo '<title>MiLux packages</title><style>body{font:15px/1.5 sans-serif;max-width:760px;margin:2em auto;padding:0 16px}'
	echo 'td{padding:2px 12px 2px 0}</style><h1>MiLux package repository</h1>'
	echo "<p>apk repository for MiLux on the Xiaomi Mi Pad 1 (armv7), signed with <a href=\"$KEYNAME.pub\">$KEYNAME.pub</a>."
	echo ' On MiLux it is already set up (package <code>milux-repo</code>); Settings &gt; Software update and MiLux Store use it.</p>'
	echo "<p>Updated $(date -u '+%Y-%m-%d %H:%M UTC').</p><table>"
	python3 "$HERE/milux-repo-tool.py" list "$OUT/edge/$ARCH/APKINDEX.tar.gz" | sort |
		while read -r n v s; do echo "<tr><td><a href=\"edge/$ARCH/$n-$v.apk\">$n</a></td><td>$v</td><td>$((s / 1024)) KiB</td></tr>"; done
	echo '</table>'
} > "$OUT/index.html"
touch "$OUT/.nojekyll"
du -sh "$OUT/edge/$ARCH" | sed 's/^/build-repo: /'
