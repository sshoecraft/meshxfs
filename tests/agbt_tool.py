#!/usr/bin/env python3
"""Craft and check an AG's free-space btrees (bnobt, cntbt) on an MXFS volume.

    agbt_tool.py check DEV AGNO
    agbt_tool.py craft DEV AGNO append|merge|front|cross [--extents 1200]
    agbt_tool.py inprogress DEV

check: walks both trees of AG AGNO whole and checks what chk_mxfs does not --
every block's magic, level, blkno, owner, UUID and CRC; in a node, keys in order,
each key equal to its child's first key, every pointer inside the AG; in the
leaves, records in tree order within and across leaves (bnobt by start, no
overlap; cntbt by count then start), the leaves' sibling links agreeing with the
walk; both trees holding the same extents; AGF freeblks and longest equal to
them, every extent inside the AGF length, the AGI length equal to the AGF's, the
AGF/AGI CRCs.  Prints 'AGBT OK agno=.. bno_level=.. cnt_level=.. nrecs=..
freeblks=.. longest=.. last=[s,e) length=..' or 'AGBT BAD agno=.. <reason>'.

craft (TEST ONLY: writes the volume, which must be unmounted): turns the AG's
free space -- a fresh format's single free extent [s, length) -- into a
two-level bnobt and cntbt: six blocks at s for the new leaves, then --extents
one-block free extents a block apart, then one large free extent; 'append'
leaves the AG's last block out of it (the extension's free extent is then a new
record), 'merge' runs it to the AG's end (the extension merges into it).  The
blocks between the small extents and, for append, the last block, are left
allocated and owned by nothing: the trees are what this exercises, not the
ownership pass.  'front' (--extents at most 505) makes the AG's last free
extent a short one running to the AG's end, with two longer extents before it,
and splits the cntbt so that extent is the first record of its middle leaf: a
merge into it then edits a cntbt node key; an extension under 30 blocks puts
the record at its new count back at that leaf's front.  'cross' is 'front' with
the two longer extents 21 blocks each, so the record at its new count goes to
the next leaf: the merge edits a node key and two cntbt leaves.  Prints
'AGBT CRAFTED ...'.

inprogress: prints 'INPROGRESS <0|1>', the primary superblock's sb_inprogress.

The geometry comes from the envelope and the superblock on the device: the
envelope's xfs_data_offset (resize_mxfs -n -v prints it), agblocks, sectsize and
the UUID from the primary superblock.  Used by tests/resize_offline_check.sh.
"""
import os
import struct
import sys

BLK = 4096
HDR = 0x38
LEAF_MAX = (BLK - HDR) // 8
NODE_MAX = (BLK - HDR) // 12
ABTB = 0x4D413342
ABTC = 0x4D413343
AGF_MAGIC = 0x4D414746
AGI_MAGIC = 0x4D414749
NULL = 0xFFFFFFFF


def _table():
    t = []
    for i in range(256):
        c = i
        for _ in range(8):
            c = (c >> 1) ^ 0x82F63B78 if c & 1 else c >> 1
        t.append(c)
    return t


TAB = _table()


def crc32c(data, crc=0xFFFFFFFF):
    for b in data:
        crc = TAB[(crc ^ b) & 0xFF] ^ (crc >> 8)
    return crc


def xfs_crc(buf, off):
    b = bytearray(buf)
    b[off:off + 4] = b"\0\0\0\0"
    return (~crc32c(b)) & 0xFFFFFFFF


def crc_ok(buf, off):
    return struct.unpack_from("<I", buf, off)[0] == xfs_crc(buf, off)


def set_crc(buf, off):
    struct.pack_into("<I", buf, off, xfs_crc(buf, off))


