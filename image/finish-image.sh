#!/bin/sh
# SPDX-License-Identifier: GPL-3.0-or-later
# Copyright (C) 2026 psigod
# finish-image.sh DIR STAMP: on your computer, after the .simg files and raw.sha256/simg.sha256 from the build
# host are in DIR. Checks the sparse images, expands them to raw (sparse files on disk), checks the raw hashes
# the server computed, and writes the gzip copies for the TWRP dd path plus SHA256SUMS.
set -eu
D=$1
S=${2:?usage: finish-image.sh DIR STAMP}
cd "$D"
sha256sum -c simg.sha256
for p in boot root; do
	[ -e milux-$p-$S.img ] || simg2img milux-$p-$S.simg milux-$p-$S.img
done
sha256sum -c raw.sha256
for p in boot root; do
	[ -e milux-$p-$S.img.gz ] || gzip -1 -c milux-$p-$S.img > milux-$p-$S.img.gz
done
{
	cat raw.sha256
	cat simg.sha256
	sha256sum milux-boot-$S.img.gz milux-root-$S.img.gz
} > SHA256SUMS
cat SHA256SUMS
