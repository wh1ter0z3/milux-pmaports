#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
# Copyright (C) 2026 psigod
"""apk-sign.py: sign apk v2 indexes and re-sign packages with the MiLux repository key, as abuild-sign does.

  apk-sign.py index   KEY.rsa APKINDEX.tar.gz       sign an unsigned index in place
  apk-sign.py package KEY.rsa FILE.apk...           replace each package's signature (pmbootstrap signs with its
                                                    throw-away local key) by one made with KEY

Format (apk-v2(5), abuild-sign): the file starts with a gzip stream holding a tar with a single member
.SIGN.RSA.<keyname>.pub = RSA/SHA-1 signature over the rest (the index: the whole unsigned file; a package: its
control gzip stream). The tar has no end-of-archive blocks ("abuild-tar --cut"). The package identity apk uses
(the Q1 checksum of the control stream) does not change. openssl does the RSA part; the key never leaves this host.
"""
import gzip
import io
import os
import subprocess
import sys
import tarfile
import tempfile
import zlib


def gzip_member_len(data, off=0):
    """length of the gzip member starting at data[off]"""
    d = zlib.decompressobj(16 + zlib.MAX_WBITS)
    d.decompress(data[off:])
    if not d.eof:
        raise ValueError("truncated gzip stream")
    return len(data) - off - len(d.unused_data)


def sign_blob(key, blob):
    with tempfile.NamedTemporaryFile() as f:
        f.write(blob)
        f.flush()
        return subprocess.run(["openssl", "dgst", "-sha1", "-sign", key, f.name],
                              check=True, stdout=subprocess.PIPE).stdout


def sig_stream(key, blob):
    name = ".SIGN.RSA." + os.path.basename(key) + ".pub"
    sig = sign_blob(key, blob)
    ti = tarfile.TarInfo(name)
    ti.size = len(sig)
    ti.mode = 0o644
    ti.uname = ti.gname = "root"
    ti.mtime = 0
    tar = ti.tobuf(format=tarfile.GNU_FORMAT) + sig + b"\0" * (-len(sig) % 512)   # cut: no end blocks
    out = io.BytesIO()
    with gzip.GzipFile(fileobj=out, mode="wb", compresslevel=9, mtime=0) as g:
        g.write(tar)
    return out.getvalue()


def first_is_signature(data):
    """the first gzip stream is a signature tar (abuild writes it in pax format: ./PaxHeaders/... first)"""
    t = zlib.decompressobj(16 + zlib.MAX_WBITS).decompress(data[:gzip_member_len(data)])
    try:
        with tarfile.open(fileobj=io.BytesIO(t + b"\0" * 1024)) as tf:      # cut tar: add the end blocks
            names = tf.getnames()
    except tarfile.TarError:
        return False
    return bool(names) and all(os.path.basename(n).startswith(".SIGN.") for n in names)


def write_atomic(path, data):
    tmp = path + ".tmp"
    with open(tmp, "wb") as f:
        f.write(data)
    os.replace(tmp, path)


def sign_index(key, path):
    data = open(path, "rb").read()
    if first_is_signature(data):
        data = data[gzip_member_len(data):]              # re-signing: drop the old signature
    write_atomic(path, sig_stream(key, data) + data)


def resign_package(key, path):
    data = open(path, "rb").read()
    rest = data[gzip_member_len(data):] if first_is_signature(data) else data
    control = rest[:gzip_member_len(rest)]
    write_atomic(path, sig_stream(key, control) + rest)


def main():
    if len(sys.argv) < 4 or sys.argv[1] not in ("index", "package"):
        print(__doc__.strip().split("\n\n")[0], file=sys.stderr)
        return 2
    key = sys.argv[2]
    for p in sys.argv[3:]:
        (sign_index if sys.argv[1] == "index" else resign_package)(key, p)
    return 0


if __name__ == "__main__":
    sys.exit(main())
