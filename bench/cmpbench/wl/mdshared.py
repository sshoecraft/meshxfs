#!/usr/bin/env python3
"""md-shared: every node creates, stats and unlinks files of its own in ONE shared directory,
all nodes at once, each phase over a fixed window that every node spends working.

mdtest cannot measure this.  Its phases end when the last rank finishes a fixed share, and in
one shared directory the ranks do not progress equally: the lock arbitration between the
nodes splits the directory's throughput unevenly and differently every run, so each phase
ended with one rank working alone, uncontended, for a run-dependent part of its time, and the
reported rate mixed the two.  Here every node works from the same start instant to the same
end instant, and the phase's rate is what all of them completed in that window together.

One phase per invocation; the driver (wl/md.sh) starts every node's invocation with the same
--start-at and waits for all of them before the next phase, so the phases never overlap.

  mdshared.py --phase create --dir D --rank R --seconds S --start-at EPOCH [--cap N]
  mdshared.py --phase stat   --dir D --rank R --seconds S --start-at EPOCH --count C
  mdshared.py --phase unlink --dir D --rank R --seconds S --start-at EPOCH --count C

create   makes empty files f.<rank>.<i>, i = 0, 1, ... (O_CREAT|O_EXCL), until the window ends
         or --cap files (default 1,000,000) exist; prints how many it made
stat     stats this node's files 0..C-1 over and over until the window ends
unlink   unlinks this node's files in order until the window ends; running out of files
         before the window ends is reported (the window was not spent working)

Every phase ends with a syncfs of the directory's filesystem, timed separately (sync_s): what
the window did is durable when the phase ends, and a filesystem that defers its writes pays
for them inside the phase.  Prints one JSON object: ops completed in the window, the window's
actual length, the sync time, per-op latency percentiles (us), and any error.
"""
import argparse
import ctypes
import json
import os
import socket
import sys
import time

LIBC = ctypes.CDLL("libc.so.6", use_errno=True)


def pct(sorted_us, p):
    if not sorted_us:
        return None
    return sorted_us[min(len(sorted_us) - 1, int(round(p / 100.0 * (len(sorted_us) - 1))))]


def syncfs(path):
    fd = os.open(path, os.O_RDONLY | os.O_DIRECTORY)
    try:
        if LIBC.syncfs(fd) != 0:
            e = ctypes.get_errno()
            raise OSError(e, os.strerror(e))
    finally:
        os.close(fd)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--phase", required=True, choices=("create", "stat", "unlink"))
    ap.add_argument("--dir", required=True)
    ap.add_argument("--rank", type=int, required=True)
    ap.add_argument("--seconds", type=float, required=True)
    ap.add_argument("--start-at", type=float, required=True)
    ap.add_argument("--count", type=int, default=0)
    ap.add_argument("--cap", type=int, default=1000000)
    a = ap.parse_args()

    out = {"host": socket.gethostname(), "rank": a.rank, "phase": a.phase,
           "window_target_s": a.seconds}
    if not os.path.isdir(a.dir):
        out["error"] = "directory missing: " + a.dir
        print(json.dumps(out))
        return 2
    if a.phase != "create" and a.count <= 0:
        out["error"] = "no files to %s (--count %d)" % (a.phase, a.count)
        print(json.dumps(out))
        return 2

    names = [os.path.join(a.dir, "f.%d.%d" % (a.rank, i)) for i in range(a.count)]
    lat = []
    ops = 0
    ran_out = False
    capped = False
    err = None

    wait = a.start_at - time.time()
    out["late_start_s"] = round(-wait, 3) if wait < 0 else 0.0
    if wait > 0:
        time.sleep(wait)
    t0 = time.monotonic_ns()
    out["started"] = time.time()
    end = t0 + int(a.seconds * 1e9)
    try:
        if a.phase == "create":
            while True:
                now = time.monotonic_ns()
                if now >= end:
                    break
                if ops >= a.cap:
                    capped = True
                    break
                fd = os.open(os.path.join(a.dir, "f.%d.%d" % (a.rank, ops)),
                             os.O_CREAT | os.O_EXCL | os.O_WRONLY, 0o644)
                os.close(fd)
                ops += 1
                lat.append((time.monotonic_ns() - now) // 1000)
        elif a.phase == "stat":
            i = 0
            n = len(names)
            while True:
                now = time.monotonic_ns()
                if now >= end:
                    break
                os.stat(names[i])
                i = i + 1 if i + 1 < n else 0
                ops += 1
                lat.append((time.monotonic_ns() - now) // 1000)
        else:
            for p in names:
                now = time.monotonic_ns()
                if now >= end:
                    break
                os.unlink(p)
                ops += 1
                lat.append((time.monotonic_ns() - now) // 1000)
            else:
                ran_out = True
    except OSError as e:
        err = {"errno": e.errno, "error": os.strerror(e.errno), "after_ops": ops}
    window = (time.monotonic_ns() - t0) / 1e9
    s = time.monotonic()
    try:
        syncfs(a.dir)
    except OSError as e:
        err = err or {"errno": e.errno, "error": "syncfs: " + os.strerror(e.errno)}
    sync_s = time.monotonic() - s

    lat.sort()
    out.update({
        "ops": ops,
        "window_s": round(window, 3),
        "sync_s": round(sync_s, 3),
        "ran_out": ran_out,
        "capped": capped,
        "lat_us": {"p50": pct(lat, 50), "p99": pct(lat, 99), "max": lat[-1] if lat else None},
    })
    if err:
        out["error"] = err
    print(json.dumps(out))
    return 1 if err else 0


if __name__ == "__main__":
    sys.exit(main())