class Dev:
    def __init__(self, path, write=False):
        self.fd = os.open(path, os.O_RDWR if write else os.O_RDONLY)
        try:
            os.posix_fadvise(self.fd, 0, 0, os.POSIX_FADV_DONTNEED)
        except OSError:
            pass
        env = os.pread(self.fd, 4096, 0)
        # the envelope's xfs_data_offset: struct mxfs_ondisk_super, offset 88, a native (little-endian) u64
        # (include/mxfs/mxfs_super.h; offsetof checked when this was written).  Not found by looking for a field
        # that points at an 'MXSB' magic: after a resize xfs_data_size can equal a secondary superblock's offset
        # (lapq_rgf2 laps 8-9: 20485947392, AG 8's)
        self.off = struct.unpack_from("<Q", env, 88)[0]
        if os.pread(self.fd, 4, self.off) != b"MXSB":
            raise SystemExit("AGBT BAD no XFS superblock at the envelope's xfs_data_offset %u" % self.off)
        sb = os.pread(self.fd, 512, self.off)
        self.agblocks = struct.unpack_from(">I", sb, 84)[0]
        self.agcount = struct.unpack_from(">I", sb, 88)[0]
        self.dblocks = struct.unpack_from(">Q", sb, 8)[0]
        self.sectsize = struct.unpack_from(">H", sb, 102)[0]
        self.uuid = sb[32:48]
        self.inprogress = sb[126]

    def ag_off(self, agno):
        return self.off + agno * self.agblocks * BLK

    def read_blk(self, agno, agbno):
        return bytearray(os.pread(self.fd, BLK, self.ag_off(agno) + agbno * BLK))

    def write_blk(self, agno, agbno, buf):
        os.pwrite(self.fd, bytes(buf), self.ag_off(agno) + agbno * BLK)

    def hdr(self, agno):
        n = 4 * self.sectsize
        n = (n + BLK - 1) // BLK * BLK
        return bytearray(os.pread(self.fd, n, self.ag_off(agno)))


def be32(b, o):
    return struct.unpack_from(">I", b, o)[0]


def be16(b, o):
    return struct.unpack_from(">H", b, o)[0]


