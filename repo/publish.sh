#!/bin/sh
# SPDX-License-Identifier: GPL-3.0-or-later
# Copyright (C) 2026 psigod
# publish.sh [--push]: put the built repository on GitHub Pages (repository wh1ter0z3/milux-repo, branch gh-pages).
#
# Without --push it only prepares: fetches the tree from the build host into $WORK, makes ONE fresh commit on an
# orphan gh-pages branch (no history: the site holds only the current packages, so the git repository stays small)
# and prints what would be pushed. With --push it force-pushes that commit. Nothing private is published: the tree
# holds packages, the signed index, the PUBLIC key, index.html and milux.list (build-repo.sh never copies the
# private key there; this script refuses to publish any file that looks like one).
#
# One-time setup by the owner (not done by this script): create the public GitHub repository wh1ter0z3/milux-repo
# and enable Pages from the gh-pages branch (Settings > Pages). The site is then
#   https://wh1ter0z3.github.io/milux-repo/          (milux.list: ${milux_mirror}/edge)
# Limits: GitHub Pages sites up to 1 GB, single files under 100 MB (the kernel package is ~29 MB).
set -eu
BUILD_HOST=${BUILD_HOST:-oci}
WORK=${WORK:-$HOME/milux-repo-publish}
REMOTE=${REMOTE:-https://github.com/wh1ter0z3/milux-repo.git}
mkdir -p "$WORK"
rsync -a --delete --exclude .git --exclude "*.old" "$BUILD_HOST:milux-repo/site/" "$WORK/"   # not the previous tree build-repo.sh keeps
cd "$WORK"
if find . -path ./.git -prune -o -type f -print | xargs grep -l "PRIVATE KEY" 2>/dev/null | grep -q .; then
	echo "publish: a private key is in the tree, refusing" >&2
	exit 1
fi
[ -d .git ] || git init -q
git checkout -q --orphan gh-pages-new
git add -A
git -c user.name=psigod -c "user.email=@psigod:tchncs.de" commit -q -m "MiLux repository $(date -u +%Y-%m-%d)"
git branch -D gh-pages >/dev/null 2>&1 || true
git branch -m gh-pages
echo "publish: $(git ls-files | wc -l) files, $(du -sh --exclude=.git . | cut -f1) -> $REMOTE (gh-pages)"
if [ "${1:-}" = --push ]; then
	git push --force "$REMOTE" gh-pages
	git gc -q --prune=now
else
	echo "publish: dry run; to publish:  $0 --push"
fi
