#!/usr/bin/env python3
"""Lunchbox: finds names the backup can't store (DESIGN.md §8).

rclone crypt encrypts every part of a path, which makes each part longer: a name of 150 characters comes
out at about 260. B2 refuses paths over 1024 bytes, and most disks refuse a single name over 255, so one
deep or long-named folder can fail the whole night's upload (it did on the first box, 23 Dec 2026). This
lists what would be too long, so the upload skips just those and says so, instead of failing.

    backup_names.py <data dir> <rclone.conf> <exclude file to write> [excluded pattern…]

Writes rclone filter lines ("/path" for a file, "/path/**" for a folder) to the exclude file, and prints
the skipped paths, one a line. Patterns given are the upload's own excludes (rclone style, as in
BACKUP_EXCLUDES): what matches them is never uploaded, so never checked.
"""

import configparser
import fnmatch
import math
import os
import sys

SEGMENT_MAX = 255     # one name, on most disks (and rclone's own limit for encrypted names)
PATH_MAX = 1024       # a whole path in B2 or S3, in bytes


def encrypted_len(name, encryption, encoding):
    """Bytes in the encrypted form of one name."""
    n = len(name.encode())
    if encryption == "off":
        return n + len(".bin")
    if encryption == "obfuscate":
        return n + 12  # a number and a dot in front
    padded = (n // 16 + 1) * 16  # PKCS#7 to whole 16-byte blocks, then EME
    if encoding == "base64":
        return math.ceil(padded * 4 / 3)
    if encoding == "base32768":
        return math.ceil(padded * 8 / 15) * 3  # 15 bits a character, 3 bytes each in UTF-8
    return math.ceil(padded * 8 / 5)  # base32, the default


def crypt_settings(conf):
    c = configparser.ConfigParser(interpolation=None)
    c.read(conf)
    s = c["crypt"] if "crypt" in c else {}
    remote = s.get("remote", "store:")
    # The part of the path inside the bucket: "store:bucket/lunchbox" -> "lunchbox/".
    inside = remote.split(":", 1)[-1].split("/", 1)[1] if "/" in remote.split(":", 1)[-1] else ""
    return (s.get("filename_encryption", "standard"), s.get("filename_encoding", "base32"),
            s.get("directory_name_encryption", "true").lower() == "true", inside)


def excluded(rel, is_dir, patterns):
    for p in patterns:
        if p.endswith("/**") and (rel == p[:-3] or rel.startswith(p[:-2])):
            return True
        if fnmatch.fnmatchcase(rel, p):
            return True
    return False


def escape(path):
    return "".join("\\" + ch if ch in "\\*?[]{}" else ch for ch in path)


def main():
    data, conf, out = sys.argv[1:4]
    patterns = sys.argv[4:]
    encryption, encoding, dirs_encrypted, inside = crypt_settings(conf)
    base = len(inside.encode()) + (1 if inside else 0)
    skipped, rules = [], []

    def seg(name, is_dir):
        if is_dir and not dirs_encrypted:
            return len(name.encode())
        return encrypted_len(name, encryption, encoding)

    def walk(dirpath, rel, length):
        try:
            entries = sorted(os.scandir(dirpath), key=lambda d: d.name)
        except OSError:
            return
        for d in entries:
            if d.is_symlink():
                continue  # the upload skips links
            is_dir = d.is_dir()
            r = f"{rel}/{d.name}" if rel else d.name
            if excluded(r, is_dir, patterns):
                continue
            s = seg(d.name, is_dir)
            total = length + (1 if length > base else 0) + s
            if s > SEGMENT_MAX or total > PATH_MAX:
                skipped.append(r + ("/" if is_dir else ""))
                rules.append("- /" + escape(r) + ("/**" if is_dir else ""))
            elif is_dir:
                walk(d.path, r, total)

    walk(data, "", base)
    tmp = out + ".tmp"
    with open(tmp, "w") as f:
        f.write("".join(x + "\n" for x in rules))
    os.replace(tmp, out)
    for x in skipped:
        print(x)


if __name__ == "__main__":
    main()
