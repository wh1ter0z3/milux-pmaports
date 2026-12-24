#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
# Copyright (C) 2026 psigod
"""milux-repo-tool.py: helpers for build-repo.sh and gen-pins.sh (run on the build host).

  select PKGDIR ORIGINS.list            the newest package file of every package built from a MiLux origin
                                        (-dbg packages left out), one file name per line
  pins PKGDIR ORIGINS.list INDEX...     the milux-pins conflict list: for every MiLux package name that an
                                        upstream index (Alpine, postmarketOS) also carries, "!name>VER-r9999"
                                        with VER the MiLux pkgver, so apk never replaces a MiLux build with an
                                        upstream one of a newer pkgver (same pkgver: MiLux's higher pkgrel wins)
  list INDEX                            name, version, size of each entry (for reports)

Versions are compared by apk itself (apk version -t), through $APK (default: pmbootstrap's apk.static).
"""
import functools
import io
import os
import re
import subprocess
import sys
import tarfile

APK = os.environ.get("APK", os.path.expanduser("~/.local/var/pmbootstrap/apk.static"))


def read_index(path):
    with tarfile.open(path, "r:gz") as t:
        raw = t.extractfile("APKINDEX").read().decode("utf-8", "replace")
    out = []
    for block in raw.split("\n\n"):
        e = {}
        for line in block.splitlines():
            if len(line) > 2 and line[1] == ":":
                e.setdefault(line[0], line[2:])
        if "P" in e and "V" in e:
            out.append(e)
    return out


@functools.lru_cache(maxsize=None)
def vcmp(a, b):
    if a == b:
        return 0
    r = subprocess.run([APK, "version", "-t", a, b], stdout=subprocess.PIPE, text=True).stdout.strip()
    return -1 if r == "<" else 1 if r == ">" else 0


def read_origins(path):
    o = set()
    for line in open(path):
        line = line.split("#", 1)[0].strip()
        if line:
            o.add(line)
    return o


def newest(entries):
    best = {}
    for e in entries:
        b = best.get(e["P"])
        if b is None or vcmp(e["V"], b["V"]) > 0:
            best[e["P"]] = e
    return best


def milux_packages(pkgdir, origins):
    ents = [e for e in read_index(os.path.join(pkgdir, "APKINDEX.tar.gz"))
            if e.get("o", e["P"]) in origins and not e["P"].endswith("-dbg")]
    sel = newest(ents)
    # the index can list files that were deleted since: keep the newest one that exists
    for name, e in list(sel.items()):
        if not os.path.exists(os.path.join(pkgdir, f"{name}-{e['V']}.apk")):
            cands = sorted((x for x in ents if x["P"] == name and
                            os.path.exists(os.path.join(pkgdir, f"{name}-{x['V']}.apk"))),
                           key=functools.cmp_to_key(lambda a, b: vcmp(a["V"], b["V"])))
            if cands:
                sel[name] = cands[-1]
            else:
                del sel[name]
    return sel


def main():
    a = sys.argv[1:]
    if not a:
        print(__doc__, file=sys.stderr)
        return 2
    if a[0] == "select" and len(a) == 3:
        for name, e in sorted(milux_packages(a[1], read_origins(a[2])).items()):
            print(f"{name}-{e['V']}.apk")
        return 0
    if a[0] == "pins" and len(a) >= 4:
        sel = milux_packages(a[1], read_origins(a[2]))
        upstream = {}
        for idx in a[3:]:
            for e in read_index(idx):
                if e["P"] in sel and (e["P"] not in upstream or vcmp(e["V"], upstream[e["P"]]) > 0):
                    upstream[e["P"]] = e["V"]
        for name in sorted(sel):
            if name in upstream:
                pkgver = re.sub(r"-r\d+$", "", sel[name]["V"])
                print(f"!{name}>{pkgver}-r9999")
                # same pkgver, but upstream's pkgrel is higher: the pin does not cover that, bump the MiLux pkgrel
                if vcmp(upstream[name], sel[name]["V"]) > 0 and vcmp(upstream[name], f"{pkgver}-r9999") < 0:
                    print(f"WARNING: {name}: upstream {upstream[name]} > MiLux {sel[name]['V']}: "
                          "raise the MiLux pkgrel above it (MiLux forks use r50 and up)", file=sys.stderr)
        return 0
    if a[0] == "list" and len(a) == 2:
        for e in read_index(a[1]):
            print(e["P"], e["V"], e.get("S", "?"))
        return 0
    print(__doc__, file=sys.stderr)
    return 2


if __name__ == "__main__":
    sys.exit(main())
