#!/usr/bin/env python3
# tests/splice_iolock_repro.py <dir> <seconds> <splicers> <writers> <stall_s>
#
# D-PRE65-SPLICE-READ-TAKES-THE-IOLOCK-AGAIN-INSIDE-THE-GENERIC-READ-IT-CALLS's reproducer, run on
# a node against its own MeshXFS mount (tests/splice_iolock_lap.sh).  On a kernel without
# filemap_splice_read the splice wrapper takes the inode's I/O lock shared and the generic splice
# read it calls takes it shared again inside ->read_iter; a writer that queues on the lock between
# the two makes the second wait behind it while the writer waits for the first.
#
# One file F (8 MiB) in <dir>.  <splicers> processes sendfile() F to /dev/null 64 KiB at a time
# (sendfile is a splice: do_splice_direct -> the file's ->splice_read), and <writers> processes
# pwrite() 4 KiB at aligned offsets of F (each takes the I/O lock exclusive), all for <seconds>.
# Every worker counts its calls in shared memory.  The monitor reads the counts once a second and
# reads nothing on the mount: a worker whose count has not moved for <stall_s> is stuck, and the
# monitor then reports every worker's state and kernel stack from /proc (stat and stack only, both
# safe to read beside a task wedged in the kernel) and exits without waiting for anything.
#
# Lines, each flushed (to stdout; the lap keeps them on the node's own disk):
#   SPLR_START  t= pid= dir= seconds= splicers= writers= stall_s= kernel=
#   SPLR_TICK   t= elapsed_s= splice_calls= write_calls= stalled=   (every 10 s)
#   SPLR_HANG   t= elapsed_s= worker=<splice|write><i> pid= stalled_s= splice_calls= write_calls=
#   SPLR_TASK   worker= pid= state=<R|S|D|...> wchan= stack=[frames, ';'-joined]   (after a hang)
#   SPLR_DONE   t= verdict=<CLEAN|HANG|ERROR> elapsed_s= splice_calls= write_calls= errors=
# Exit: 0 CLEAN, 3 HANG, 1 ERROR (a worker failed before any stall; its error printed).
import ctypes
import multiprocessing as mp
import os
import random
import signal
import sys
import time

CHUNK = 65536
WBYTES = 4096
FSIZE = 8 * 1024 * 1024


def splicer(path, counts, errs, i):
    try:
        fd = os.open(path, os.O_RDONLY)
        out = os.open("/dev/null", os.O_WRONLY)
        off = 0
        while True:
            n = os.sendfile(out, fd, off, CHUNK)
            off = 0 if n <= 0 or off + CHUNK >= FSIZE else off + CHUNK
            counts[i] += 1
    except Exception as e:  # reported by the monitor
        errs[i] = 1
        print("SPLR_ERROR worker=splice%d err=%r" % (i, e), flush=True)


def writer(path, counts, errs, i, base):
    try:
        fd = os.open(path, os.O_WRONLY)
        rnd = random.Random(i)
        buf = bytes([65 + i % 26]) * WBYTES
        while True:
            os.pwrite(fd, buf, rnd.randrange(FSIZE // WBYTES) * WBYTES)
            counts[base + i] += 1
    except Exception as e:
        errs[base + i] = 1
        print("SPLR_ERROR worker=write%d err=%r" % (i, e), flush=True)


def task_line(name, pid):
    try:
        with open("/proc/%d/stat" % pid) as fh:
            st = fh.read()
        state = st[st.rindex(")") + 2:].split()[0]
    except OSError:
        state = "gone"
    try:
        with open("/proc/%d/wchan" % pid) as fh:
            wchan = fh.read().strip() or "-"
    except OSError:
        wchan = "-"
    try:
        with open("/proc/%d/stack" % pid) as fh:
            frames = [l.split()[1] if len(l.split()) > 1 else l.strip() for l in fh if l.strip()]
    except OSError:
        frames = []
    return "SPLR_TASK worker=%s pid=%d state=%s wchan=%s stack=[%s]" % (
        name, pid, state, wchan, ";".join(frames))


def main():
    d, seconds, ns, nw, stall_s = (sys.argv[1], float(sys.argv[2]), int(sys.argv[3]),
                                   int(sys.argv[4]), float(sys.argv[5]))
    path = os.path.join(d, "F")
    fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o644)
    os.write(fd, b"F" * FSIZE)
    os.fsync(fd)
    os.close(fd)
    t0 = time.time()
    print("SPLR_START t=%.3f pid=%d dir=%s seconds=%.0f splicers=%d writers=%d stall_s=%.0f kernel=%s"
          % (t0, os.getpid(), d, seconds, ns, nw, stall_s, os.uname().release), flush=True)
    counts = mp.Array(ctypes.c_ulonglong, ns + nw, lock=False)
    errs = mp.Array(ctypes.c_int, ns + nw, lock=False)
    procs = []
    for i in range(ns):
        p = mp.Process(target=splicer, args=(path, counts, errs, i), daemon=True)
        p.start()
        procs.append(("splice%d" % i, p))
    for i in range(nw):
        p = mp.Process(target=writer, args=(path, counts, errs, i, ns), daemon=True)
        p.start()
        procs.append(("write%d" % i, p))
    last = [0] * (ns + nw)
    moved = [time.time()] * (ns + nw)
    verdict, rc = "CLEAN", 0
    next_tick = t0 + 10
    while time.time() - t0 < seconds:
        time.sleep(1)
        now = time.time()
        for k in range(ns + nw):
            if counts[k] != last[k]:
                last[k] = counts[k]
                moved[k] = now
        sc, wc = sum(counts[:ns]), sum(counts[ns:])
        stalled = [k for k in range(ns + nw) if now - moved[k] >= stall_s]
        if any(errs[k] for k in range(ns + nw)) and not stalled:
            verdict, rc = "ERROR", 1
            break
        if now >= next_tick:
            print("SPLR_TICK t=%.3f elapsed_s=%.0f splice_calls=%d write_calls=%d stalled=%d"
                  % (now, now - t0, sc, wc, len(stalled)), flush=True)
            next_tick += 10
        if stalled:
            k = stalled[0]
            print("SPLR_HANG t=%.3f elapsed_s=%.1f worker=%s pid=%d stalled_s=%.1f splice_calls=%d write_calls=%d"
                  % (now, now - t0, procs[k][0], procs[k][1].pid, now - moved[k], sc, wc), flush=True)
            for name, p in procs:
                print(task_line(name, p.pid), flush=True)
            verdict, rc = "HANG", 3
            break
    sc, wc = sum(counts[:ns]), sum(counts[ns:])
    print("SPLR_DONE t=%.3f verdict=%s elapsed_s=%.1f splice_calls=%d write_calls=%d errors=%d"
          % (time.time(), verdict, time.time() - t0, sc, wc, sum(errs)), flush=True)
    # a task wedged in the kernel ignores SIGKILL; the rest end, and nothing waits on any of them
    for name, p in procs:
        try:
            os.kill(p.pid, signal.SIGKILL)
        except OSError:
            pass
    os._exit(rc)


if __name__ == "__main__":
    main()
