#!/usr/bin/env python3
"""tests/hb_slot_write.py <device> <slot> -- TEST ONLY: write a released disklock heartbeat record into one slot.

Writes a heartbeat record with the MXLK magic, flags 0 (released: neither ACTIVE nor any guard), node 7, fs_gen 1 and
a fixed timestamp into heartbeat slot <slot> of an MXFS volume, the way a node that mounted and left would leave a
record behind, leaving the superblock untouched.  It exists to grade resize_mxfs's second look (the slot table must
read byte for byte as the run planned from it: D-RESIZE-MXFS-RACES-A-MOUNT-OR-RESIZE-BEFORE-ITS-IN-PROGRESS-MARK) on
a volume nobody has mounted.  The slot's record is the slot-th 512-byte unit of the disklock region, which on a volume
formatted for larger logical blocks is the first 512 bytes of a logical block of its own (mxfs_rec_phys); the whole
logical block is read and written back, directly (O_DIRECT), so the platter holds it when this returns.

Prints 'SLOTW_OK off=<byte offset>' and exits 0, or exits 1 with the reason.
"""
import mmap
import os
import struct
import sys

MXLK = 0x4D584C4B


def main():
    # <device> <slot> [--save FILE]: write the record, the slot's block as it was saved to FILE first;
    # <device> <slot> --restore FILE: put the saved block back (prints SLOTW_RESTORED);
    # <device> <slot> --beat SECONDS: an ACTIVE record (flags 1) whose timestamp and epoch advance every 0.5 s for
    #   SECONDS, the way a mounted node's heartbeat does (prints SLOTW_BEAT_DONE), for the offline tools' liveness
    #   proof (tests/mkfs_run_exclusion_check.sh)
    if len(sys.argv) not in (3, 5) or (len(sys.argv) == 5 and sys.argv[3] not in ("--save", "--restore", "--beat")):
        print(__doc__.splitlines()[0] + " [--save FILE | --restore FILE | --beat SECONDS]", file=sys.stderr)
        return 2
    dev, slot = sys.argv[1], int(sys.argv[2])
    mode = sys.argv[3] if len(sys.argv) == 5 else None
    keep = sys.argv[4] if mode else None
    if not 0 <= slot < 64:
        print("slot must be 0..63", file=sys.stderr)
        return 2
    fd = os.open(dev, os.O_RDWR | os.O_DIRECT)
    try:
        env = mmap.mmap(-1, 4096)
        if os.preadv(fd, [env], 0) != 4096:
            print("short read of the envelope", file=sys.stderr)
            return 1
        # struct mxfs_ondisk_super: magic, version, flags, crc, fs_uuid[16], device_size, xfs_data_size,
        # journal_offset, journal_size, disklock_offset (byte 64)
        if struct.unpack_from("<I", env, 0)[0] not in (0x5346584D,):
            print("no MXFS envelope at byte 0", file=sys.stderr)
            return 1
        dl = struct.unpack_from("<Q", env, 64)[0]
        lbs = 512                                   # a regular file: 512-byte units
        try:
            import fcntl
            buf = bytearray(4)
            fcntl.ioctl(fd, 0x1268, buf)            # BLKSSZGET
            lbs = struct.unpack("<i", buf)[0]
        except OSError:
            pass
        off = dl + slot * max(lbs, 512)
        blk = mmap.mmap(-1, max(lbs, 512))
        base = off - off % lbs
        if os.preadv(fd, [blk], base) != len(blk):
            print("short read of the slot's block", file=sys.stderr)
            return 1
        if mode == "--restore":
            with open(keep, "rb") as f:
                saved = f.read()
            if len(saved) != len(blk):
                print("the saved block is %d bytes, the slot's %d" % (len(saved), len(blk)), file=sys.stderr)
                return 1
            blk[:] = saved
            if os.pwritev(fd, [blk], base) != len(blk):
                print("short write of the slot's block", file=sys.stderr)
                return 1
            os.fsync(fd)
            print("SLOTW_RESTORED off=%d" % off)
            return 0
        if mode == "--beat":
            import time
            end = time.time() + float(keep)
            epoch = 1
            while time.time() < end:
                rec = struct.pack("<IIIIQQ", MXLK, 1, 7, 1, int(time.time() * 1000), epoch)
                blk[off - base:off - base + len(rec)] = rec
                if os.pwritev(fd, [blk], base) != len(blk):
                    print("short write of the slot's block", file=sys.stderr)
                    return 1
                os.fsync(fd)
                epoch += 1
                time.sleep(0.5)
            print("SLOTW_BEAT_DONE off=%d beats=%d" % (off, epoch - 1))
            return 0
        if mode == "--save":
            with open(keep, "wb") as f:
                f.write(bytes(blk))
        rec = struct.pack("<IIIIQ", MXLK, 0, 7, 1, 123456789)
        blk[off - base:off - base + len(rec)] = rec
        if os.pwritev(fd, [blk], base) != len(blk):
            print("short write of the slot's block", file=sys.stderr)
            return 1
        os.fsync(fd)
    finally:
        os.close(fd)
    print("SLOTW_OK off=%d" % off)
    return 0


if __name__ == "__main__":
    sys.exit(main())
