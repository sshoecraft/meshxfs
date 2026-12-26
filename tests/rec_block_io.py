#!/usr/bin/env python3
"""tests/rec_block_io.py -- one logical block of an MXFS record region, read or changed through O_DIRECT.

On a volume formatted for 4096-byte logical blocks a 512-byte record is the first 512 bytes of a block of its own and
the rest of the block (its tail) is zero (docs/4kn-support.md).  A harness uses this to plant a nonzero tail, to stand
in for a node writing a record, and to read back what the device holds, none of it through a page cache.

    rec_block_io.py <device> <byte offset of the block> <block size> show
        prints  rec=<sha256 of the first 512 bytes, 16 hex digits> tail=<zero|nonzero>
    rec_block_io.py <device> <offset> <block size> tail <byte>
        sets 16 bytes of the tail (block bytes 1024..1039) to <byte>; the record is left as read
    rec_block_io.py <device> <offset> <block size> record <byte>
        sets the record (block bytes 0..511) to <byte>; the tail is left as read
"""
import hashlib
import mmap
import os
import sys


def main():
    if len(sys.argv) < 5:
        sys.exit(__doc__)
    dev, off, lbs, op = sys.argv[1], int(sys.argv[2]), int(sys.argv[3]), sys.argv[4]
    if lbs % 512 or off % lbs:
        sys.exit("rec_block_io: the offset must be a whole number of blocks")
    fd = os.open(dev, (os.O_RDONLY if op == "show" else os.O_RDWR) | os.O_DIRECT)
    blk = mmap.mmap(-1, lbs)
    if os.preadv(fd, [blk], off) != lbs:
        sys.exit("rec_block_io: short read at %d" % off)
    if op == "show":
        print("rec=%s tail=%s" % (hashlib.sha256(bytes(blk[:512])).hexdigest()[:16],
                                  "nonzero" if any(blk[512:lbs]) else "zero"))
        return
    if len(sys.argv) < 6:
        sys.exit(__doc__)
    fill = int(sys.argv[5], 0)
    if op == "tail":
        if lbs < 1040:
            sys.exit("rec_block_io: a %d-byte block has no tail" % lbs)
        blk[1024:1040] = bytes([fill]) * 16
    elif op == "record":
        blk[0:512] = bytes([fill]) * 512
    else:
        sys.exit(__doc__)
    if os.pwritev(fd, [blk], off) != lbs:
        sys.exit("rec_block_io: short write at %d" % off)
    os.fsync(fd)


if __name__ == "__main__":
    main()
