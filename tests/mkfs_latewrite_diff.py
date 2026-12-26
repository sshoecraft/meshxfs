#!/usr/bin/env python3
"""tests/mkfs_latewrite_diff.py READ0_IMG READ1_IMG MIB [MIB...]

For tests/mkfs_latewrite_lap.sh, run on the lap's node: the byte-level difference of each changed MiB between the
lap's two raw reads of [0, xfs_data_offset), so a changed MiB is attributed by what landed in it and not by its hash
alone.

Per MiB one DIFF line: how many 512-byte sectors and bytes differ, and the absolute LBAs (512-byte units) of the
first 16 sectors that differ.  For the first two of those sectors, SECTOR lines: the first 64 bytes as READ0 and READ1
read them, how many of the 512 bytes are zero in each, and where the bytes READ1 read there also occur in READ0 at a
512-byte boundary (SOURCE).  A late original that carried the bytes the format meant for that sector lands nothing
new; one whose data pages were reused before its frames left the host (the initiator sends a write's data from the
caller's own pages, and a write failed and retried on another path completes, so its buffer is freed and refilled
while the first copy's frames still sit in the cut path's queue) lands whatever the page held when the frames were
sent, and SOURCE then names the record those bytes belong to.

Exit 0 when every MiB was read from both images, 2 on a usage or read error.
"""
import mmap
import sys

SECTOR = 512
MIB = 1 << 20


def source_of(img, data):
    """Where `data` (one sector) occurs in `img` at a sector boundary: 'zero', 'read0_offset=N' or 'none'."""
    if data.count(0) == len(data):
        return "zero"
    pos = img.find(data)
    while pos >= 0 and pos % SECTOR:
        pos = img.find(data, pos + 1)
    return "read0_offset=%d" % pos if pos >= 0 else "none"


def printable(data):
    return "".join(chr(c) if 32 <= c < 127 else "." for c in data)


def main():
    if len(sys.argv) < 4:
        print("usage: mkfs_latewrite_diff.py READ0_IMG READ1_IMG MIB [MIB...]", file=sys.stderr)
        return 2
    try:
        f0 = open(sys.argv[1], "rb")
        f1 = open(sys.argv[2], "rb")
        img0 = mmap.mmap(f0.fileno(), 0, access=mmap.ACCESS_READ)
        img1 = mmap.mmap(f1.fileno(), 0, access=mmap.ACCESS_READ)
    except (OSError, ValueError) as e:
        print("DIFFERR cannot map the images: %s" % e)
        return 2
    rc = 0
    for arg in sys.argv[3:]:
        mib = int(arg)
        base = mib * MIB
        end = min(base + MIB, len(img0), len(img1))
        if end <= base:
            print("DIFFERR mib=%d outside the images (%d and %d bytes)" % (mib, len(img0), len(img1)))
            rc = 2
            continue
        secs = [o for o in range(base, end, SECTOR) if img0[o:o + SECTOR] != img1[o:o + SECTOR]]
        nbytes = 0
        for o in secs:
            a = img0[o:o + SECTOR]
            b = img1[o:o + SECTOR]
            nbytes += sum(1 for k in range(len(a)) if a[k] != b[k])
        print("DIFF mib=%d sectors=%d bytes=%d lbas=%s" % (
            mib, len(secs), nbytes, ",".join(str(o // SECTOR) for o in secs[:16]) or "none"))
        for o in secs[:2]:
            old = img0[o:o + SECTOR]
            new = img1[o:o + SECTOR]
            lba = o // SECTOR
            print("SECTOR lba=%d off=%d read0=%s" % (lba, o, old[:64].hex()))
            print("SECTOR lba=%d off=%d read1=%s" % (lba, o, new[:64].hex()))
            print("SECTOR lba=%d read0_zero=%d read1_zero=%d read0_text=[%s] read1_text=[%s] read1_source=%s" % (
                lba, old.count(0), new.count(0), printable(old[:16]), printable(new[:16]),
                source_of(img0, new)))
    print("DIFFEND")
    return rc


if __name__ == "__main__":
    sys.exit(main())
