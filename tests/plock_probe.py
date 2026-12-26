#!/usr/bin/env python3
"""plock_probe.py -- one node's side of tests/plock_exclusion_lap.sh: take, test and hold POSIX
(fcntl), OFD and flock() locks on a file of the shared mount, and run a lock-guarded counter.

Every line it prints starts with PLK_ so the lap can grep it out of an ssh capture.

  plock_probe.py hold    FILE KIND TYPE START LEN SECONDS   take the lock (blocking), print PLK_HELD,
                                                            hold it SECONDS, release, print PLK_RELEASED
  plock_probe.py try     FILE KIND TYPE START LEN           one non-blocking attempt: PLK_TRY got|busy
  plock_probe.py wait    FILE KIND TYPE START LEN TIMEOUT   one blocking attempt, given up after TIMEOUT s:
                                                            PLK_WAIT got waited_ms=N | timeout | error
  plock_probe.py getlk   FILE KIND TYPE START LEN           F_GETLK / F_OFD_GETLK: PLK_GETLK type=unlck|rdlck|wrlck
  plock_probe.py counter-init FILE                          a 4096-byte counter block holding 0
  plock_probe.py counter FILE N LEDGER [posix|flock]        N rounds of: an exclusive lock on the whole file
                                                            (lockf(LOCK_EX), or flock(LOCK_EX) with flock),
                                                            O_DIRECT read of the block, write value+1 with
                                                            fsync, unlock; 'INC <value>' per round to LEDGER
  plock_probe.py verify  LEDGER...                          (on the host) every value 1..total exactly once

KIND is posix (fcntl F_SETLK/F_SETLKW/F_GETLK, owned by the process), ofd (F_OFD_*, owned by the open
file description) or flock (whole file; START and LEN are ignored).  TYPE is rd or wr.  LEN 0 means to
the end of the file and beyond, as in struct flock.
"""
import errno
import fcntl
import mmap
import os
import signal
import struct
import sys
import time

# Linux x86_64 values; the fcntl module carries F_GETLK/F_SETLK/F_SETLKW, the OFD ones only on 3.9+.
F_OFD_GETLK = getattr(fcntl, "F_OFD_GETLK", 36)
F_OFD_SETLK = getattr(fcntl, "F_OFD_SETLK", 37)
F_OFD_SETLKW = getattr(fcntl, "F_OFD_SETLKW", 38)
# struct flock on x86_64: short l_type, short l_whence, off_t l_start, off_t l_len, pid_t l_pid, padded
# to 32 bytes.
FLOCK_FMT = "hhqqi4x"
TYPES = {"rd": fcntl.F_RDLCK, "wr": fcntl.F_WRLCK}
TNAME = {fcntl.F_RDLCK: "rdlck", fcntl.F_WRLCK: "wrlck", fcntl.F_UNLCK: "unlck"}
BS = 4096


def out(s):
    print("PLK_" + s, flush=True)


def now_ms():
    return int(time.monotonic() * 1000)


def open_for(path, kind, typ):
    # a write lock needs the file open for writing, a read lock for reading; O_RDWR serves both
    return os.open(path, os.O_RDWR)


def flock_struct(typ, start, length):
    return struct.pack(FLOCK_FMT, typ, os.SEEK_SET, start, length, 0)


def lock_op(fd, kind, typ, start, length, block):
    """Take the lock; raises OSError on a refusal (EAGAIN/EACCES for a busy non-blocking attempt)."""
    if kind == "flock":
        op = fcntl.LOCK_EX if typ == fcntl.F_WRLCK else fcntl.LOCK_SH
        fcntl.flock(fd, op if block else op | fcntl.LOCK_NB)
    elif kind == "posix":
        fcntl.fcntl(fd, fcntl.F_SETLKW if block else fcntl.F_SETLK, flock_struct(typ, start, length))
    elif kind == "ofd":
        fcntl.fcntl(fd, F_OFD_SETLKW if block else F_OFD_SETLK, flock_struct(typ, start, length))
    else:
        raise SystemExit("unknown kind %s" % kind)


