#!/usr/bin/env python3
"""sb_field_diff.py -- compare two MXFS (XFS-format) superblock sectors field by field.

Usage:
  sb_field_diff.py diff <a.bin> <b.bin> [--allow f1,f2,...]
      one 'FIELD <name> off=<o> len=<n> a=<hex> b=<hex>' line per field whose bytes differ, then
      'SBDIFF fields=<names or none> outside_allowed=<names or none> sectsize=<n>'.
      Exit 0 when every differing field is in --allow (no --allow: when nothing differs), else 1.
  sb_field_diff.py show <a.bin> <field>[,<field>...]
      'SBFIELD <name>=<hex>' for each named field (fname also as text).
  sb_field_diff.py dump <a.bin>
      every field, one line each.
  sb_field_diff.py set <device> <byte offset> <sectsize> <field>=<hex> [...]   (TEST ONLY)
      read the sector at that offset of the device, set each named field to the given bytes (exactly the
      field's length), recompute the superblock CRC (crc32c over the sector, the field zeroed, stored as
      ~crc little-endian, as resize_mxfs and the kernel do), write it back and fsync.  For an offline image
      or loop device only: it takes no lock and checks nothing about who else may be writing.

The field table is struct xfs_dsb (xfs/libxfs/xfs_format.h) to sb_meta_uuid, then the later v5 fields as one
range, then MXFS's own records in the sector (tools/mxfs_offline.h: the offline tool's owner record at 384, its
run generation at 496), then the rest of a sector larger than 512 bytes.  A sector is read whole: its size is
the file's size (512 or 4096).  Raw bytes are compared; nothing is decoded but the label.

Written for D-RESIZE-MXFS-COMMIT-ZEROES-QUOTA-INODES-STRIPE-GEOMETRY-AND-META-UUID: which bytes of the primary
and of a secondary a grow changes.
"""
import sys

FIELDS = [
    ("magicnum", 0, 4), ("blocksize", 4, 4), ("dblocks", 8, 8), ("rblocks", 16, 8),
    ("rextents", 24, 8), ("uuid", 32, 16), ("logstart", 48, 8), ("rootino", 56, 8),
    ("rbmino", 64, 8), ("rsumino", 72, 8), ("rextsize", 80, 4), ("agblocks", 84, 4),
    ("agcount", 88, 4), ("rbmblocks", 92, 4), ("logblocks", 96, 4), ("versionnum", 100, 2),
    ("sectsize", 102, 2), ("inodesize", 104, 2), ("inopblock", 106, 2), ("fname", 108, 12),
    ("blocklog", 120, 1), ("sectlog", 121, 1), ("inodelog", 122, 1), ("inopblog", 123, 1),
    ("agblklog", 124, 1), ("rextslog", 125, 1), ("inprogress", 126, 1), ("imax_pct", 127, 1),
    ("icount", 128, 8), ("ifree", 136, 8), ("fdblocks", 144, 8), ("frextents", 152, 8),
    ("uquotino", 160, 8), ("gquotino", 168, 8), ("qflags", 176, 2), ("flags", 178, 1),
    ("shared_vn", 179, 1), ("inoalignmt", 180, 4), ("unit", 184, 4), ("width", 188, 4),
    ("dirblklog", 192, 1), ("logsectlog", 193, 1), ("logsectsize", 194, 2), ("logsunit", 196, 4),
    ("features2", 200, 4), ("bad_features2", 204, 4), ("features_compat", 208, 4),
    ("features_ro_compat", 212, 4), ("features_incompat", 216, 4), ("features_log_incompat", 220, 4),
    ("crc", 224, 4), ("spino_align", 228, 4), ("pquotino", 232, 8), ("lsn", 240, 8),
    ("meta_uuid", 248, 16), ("later_v5_fields", 264, 120), ("mxfs_owner", 384, 112),
    ("mxfs_gen", 496, 16),
]


def load(path):
    with open(path, "rb") as f:
        b = f.read()
    if len(b) not in (512, 4096):
        sys.exit("sb_field_diff: %s is %d bytes, not a 512- or 4096-byte sector" % (path, len(b)))
    return b


def fields_of(b):
    out = list(FIELDS)
    if len(b) > 512:
        out.append(("sector_tail", 512, len(b) - 512))
    return out


def val(b, off, n):
    return b[off:off + n].hex()


def main(argv):
    if len(argv) < 3:
        sys.exit(__doc__)
    cmd = argv[1]
    if cmd == "diff":
        a, b = load(argv[2]), load(argv[3])
        if len(a) != len(b):
            print("SBDIFF sectsize_mismatch a=%d b=%d" % (len(a), len(b)))
            return 1
        allow = set()
        if "--allow" in argv:
            allow = set(x for x in argv[argv.index("--allow") + 1].split(",") if x)
        diff = []
        for name, off, n in fields_of(a):
            if a[off:off + n] != b[off:off + n]:
                diff.append(name)
                print("FIELD %s off=%d len=%d a=%s b=%s" % (name, off, n, val(a, off, n), val(b, off, n)))
        outside = [d for d in diff if d not in allow]
        print("SBDIFF fields=%s outside_allowed=%s sectsize=%d" % (
            ",".join(diff) or "none", ",".join(outside) or "none", len(a)))
        return 1 if outside else 0
    if cmd == "show":
        a = load(argv[2])
        want = argv[3].split(",")
        for name, off, n in fields_of(a):
            if name in want:
                extra = ""
                if name == "fname":
                    extra = " text=%s" % a[off:off + n].rstrip(b"\0").decode("ascii", "replace")
                print("SBFIELD %s=%s%s" % (name, val(a, off, n), extra))
        return 0
    if cmd == "dump":
        a = load(argv[2])
        for name, off, n in fields_of(a):
            print("%-22s off=%-4d len=%-4d %s" % (name, off, n, val(a, off, n)))
        return 0
    if cmd == "set":
        import os
        dev, off, ss = argv[2], int(argv[3]), int(argv[4])
        table = {name: (o, n) for name, o, n in FIELDS}
        fd = os.open(dev, os.O_RDWR)
        try:
            sec = bytearray(os.pread(fd, ss, off))
            if len(sec) != ss:
                sys.exit("sb_field_diff: short read of %d bytes at %d" % (len(sec), off))
            for spec in argv[5:]:
                name, hexval = spec.split("=", 1)
                o, n = table[name]
                v = bytes.fromhex(hexval)
                if len(v) != n:
                    sys.exit("sb_field_diff: %s takes %d bytes, got %d" % (name, n, len(v)))
                sec[o:o + n] = v
            sec[224:228] = b"\0\0\0\0"
            sec[224:228] = ((~crc32c(0xFFFFFFFF, bytes(sec))) & 0xFFFFFFFF).to_bytes(4, "little")
            if os.pwrite(fd, bytes(sec), off) != ss:
                sys.exit("sb_field_diff: short write at %d" % off)
            os.fsync(fd)
        finally:
            os.close(fd)
        print("SBSET dev=%s off=%d %s" % (dev, off, " ".join(argv[5:])))
        return 0
    sys.exit(__doc__)


CRC_TABLE = []


def crc32c(crc, data):
    if not CRC_TABLE:
        for i in range(256):
            c = i
            for _ in range(8):
                c = (c >> 1) ^ 0x82F63B78 if c & 1 else c >> 1
            CRC_TABLE.append(c)
    for x in data:
        crc = CRC_TABLE[(crc ^ x) & 0xFF] ^ (crc >> 8)
    return crc


if __name__ == "__main__":
    sys.exit(main(sys.argv))
