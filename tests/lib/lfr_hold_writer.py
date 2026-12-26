#!/usr/bin/env python3
"""Append a second version to each of a directory's files and hold every file
open, unflushed, until told to stop.

    lfr_hold_writer.py <dir> <prefix> <n> <label> <stop-file> <limit-s>

tests/lio_fence_refusal.sh (LFR_D_STALE=1) runs it on the survivor D after the
death, once the dead node's recovery is blocked.  Each file <dir>/<prefix><i>
(i = 1..n) was written with one line and fsynced before the cut; this appends
'lfr-<label>-v2 <i>' to it, without fsync, and keeps the file open.  On the TCP
lock manager the last close of a file gives its grant back, flushing first
(xfs/xfs_mxfs_open.c mxfs_dlm_open_last_close), so a writer that closed its
files would leave nothing held.  Held open, D keeps each file's exclusive grant
and its unflushed append until another node's request revokes the grant (which
flushes it), or the stop file appears.

A file whose page the dead node owns refuses the append (EIO): its lock cannot
be had while the recovery is blocked, and such a file is closed at once.  Each
file's outcome is one 'HOLDW <prefix><i> ino=<n> rc=<errno or 0>' line on
stdout; 'HOLDW-WROTE n=<written> eio=<n> other=<n>' follows once every append
has been tried, so the caller can start what it measures while the files are
held; 'HOLDW-END why=<stop|limit> held=<n>' when it closes them.  BEGIN, WROTE
and END also go to the kernel log as 'LFR-HOLD-WRITER ...' lines, on the clock
of the kernel's own lines.
"""
import errno
import os
import sys
import time


def kmsg(msg):
    try:
        with open("/dev/kmsg", "w") as k:
            k.write("LFR-HOLD-WRITER " + msg + "\n")
    except OSError:
        pass


def main():
    d, prefix, n, label = sys.argv[1], sys.argv[2], int(sys.argv[3]), sys.argv[4]
    stop, limit = sys.argv[5], float(sys.argv[6])
    kmsg("BEGIN dir=%s n=%d" % (d, n))
    held = []
    wrote = eio = other = 0
    for i in range(1, n + 1):
        name = "%s%d" % (prefix, i)
        rc = 0
        ino = 0
        fd = -1
        try:
            fd = os.open(os.path.join(d, name), os.O_WRONLY | os.O_APPEND)
            ino = os.fstat(fd).st_ino
            os.write(fd, ("lfr-%s-v2 %d\n" % (label, i)).encode())
        except OSError as e:
            rc = e.errno
        if rc == 0:
            held.append(fd)
            wrote += 1
        else:
            if fd >= 0:
                os.close(fd)
            if rc == errno.EIO:
                eio += 1
            else:
                other += 1
        print("HOLDW %s ino=%d rc=%d" % (name, ino, rc), flush=True)
    print("HOLDW-WROTE n=%d eio=%d other=%d" % (wrote, eio, other), flush=True)
    kmsg("WROTE n=%d eio=%d other=%d" % (wrote, eio, other))
    t0 = time.monotonic()
    why = "limit"
    while time.monotonic() - t0 < limit:
        if os.path.exists(stop):
            why = "stop"
            break
        time.sleep(0.2)
    for fd in held:
        os.close(fd)
    print("HOLDW-END why=%s held=%d" % (why, len(held)), flush=True)
    kmsg("END why=%s held=%d" % (why, len(held)))


main()
