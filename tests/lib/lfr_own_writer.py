#!/usr/bin/env python3
"""Append one line to each of a survivor's own files, or read them back.

    lfr_own_writer.py append <dir> <prefix> <count> <line> <timeout-s>
    lfr_own_writer.py read   <dir> <prefix> <count>

tests/lio_fence_refusal.sh (LFR_C_DEPART=1) runs it on the survivor that did
not run the fence, on files that survivor made before the cut, once after the
death and once after the prover's clean departure.  A file whose lock page the
dead node masters is refused while the dead node's recovery is blocked, so the
first pass sorts the files into those written and those refused.  The second
pass shows whether the departure's re-mapping of page mastership moved any of
the written ones onto the dead node (their writes then refused although a live
node owns their page).

append: for each file <dir>/<prefix>1 .. <prefix><count>, open it for append,
write <line> and a newline, fsync it and close it, all inside <timeout-s> (an
alarm; a wait the kernel does not interrupt is left to the caller's bound), and
print one line per file:
    OWN <name> rc=<0 or errno> stage=<open|write|fsync|close|done> ms=<ms>
stage is where it stopped: a failure at fsync or close may leave the line in
the file, one at open or write cannot.  Then
    OWN-END n=<count> ok=<n> eio=<n> other=<n> timeout=<n>

read: for each file print its content's sha256 and line count, or the errno:
    OWNR <name> rc=<0 or errno> sha256=<hex> lines=<n>
then OWNR-END n=<count>.
"""
import errno
import hashlib
import os
import signal
import sys
import time


class Timeout(Exception):
    pass


def on_alarm(signum, frame):
    raise Timeout()


def append(d, prefix, count, line, limit):
    signal.signal(signal.SIGALRM, on_alarm)
    data = (line + "\n").encode()
    ok = eio = other = tmo = 0
    for i in range(1, count + 1):
        name = "%s%d" % (prefix, i)
        path = os.path.join(d, name)
        stage = "open"
        rc = 0
        fd = -1
        t0 = time.monotonic()
        signal.alarm(limit)
        try:
            fd = os.open(path, os.O_WRONLY | os.O_APPEND)
            stage = "write"
            os.write(fd, data)
            stage = "fsync"
            os.fsync(fd)
            stage = "close"
            os.close(fd)
            fd = -1
            stage = "done"
        except Timeout:
            rc = errno.ETIMEDOUT
        except OSError as e:
            rc = e.errno
        finally:
            signal.alarm(0)
            if fd >= 0:
                try:
                    os.close(fd)
                except OSError:
                    pass
        ms = int((time.monotonic() - t0) * 1000)
        if rc == 0:
            ok += 1
        elif rc == errno.EIO:
            eio += 1
        elif rc == errno.ETIMEDOUT:
            tmo += 1
        else:
            other += 1
        print("OWN %s rc=%d stage=%s ms=%d" % (name, rc, stage, ms), flush=True)
    print("OWN-END n=%d ok=%d eio=%d other=%d timeout=%d" % (count, ok, eio, other, tmo),
          flush=True)


def read(d, prefix, count):
    for i in range(1, count + 1):
        name = "%s%d" % (prefix, i)
        try:
            with open(os.path.join(d, name), "rb") as f:
                b = f.read()
            print("OWNR %s rc=0 sha256=%s lines=%d" %
                  (name, hashlib.sha256(b).hexdigest(), b.count(b"\n")), flush=True)
        except OSError as e:
            print("OWNR %s rc=%d sha256=- lines=-" % (name, e.errno), flush=True)
    print("OWNR-END n=%d" % count, flush=True)


def main():
    mode = sys.argv[1]
    if mode == "append":
        append(sys.argv[2], sys.argv[3], int(sys.argv[4]), sys.argv[5], int(sys.argv[6]))
    elif mode == "read":
        read(sys.argv[2], sys.argv[3], int(sys.argv[4]))
    else:
        sys.exit("usage: lfr_own_writer.py append|read ...")


main()