def unlock_op(fd, kind, start, length):
    if kind == "flock":
        fcntl.flock(fd, fcntl.LOCK_UN)
    elif kind == "posix":
        fcntl.fcntl(fd, fcntl.F_SETLK, flock_struct(fcntl.F_UNLCK, start, length))
    else:
        fcntl.fcntl(fd, F_OFD_SETLK, flock_struct(fcntl.F_UNLCK, start, length))


def args5(a):
    path, kind, t, start, length = a[0], a[1], a[2], int(a[3]), int(a[4])
    if t not in TYPES:
        raise SystemExit("TYPE must be rd or wr: %s" % t)
    return path, kind, TYPES[t], start, length


def cmd_hold(a):
    path, kind, typ, start, length = args5(a)
    secs = float(a[5])
    fd = open_for(path, kind, typ)
    t0 = now_ms()
    lock_op(fd, kind, typ, start, length, True)
    out("HELD kind=%s type=%s start=%d len=%d pid=%d waited_ms=%d" % (kind, TNAME[typ], start, length,
                                                                       os.getpid(), now_ms() - t0))
    time.sleep(secs)
    unlock_op(fd, kind, start, length)
    out("RELEASED kind=%s held_ms=%d" % (kind, now_ms() - t0))
    os.close(fd)
    return 0


def cmd_try(a):
    path, kind, typ, start, length = args5(a)
    fd = open_for(path, kind, typ)
    try:
        lock_op(fd, kind, typ, start, length, False)
    except OSError as e:
        if e.errno in (errno.EAGAIN, errno.EACCES, errno.EWOULDBLOCK):
            out("TRY busy kind=%s type=%s start=%d len=%d errno=%s" % (kind, TNAME[typ], start, length,
                                                                       errno.errorcode.get(e.errno, e.errno)))
            os.close(fd)
            return 0
        out("TRY error kind=%s errno=%s" % (kind, errno.errorcode.get(e.errno, e.errno)))
        os.close(fd)
        return 1
    out("TRY got kind=%s type=%s start=%d len=%d" % (kind, TNAME[typ], start, length))
    unlock_op(fd, kind, start, length)
    os.close(fd)
    return 0


class Timeout(Exception):
    pass


def on_alarm(signum, frame):
    raise Timeout()


def cmd_wait(a):
    path, kind, typ, start, length = args5(a)
    limit = float(a[5])
    fd = open_for(path, kind, typ)
    signal.signal(signal.SIGALRM, on_alarm)
    signal.setitimer(signal.ITIMER_REAL, limit)
    t0 = now_ms()
    try:
        lock_op(fd, kind, typ, start, length, True)
    except Timeout:
        out("WAIT timeout kind=%s waited_ms=%d" % (kind, now_ms() - t0))
        os.close(fd)
        return 0
    except OSError as e:
        signal.setitimer(signal.ITIMER_REAL, 0)
        out("WAIT error kind=%s errno=%s waited_ms=%d" % (kind, errno.errorcode.get(e.errno, e.errno),
                                                         now_ms() - t0))
        os.close(fd)
        return 1
    signal.setitimer(signal.ITIMER_REAL, 0)
    out("WAIT got kind=%s type=%s waited_ms=%d" % (kind, TNAME[typ], now_ms() - t0))
    unlock_op(fd, kind, start, length)
    os.close(fd)
    return 0


def cmd_getlk(a):
    path, kind, typ, start, length = args5(a)
    if kind == "flock":
        raise SystemExit("flock has no GETLK")
    fd = open_for(path, kind, typ)
    r = fcntl.fcntl(fd, fcntl.F_GETLK if kind == "posix" else F_OFD_GETLK, flock_struct(typ, start, length))
    lt, lw, ls, ll, lp = struct.unpack(FLOCK_FMT, r)
    out("GETLK kind=%s asked=%s start=%d len=%d type=%s got_start=%d got_len=%d pid=%d" %
        (kind, TNAME[typ], start, length, TNAME.get(lt, str(lt)), ls, ll, lp))
    os.close(fd)
    return 0


