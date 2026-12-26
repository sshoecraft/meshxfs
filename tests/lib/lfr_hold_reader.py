#!/usr/bin/env python3
"""Hold one file open and read it at a steady period until told to stop.

    lfr_hold_reader.py <file> <stop-file> <limit-s> <period-ms>

tests/lio_fence_refusal.sh (LFR_C_SEAL_READER=1) runs it on the survivor that
seals the dead node, on a file the dead node masters, so that a read-only grant
made for the dead node is in that survivor's lock table when the seal comes.  A
file the survivor reads and closes loses its grant about 2 ms later, because on
the TCP lock manager the last close drives a release to publish the open-mark
clear (xfs/xfs_mxfs_open.c mxfs_dlm_open_last_close): lapq_ssg1 laps 2 and 4
sealed with all of them already gone.  Held open, the file has no last close.

The period keeps the reads few: every read of a file whose master is a blocked
dead node logs a line at the entry gate (P-RBLK-DEAD-MASTER-OWN-GRANT), and the
rig prints every repeat, so reads back to back would bury the lap's mark in the
kernel ring.  The period also bounds how late the first read after a give-back
comes.

It writes BEGIN before the open, START after it, its first failed read and its
end into the kernel log as 'LFR-HOLD-READER ...' lines, so their order against
the seal's own lines is read on one clock, and the same lines to stdout.  It
stops at the first failed read, when <stop-file> exists, or after <limit-s>
seconds, whichever comes first.
"""
import os
import sys
import time


def log(msg):
    line = "LFR-HOLD-READER " + msg
    print(line, flush=True)
    try:
        with open("/dev/kmsg", "w") as kmsg:
            kmsg.write(line + "\n")
    except OSError:
        pass


def main():
    path, stop = sys.argv[1], sys.argv[2]
    limit, period = float(sys.argv[3]), float(sys.argv[4]) / 1000.0
    log("BEGIN file=%s" % path)
    fd = os.open(path, os.O_RDONLY)
    ino = os.fstat(fd).st_ino
    t0 = time.monotonic()
    n = 0
    why = "limit"
    log("START ino=%d file=%s period_ms=%d" % (ino, path, int(period * 1000)))
    while True:
        if os.path.exists(stop):
            why = "stop"
            break
        if time.monotonic() - t0 > limit:
            break
        try:
            os.pread(fd, 4096, 0)
        except OSError as e:
            log("ERR ino=%d errno=%d n=%d ms=%d" %
                (ino, e.errno, n, int((time.monotonic() - t0) * 1000)))
            why = "error"
            break
        n += 1
        time.sleep(period)
    log("END ino=%d why=%s n=%d ms=%d" %
        (ino, why, n, int((time.monotonic() - t0) * 1000)))
    os.close(fd)


main()
