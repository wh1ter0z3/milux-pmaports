#!/bin/sh
# SPDX-License-Identifier: GPL-3.0-or-later
# Copyright (C) 2026 psigod
# gen-pins.sh APKBUILD: rewrite milux-pins' conflict list from the MiLux builds in pmbootstrap's local repository
# and the current Alpine edge / postmarketOS indexes (run on the build host before building milux-pins).
# The pkgrel is bumped only when the list changed. Prints the new list.
set -eu
HERE=$(cd "$(dirname "$0")" && pwd)
AB=${1:?usage: gen-pins.sh path/to/milux-pins/APKBUILD}
ARCH=armv7
PKGDIR=${PKGDIR:-$HOME/.local/var/pmbootstrap/packages/edge/$ARCH}
T=$(mktemp -d)
trap 'rm -rf "$T"' EXIT
n=0
for u in https://dl-cdn.alpinelinux.org/alpine/edge/main https://dl-cdn.alpinelinux.org/alpine/edge/community \
	https://dl-cdn.alpinelinux.org/alpine/edge/testing https://mirror.postmarketos.org/postmarketos/master \
	https://mirror.postmarketos.org/postmarketos/extra-repos/systemd/master; do
	n=$((n + 1))
	curl -4 -sSfL --connect-timeout 10 --retry 3 -o "$T/$n.tar.gz" "$u/$ARCH/APKINDEX.tar.gz"
done
python3 "$HERE/milux-repo-tool.py" pins "$PKGDIR" "$HERE/origins.list" "$T"/*.tar.gz > "$T/pins"
[ -s "$T/pins" ] || { echo "gen-pins: empty list" >&2; exit 1; }

# the block between "depends=\"" and the closing quote is ours
old=$(sed -n '/^depends="/,/"$/p' "$AB" | sed -n 's/^	\(!.*\)/\1/p' | sort)
new=$(sort "$T/pins")
if [ "$old" != "$new" ]; then
	{
		sed '/^depends="/,$d' "$AB"
		echo 'depends="'
		sed 's/^/	/' "$T/pins"
		echo '	"'
		sed '1,/^depends="/d' "$AB" | sed '0,/"$/d'
	} > "$T/APKBUILD"
	rel=$(sed -n 's/^pkgrel=//p' "$AB")
	sed -i "s/^pkgrel=.*/pkgrel=$((rel + 1))/" "$T/APKBUILD"
	cp "$T/APKBUILD" "$AB"
	echo "gen-pins: list changed, pkgrel $((rel + 1))" >&2
fi
cat "$T/pins"
