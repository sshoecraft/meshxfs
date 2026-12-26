#!/usr/bin/env python3
"""lease_probe.py -- one node's side of tests/lease_break_lap.sh: take a file lease (fcntl F_SETLEASE)
on a file of the shared mount and say whether a conflicting open broke it, or open a file the way a
lease's breaker does.

Every line it prints starts with LSE_ so the lap can grep it out of an ssh capture.

  lease_probe.py hold FILE TYPE SECONDS   open FILE (read-only for rd, read-write for wr) and F_SETLEASE
                                          TYPE: LSE_LEASE refused errno=E, or LSE_HELD; then wait up to
                                          SECONDS for the lease-break signal (SIGIO): LSE_BROKEN after_ms=N
                                          or LSE_NOT_BROKEN held_ms=N; then F_SETLEASE F_UNLCK and
                                          LSE_RELEASED held_ms=N broken=0|1
  lease_probe.py open FILE MODE [TEXT]    open FILE for rd or wr, as a lease's breaker: LSE_OPEN mode=M
                                          open_ms=N; for wr, TEXT (default the clock) written at offset 0
                                          and fsync'd: wrote=N

TYPE is rd (F_RDLCK: the holder is told of an open for writing or a truncate) or wr (F_WRLCK: of any
open).  A broken holder gives its lease up at once, so a breaker the kernel made wait for it is let go
within a scheduling delay, never the lease-break-time.
"""
import errno
import fcntl
import os
import signal
import sys
import time

F_SETLEASE = getattr(fcntl, "F_SETLEASE", 1024)
F_GETLEASE = getattr(fcntl, "F_GETLEASE", 1025)
TYPES = {"rd": fcntl.F_RDLCK, "wr": fcntl.F_WRLCK}
TNAME = {fcntl.F_RDLCK: "rdlck", fcntl.F_WRLCK: "wrlck", fcntl.F_UNLCK: "unlck"}

broken_at = []


def out(s):
    print("LSE_" + s, flush=True)


def now_ms():
    return int(time.monotonic() * 1000)


def on_sigio(signum, frame):
    if not broken_at:
        broken_at.append(now_ms())


def ename(e):
    return errno.errorcode.get(e, str(e))


def cmd_hold(a):
    path, t, secs = a[0], a[1], float(a[2])
    if t not in TYPES:
        raise SystemExit("TYPE must be rd or wr: %s" % t)
    # the handler first: a break can come the moment the lease is granted
    signal.signal(signal.SIGIO, on_sigio)
    fd = os.open(path, os.O_RDONLY if t == "rd" else os.O_RDWR)
    try:
        fcntl.fcntl(fd, F_SETLEASE, TYPES[t])
    except OSError as e:
        out("LEASE refused type=%s errno=%s pid=%d" % (TNAME[TYPES[t]], ename(e.errno), os.getpid()))
        os.close(fd)
        return 0
    t0 = now_ms()
    out("HELD type=%s pid=%d getlease=%s" % (TNAME[TYPES[t]], os.getpid(),
                                             TNAME.get(fcntl.fcntl(fd, F_GETLEASE), "?")))
    deadline = t0 + int(secs * 1000)
    while not broken_at and now_ms() < deadline:
        time.sleep(0.02)
    if broken_at:
        # what the kernel is breaking it to, read before giving it up
        to = TNAME.get(fcntl.fcntl(fd, F_GETLEASE), "?")
        fcntl.fcntl(fd, F_SETLEASE, fcntl.F_UNLCK)
        out("BROKEN after_ms=%d getlease=%s" % (broken_at[0] - t0, to))
    else:
        out("NOT_BROKEN held_ms=%d" % (now_ms() - t0))
        fcntl.fcntl(fd, F_SETLEASE, fcntl.F_UNLCK)
    out("RELEASED held_ms=%d broken=%d" % (now_ms() - t0, 1 if broken_at else 0))
    os.close(fd)
    return 0


def cmd_open(a):
    path, mode = a[0], a[1]
    text = a[2] if len(a) > 2 else "lease_probe %d\n" % time.time_ns()
    if mode not in ("rd", "wr"):
        raise SystemExit("MODE must be rd or wr: %s" % mode)
    t0 = now_ms()
    try:
        fd = os.open(path, os.O_RDONLY if mode == "rd" else os.O_WRONLY)
    except OSError as e:
        out("OPEN error mode=%s errno=%s open_ms=%d" % (mode, ename(e.errno), now_ms() - t0))
        return 1
    open_ms = now_ms() - t0
    wrote = 0
    if mode == "wr":
        wrote = os.pwrite(fd, text.encode(), 0)
        os.fsync(fd)
    out("OPEN mode=%s open_ms=%d wrote=%d" % (mode, open_ms, wrote))
    os.close(fd)
    return 0


def main():
    if len(sys.argv) < 3:
        print(__doc__, file=sys.stderr)
        return 2
    cmd, a = sys.argv[1], sys.argv[2:]
    if cmd == "hold" and len(a) == 3:
        return cmd_hold(a)
    if cmd == "open" and len(a) in (2, 3):
        return cmd_open(a)
    print(__doc__, file=sys.stderr)
    return 2


if __name__ == "__main__":
    sys.exit(main())
