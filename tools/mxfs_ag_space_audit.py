#!/usr/bin/env python3
"""mxfs_ag_space_audit.py -- who owns every block of an allocation group.

Read-only, on an unmounted volume or an image of one.  chk_mxfs says that an
AG's free-space trees and its AGF count disagree; it does not say which block
is the odd one.  This gives every block of the chosen AGs an owner (AG headers,
AGFL slot, a btree's block, an inode chunk, the log, a file's data or attribute
fork, a fork's own btree block, or free in the BNO tree) and prints:

  - the AGF's counters next to the trees' real totals, with the LSN of the AGF,
    the AGFL and of each free-space btree block (cycle:block names the journal
    write, so two blocks last written by different transactions can be told apart)
  - LEAKED blocks: no owner and not free, with the first bytes on disk
  - DOUBLE blocks: two owners, or owned and free
  - blocks free in one of the two free-space trees and not in the other

A count that is one high with no leaked block is a count that missed (or
repeated) an update; a count that is one high with one leaked block is a free
that reached the AGF and never reached the trees.

Usage: tools/mxfs_ag_space_audit.py --img PATH --xfs-off N AGNO [AGNO...]
  --xfs-off  byte offset of the XFS region: chk_mxfs -v prints xfs_data_offset=
"""
import struct
import sys

NULLAGBLOCK = 0xffffffff


def be16(b, o):
    return struct.unpack_from(">H", b, o)[0]


def be32(b, o):
    return struct.unpack_from(">I", b, o)[0]


def be64(b, o):
    return struct.unpack_from(">Q", b, o)[0]


def lsn(v):
    return "%d:0x%x" % (v >> 32, v & 0xffffffff)


class Volume:
    def __init__(self, path, off):
        self.f = open(path, "rb")
        self.off = off
        self.f.seek(off)
        sb = self.f.read(512)
        self.bs = be32(sb, 4)
        self.logstart = be64(sb, 48)
        self.agblocks = be32(sb, 84)
        self.agcount = be32(sb, 88)
        self.logblocks = be32(sb, 96)
        self.sectsize = be16(sb, 102)
        self.isize = be16(sb, 104)
        self.inopb = be16(sb, 106)
        self.inopblog = sb[123]
        self.agblklog = sb[124]
        self.dblocks = be64(sb, 8)
        self.fdblocks = be64(sb, 144)
        self.ro_compat = be32(sb, 212)
        self.incompat = be32(sb, 216)

    def ag_block(self, agno, agbno, count=1):
        self.f.seek(self.off + (agno * self.agblocks + agbno) * self.bs)
        return self.f.read(count * self.bs)

    def fsb(self, fsbno):
        return fsbno >> self.agblklog, fsbno & ((1 << self.agblklog) - 1)

    def sector(self, agno, n):
        self.f.seek(self.off + agno * self.agblocks * self.bs + n * self.sectsize)
        return self.f.read(self.sectsize)


def short_tree(vol, agno, root, keylen):
    """Every (agbno, level, block) of a short-pointer btree."""
    todo = [root]
    while todo:
        agbno = todo.pop()
        blk = vol.ag_block(agno, agbno)
        level, n = be16(blk, 4), be16(blk, 6)
        yield agbno, level, blk
        if level:
            most = (vol.bs - 56) // (keylen + 4)
            todo += [be32(blk, 56 + most * keylen + 4 * i) for i in range(n)]


def extent(blk, o):
    hi, lo = struct.unpack_from(">QQ", blk, o)
    start = ((hi & 0x1ff) << 43) | (lo >> 21)
    return start, lo & 0x1fffff


def fork_blocks(vol, ino, fork, size, fmt, nextents):
    """(fsbno, count, what) for each extent and btree block of one fork."""
    if fmt == 2:
        for i in range(nextents):
            start, count = extent(fork, i * 16)
            yield start, count, "data"
    elif fmt == 3:
        n = be16(fork, 2)
        most = (size - 4) // 16
        todo = [be64(fork, 4 + most * 8 + 8 * i) for i in range(n)]
        while todo:
            fsbno = todo.pop()
            yield fsbno, 1, "bmbt"
            blk = vol.ag_block(*vol.fsb(fsbno))
            n = be16(blk, 6)
            if be16(blk, 4):
                most_n = (vol.bs - 72) // 16
                todo += [be64(blk, 72 + most_n * 8 + 8 * i) for i in range(n)]
            else:
                for i in range(n):
                    start, count = extent(blk, 72 + 16 * i)
                    yield start, count, "data"