def check(d, agno):
    h = d.hdr(agno)
    ss = d.sectsize
    agf = h[ss:2 * ss]
    agi = h[2 * ss:3 * ss]
    bad = []
    if be32(agf, 0) != AGF_MAGIC or be32(agf, 8) != agno or not crc_ok(agf, 0xD8):
        bad.append("AGF magic/seqno/CRC")
    if be32(agi, 0) != AGI_MAGIC or be32(agi, 8) != agno or not crc_ok(agi, 0x138):
        bad.append("AGI magic/seqno/CRC")
    length = be32(agf, 0x0C)
    if be32(agi, 0x0C) != length:
        bad.append("AGI length %u != AGF length %u" % (be32(agi, 0x0C), length))
    abs0 = agno * d.agblocks
    trees = {}
    for name, magic, root, lev in (("bnobt", ABTB, be32(agf, 0x10), be32(agf, 0x1C)),
                                   ("cntbt", ABTC, be32(agf, 0x14), be32(agf, 0x20))):
        cnt = name == "cntbt"
        key = (lambda s, n: (n, s)) if cnt else (lambda s, n: (s,))
        leaves = []

        def walk(agbno, level, lowkey):
            if not 0 < agbno < length:
                bad.append("%s pointer %u outside the AG" % (name, agbno))
                return
            b = d.read_blk(agno, agbno)
            if (be32(b, 0) != magic or be16(b, 4) != level or
                    struct.unpack_from(">Q", b, 0x10)[0] != (abs0 + agbno) * 8 or
                    be32(b, 0x30) != agno or b[0x20:0x30] != d.uuid or not crc_ok(b, 0x34)):
                bad.append("%s block %u header/CRC" % (name, agbno))
                return
            nr = be16(b, 6)
            if nr > (NODE_MAX if level else LEAF_MAX) or (nr == 0 and level):
                bad.append("%s block %u numrecs %u" % (name, agbno, nr))
                return
            recs = [(be32(b, HDR + i * 8), be32(b, HDR + i * 8 + 4)) for i in range(nr)]
            if nr and lowkey is not None and key(*recs[0]) != lowkey:
                bad.append("%s block %u first key %s != parent key %s" % (name, agbno, recs[0], lowkey))
            for i in range(1, nr):
                if key(*recs[i - 1]) >= key(*recs[i]):
                    bad.append("%s block %u keys out of order at %d" % (name, agbno, i))
            if level == 0:
                leaves.append((agbno, be32(b, 8), be32(b, 12), recs))
                return
            for i in range(nr):
                walk(be32(b, HDR + NODE_MAX * 8 + i * 4), level - 1, key(*recs[i]))

        walk(root, lev - 1, None)
        recs = []
        for i, (agbno, left, right, r) in enumerate(leaves):
            want_left = leaves[i - 1][0] if i else NULL
            want_right = leaves[i + 1][0] if i + 1 < len(leaves) else NULL
            if left != want_left or right != want_right:
                bad.append("%s leaf %u siblings %x/%x, the walk says %x/%x" % (name, agbno, left, right,
                                                                              want_left, want_right))
            recs += r
        for i in range(1, len(recs)):
            if key(*recs[i - 1]) >= key(*recs[i]):
                bad.append("%s records out of order across leaves at %d" % (name, i))
                break
        trees[name] = (lev, recs)
    if bad:
        print("AGBT BAD agno=%u %s" % (agno, "; ".join(bad[:6])))
        return 1
    bl, brecs = trees["bnobt"]
    cl, crecs = trees["cntbt"]
    end = 0
    for s, n in brecs:
        if n == 0 or s < end or s + n > length:
            print("AGBT BAD agno=%u bnobt extent [%u,+%u) overlaps or runs past %u" % (agno, s, n, length))
            return 1
        end = s + n
    if sorted(brecs) != sorted(crecs):
        print("AGBT BAD agno=%u the bnobt and cntbt hold different extents (%d/%d records)"
              % (agno, len(brecs), len(crecs)))
        return 1
    total = sum(n for _, n in brecs)
    longest = max([n for _, n in brecs] or [0])
    if be32(agf, 0x34) != total or be32(agf, 0x38) != longest:
        print("AGBT BAD agno=%u AGF freeblks/longest %u/%u, the trees %u/%u"
              % (agno, be32(agf, 0x34), be32(agf, 0x38), total, longest))
        return 1
    last = brecs[-1] if brecs else (0, 0)
    print("AGBT OK agno=%u bno_level=%u cnt_level=%u nrecs=%u freeblks=%u longest=%u last=[%u,%u) length=%u"
          % (agno, bl, cl, len(brecs), total, longest, last[0], last[0] + last[1], length))
    return 0


def mkblock(d, agno, agbno, magic, level, recs, left, right, ptrs=None):
    b = bytearray(BLK)
    struct.pack_into(">IHHII", b, 0, magic, level, len(recs), left, right)
    struct.pack_into(">Q", b, 0x10, (agno * d.agblocks + agbno) * 8)
    b[0x20:0x30] = d.uuid
    struct.pack_into(">I", b, 0x30, agno)
    for i, (s, n) in enumerate(recs):
        struct.pack_into(">II", b, HDR + i * 8, s, n)
    if ptrs:
        for i, p in enumerate(ptrs):
            struct.pack_into(">I", b, HDR + NODE_MAX * 8 + i * 4, p)
    set_crc(b, 0x34)
    return b