def aligned_buf():
    return mmap.mmap(-1, BS)


def cmd_counter_init(a):
    path = a[0]
    fd = os.open(path, os.O_RDWR | os.O_CREAT | os.O_EXCL | os.O_DIRECT, 0o644)
    b = aligned_buf()
    b[:16] = struct.pack("<QQ", 0x504c4b434e545200, 0)
    os.pwritev(fd, [b], 0)
    os.fsync(fd)
    os.close(fd)
    out("COUNTER_INIT path=%s" % path)
    return 0


def cmd_counter(a):
    path, n, ledger = a[0], int(a[1]), a[2]
    kind = a[3] if len(a) > 3 else "posix"
    if kind == "posix":
        take, drop = (lambda fd: fcntl.lockf(fd, fcntl.LOCK_EX)), (lambda fd: fcntl.lockf(fd, fcntl.LOCK_UN))
    elif kind == "flock":
        take, drop = (lambda fd: fcntl.flock(fd, fcntl.LOCK_EX)), (lambda fd: fcntl.flock(fd, fcntl.LOCK_UN))
    else:
        raise SystemExit("counter KIND must be posix or flock: %s" % kind)
    fd = os.open(path, os.O_RDWR | os.O_DIRECT)
    b = aligned_buf()
    lg = open(ledger, "w")
    t0 = now_ms()
    first = last = None
    bad = 0
    for i in range(n):
        take(fd)
        try:
            got = os.preadv(fd, [b], 0)
            magic, v = struct.unpack("<QQ", b[:16])
            if got != BS or magic != 0x504c4b434e545200:
                bad += 1
                out("COUNTER_BAD round=%d got=%d magic=%x" % (i, got, magic))
                break
            v += 1
            b[:16] = struct.pack("<QQ", 0x504c4b434e545200, v)
            os.pwritev(fd, [b], 0)
            os.fsync(fd)
            lg.write("INC %d\n" % v)
            if first is None:
                first = v
            last = v
        finally:
            drop(fd)
    lg.close()
    os.close(fd)
    out("COUNTER kind=%s rounds=%d wall_ms=%d first=%s last=%s bad=%d" % (kind, n, now_ms() - t0, first, last,
                                                                          bad))
    return 1 if bad else 0


def cmd_verify(a):
    seen = {}
    total = 0
    for ledger in a:
        with open(ledger) as f:
            for line in f:
                p = line.split()
                if len(p) == 2 and p[0] == "INC":
                    v = int(p[1])
                    seen[v] = seen.get(v, 0) + 1
                    total += 1
    dup = sum(1 for v, c in seen.items() if c > 1)
    dup_writes = sum(c - 1 for c in seen.values() if c > 1)
    missing = sum(1 for v in range(1, total + 1) if v not in seen)
    beyond = sum(1 for v in seen if v > total or v < 1)
    out("VERIFY increments=%d distinct=%d values_written_twice_or_more=%d extra_writes=%d missing=%d "
        "out_of_range=%d" % (total, len(seen), dup, dup_writes, missing, beyond))
    return 0 if total > 0 and dup == 0 and missing == 0 and beyond == 0 else 1


def main():
    if len(sys.argv) < 3:
        print(__doc__)
        return 2
    cmd, a = sys.argv[1], sys.argv[2:]
    fn = {"hold": cmd_hold, "try": cmd_try, "wait": cmd_wait, "getlk": cmd_getlk,
          "counter-init": cmd_counter_init, "counter": cmd_counter, "verify": cmd_verify}.get(cmd)
    if not fn:
        print(__doc__)
        return 2
    return fn(a)


if __name__ == "__main__":
    sys.exit(main())