def main():
    args = sys.argv[1:]
    img = off = None
    agnos = []
    while args:
        a = args.pop(0)
        if a == "--img":
            img = args.pop(0)
        elif a == "--xfs-off":
            off = int(args.pop(0))
        else:
            agnos.append(int(a))
    if img is None or off is None or not agnos:
        print(__doc__)
        return 2
    vol = Volume(img, off)
    print("blocksize=%d agblocks=%d agcount=%d fdblocks=%d ro_compat=0x%x incompat=0x%x"
          % (vol.bs, vol.agblocks, vol.agcount, vol.fdblocks, vol.ro_compat, vol.incompat))
    if vol.ro_compat & 0x6:
        print("reverse-mapping or reflink trees present: not covered by this audit")
        return 2
    owner = {}
    freemap = {}
    trouble = 0

    def claim(agno, agbno, count, who):
        nonlocal trouble
        if agno not in owner:
            return
        m = owner[agno]
        for b in range(agbno, agbno + count):
            if b >= len(m):
                print("AG %d block %d is past the AG's end: %s" % (agno, b, who))
                trouble += 1
            elif m[b] is not None:
                print("DOUBLE AG %d block %d: %s and %s" % (agno, b, m[b], who))
                trouble += 1
            else:
                m[b] = who

    for agno in agnos:
        agf, agfl, agi = vol.sector(agno, 1), vol.sector(agno, 3), vol.sector(agno, 2)
        length = be32(agf, 12)
        owner[agno] = [None] * length
        claim(agno, 0, -(-4 * vol.sectsize // vol.bs), "AG headers")
        first, last, flcount = be32(agf, 40), be32(agf, 44), be32(agf, 48)
        slots = (vol.sectsize - 36) // 4
        print("AG %d AGF: length=%d freeblks=%d longest=%d flfirst=%d fllast=%d flcount=%d btreeblks=%d lsn=%s; AGFL lsn=%s"
              % (agno, length, be32(agf, 52), be32(agf, 56), first, last, flcount, be32(agf, 60),
                 lsn(be64(agf, 208)), lsn(be64(agfl, 24))))
        print("  AGFL blocks: %s" % " ".join(str(be32(agfl, 36 + 4 * ((first + i) % slots))) for i in range(flcount)))
        for i in range(flcount):
            claim(agno, be32(agfl, 36 + 4 * ((first + i) % slots)), 1, "AGFL slot %d" % ((first + i) % slots))
        extra = 0
        for name, root in (("BNO", be32(agf, 16)), ("CNT", be32(agf, 20))):
            blocks = total = longest = 0
            space = set()
            for agbno, level, blk in short_tree(vol, agno, root, 8):
                blocks += 1
                claim(agno, agbno, 1, "%s tree" % name)
                here = 0
                if level == 0:
                    for i in range(be16(blk, 6)):
                        start, count = be32(blk, 56 + 8 * i), be32(blk, 60 + 8 * i)
                        space.add((start, count))
                        here += count
                        longest = max(longest, count)
                total += here
                print("  %s block %d: level=%d numrecs=%d free_here=%d lsn=%s"
                      % (name, agbno, level, be16(blk, 6), here, lsn(be64(blk, 24))))
            extra += blocks - 1
            freemap[agno, name] = space
            print("  %s tree: %d blocks, %d extents, %d free, longest %d; AGF freeblks - tree = %d"
                  % (name, blocks, len(space), total, longest, be32(agf, 52) - total))
        print("  btreeblks: AGF says %d, the trees hold %d besides their roots" % (be32(agf, 60), extra))
        for start, count in sorted(freemap[agno, "BNO"] ^ freemap[agno, "CNT"]):
            print("  ONE TREE ONLY AG %d: start=%d count=%d" % (agno, start, count))
            trouble += 1
        for start, count in freemap[agno, "BNO"]:
            claim(agno, start, count, "free")
        for name, root in (("inobt", be32(agi, 20)), ("finobt", be32(agi, 328))):
            for agbno, level, blk in short_tree(vol, agno, root, 4):
                claim(agno, agbno, 1, name)
    if vol.logblocks and vol.logstart:
        agno, agbno = vol.fsb(vol.logstart)
        claim(agno, agbno, vol.logblocks, "log")

    inodes = 0
    for agno in range(vol.agcount):
        agi = vol.sector(agno, 2)
        for agbno, level, blk in short_tree(vol, agno, be32(agi, 20), 4):
            if level:
                continue
            for i in range(be16(blk, 6)):
                o = 56 + 16 * i
                startino, holemask, free = be32(blk, o), be16(blk, o + 4), be64(blk, o + 8)
                raw = vol.ag_block(agno, startino // vol.inopb, 64 // vol.inopb)
                for b in range(64 // vol.inopb):
                    if not holemask & (1 << (b * vol.inopb // 4)):
                        claim(agno, startino // vol.inopb + b, 1, "inode chunk %d" % startino)
                for k in range(64):
                    if free & (1 << k) or holemask & (1 << (k // 4)):
                        continue
                    d = raw[k * vol.isize:(k + 1) * vol.isize]
                    ino = (agno << (vol.agblklog + vol.inopblog)) + startino + k
                    inodes += 1
                    forkoff = d[82] * 8
                    big = be64(d, 120) & (1 << 4)
                    nd = be64(d, 24) if big else be32(d, 76)
                    na = be32(d, 76) if big else be16(d, 80)
                    end = 176 + forkoff if forkoff else vol.isize
                    for fork, size, fmt, n, name in (
                            (d[176:end], end - 176, d[5], nd, "data"),
                            (d[end:], vol.isize - end, d[83], na, "attr")):
                        if not size:
                            continue
                        for start, count, what in fork_blocks(vol, ino, fork, size, fmt, n):
                            a, b = vol.fsb(start)
                            claim(a, b, count, "inode %d %s fork %s" % (ino, name, what))
    print("walked %d allocated inodes" % inodes)
    for agno in agnos:
        lost = [b for b, who in enumerate(owner[agno]) if who is None]
        trouble += len(lost)
        print("AG %d LEAKED: %d block(s) with no owner and not free" % (agno, len(lost)))
        for b in lost[:64]:
            head = vol.ag_block(agno, b)[:64]
            print("  LEAKED AG %d block %d: %s | neighbours: %s ; %s"
                  % (agno, b, head.hex(), owner[agno][b - 1] if b else "-",
                     owner[agno][b + 1] if b + 1 < len(owner[agno]) else "-"))
    return 1 if trouble else 0


if __name__ == "__main__":
    sys.exit(main())