def craft(d, agno, mode, nextents):
    h = d.hdr(agno)
    ss = d.sectsize
    agf = h[ss:2 * ss]
    length = be32(agf, 0x0C)
    bno_root, cnt_root = be32(agf, 0x10), be32(agf, 0x14)
    if be32(agf, 0x1C) != 1 or be32(agf, 0x20) != 1:
        raise SystemExit("AGBT BAD craft wants a fresh format's single-leaf trees")
    leaf = d.read_blk(agno, bno_root)
    if be16(leaf, 6) != 1:
        raise SystemExit("AGBT BAD craft wants one free extent, found %u" % be16(leaf, 6))
    s0, n0 = be32(leaf, HDR), be32(leaf, HDR + 4)
    if mode in ("front", "cross") and nextents > LEAF_MAX:
        raise SystemExit("AGBT BAD craft %s: the small extents must fit one leaf (%u > %u)" % (mode, nextents, LEAF_MAX))
    if s0 + n0 != length or n0 < 6 + 2 * nextents + 16 + (200 if mode in ("front", "cross") else 0):
        raise SystemExit("AGBT BAD craft: free extent [%u,+%u) in a %u-block AG" % (s0, n0, length))
    newleaves = list(range(s0, s0 + 6))
    small = [(s0 + 6 + 2 * k, 1) for k in range(nextents)]
    bigs = s0 + 6 + 2 * nextents
    if mode in ("front", "cross"):
        # the AG's last free extent short (20 blocks, to the AG's end), two longer ones before it: in the cntbt it
        # is the FIRST record of the middle leaf, [small...] [last, m2] [m3], so the merge's cntbt delete changes
        # that leaf's first key and with it the root's key (a node edit).  front: m2/m3 of 50/60 blocks, so an
        # extension under 30 blocks puts the record at its new count back at the middle leaf's front; cross: m2/m3
        # of 21 blocks, so any extension of 2 or more puts it in the third leaf (the delete and the insert in two
        # leaves) -- the edits whose write order decides what an interrupted run leaves
        m2, m3, last = ((bigs, 50), (bigs + 51, 60), (length - 20, 20)) if mode == "front" else \
            ((bigs, 21), (bigs + 22, 21), (length - 20, 20))
        exts = small + [m2, m3, last]
        cparts = [small, [last, m2], [m3]]
        bigs, bigend = last[0], length
    else:
        bigend = length - 1 if mode == "append" else length
        exts = small + [(bigs, bigend - bigs)]
        cparts = None
    # three leaves a tree, records split evenly (front: the cntbt as above), roots rewritten as level-1 nodes
    for name, root, magic, recs in (("bnobt", bno_root, ABTB, sorted(exts)),
                                    ("cntbt", cnt_root, ABTC, sorted(exts, key=lambda e: (e[1], e[0])))):
        lv = newleaves[:3] if name == "bnobt" else newleaves[3:]
        per = (len(recs) + 2) // 3
        parts = [recs[i * per:(i + 1) * per] for i in range(3)]
        if name == "cntbt" and cparts:
            parts = cparts
        for i, (agbno, part) in enumerate(zip(lv, parts)):
            d.write_blk(agno, agbno, mkblock(d, agno, agbno, magic, 0, part,
                                             lv[i - 1] if i else NULL, lv[i + 1] if i < 2 else NULL))
        d.write_blk(agno, root, mkblock(d, agno, root, magic, 1, [p[0] for p in parts], NULL, NULL, lv))
    total = sum(n for _, n in exts)
    struct.pack_into(">I", agf, 0x1C, 2)
    struct.pack_into(">I", agf, 0x20, 2)
    struct.pack_into(">I", agf, 0x34, total)
    struct.pack_into(">I", agf, 0x38, max(n for _, n in exts))
    struct.pack_into(">I", agf, 0x3C, be32(agf, 0x3C) + 6)
    set_crc(agf, 0xD8)
    h[ss:2 * ss] = agf
    os.pwrite(d.fd, bytes(h), d.ag_off(agno))
    os.fsync(d.fd)
    print("AGBT CRAFTED agno=%u mode=%s extents=%u last=[%u,%u) length=%u leaves=%s"
          % (agno, mode, len(exts), bigs, bigend, length, newleaves))
    return 0


def main(argv):
    if len(argv) >= 4 and argv[1] == "check":
        return check(Dev(argv[2]), int(argv[3]))
    if len(argv) >= 5 and argv[1] == "craft" and argv[4] in ("append", "merge", "front", "cross"):
        n = int(argv[argv.index("--extents") + 1]) if "--extents" in argv else 1200
        return craft(Dev(argv[2], write=True), int(argv[3]), argv[4], n)
    if len(argv) >= 3 and argv[1] == "inprogress":
        print("INPROGRESS %d" % Dev(argv[2]).inprogress)
        return 0
    print(__doc__)
    return 2


if __name__ == "__main__":
    sys.exit(main(sys.argv))
