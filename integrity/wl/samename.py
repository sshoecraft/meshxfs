#!/usr/bin/env python3
"""md-samename: every node works the SAME names in one shared directory.

Each node loops over names 0..NAMES-1 in its own order (seeded by its rank)
and for each name does create (O_CREAT|O_EXCL), stat, unlink.  Because every
node uses the same names, these operations collide on the same directory
entries: EEXIST on create and ENOENT on stat or unlink are the expected
outcomes of losing a race, and are counted, not failed.  Any other error
fails the run.

Usage (on a node):
  samename.py --dir D --rank R --seconds S --start-at EPOCH [--names 1000]

All nodes are given the same --start-at, so their loops begin together.
Prints one JSON object: per-op counts, outcome counts and latency
percentiles in microseconds.
"""
import argparse
import errno
import json
import os
import random
import socket
import sys
import time

OPS = ("create", "stat", "unlink")
EXPECTED = {"create": errno.EEXIST, "stat": errno.ENOENT, "unlink": errno.ENOENT}


def pct(sorted_us, p):
    if not sorted_us:
        return None
    k = min(len(sorted_us) - 1, int(round(p / 100.0 * (len(sorted_us) - 1))))
    return sorted_us[k]


def one(op, path):
    if op == "create":
        fd = os.open(path, os.O_CREAT | os.O_EXCL | os.O_WRONLY, 0o644)
        os.close(fd)
    elif op == "stat":
        os.stat(path)
    else:
        os.unlink(path)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--dir", required=True)
    ap.add_argument("--rank", type=int, required=True)
    ap.add_argument("--seconds", type=float, required=True)
    ap.add_argument("--start-at", type=float, required=True)
    ap.add_argument("--names", type=int, default=1000)
    a = ap.parse_args()

    if not os.path.isdir(a.dir):
        print(json.dumps({"error": "directory missing: " + a.dir}))
        return 2

    order = list(range(a.names))
    random.Random(a.rank).shuffle(order)
    lat = {op: [] for op in OPS}
    ok = {op: 0 for op in OPS}
    lost = {op: 0 for op in OPS}
    other = []

    wait = a.start_at - time.time()
    late = wait < 0
    if wait > 0:
        time.sleep(wait)
    t0 = time.monotonic()
    started = time.time()
    end = t0 + a.seconds
    i = 0
    while time.monotonic() < end and not other:
        path = os.path.join(a.dir, "n%05d" % order[i % a.names])
        i += 1
        for op in OPS:
            s = time.monotonic_ns()
            try:
                one(op, path)
                ok[op] += 1
            except OSError as e:
                if e.errno == EXPECTED[op]:
                    lost[op] += 1
                else:
                    other.append({"op": op, "path": path, "errno": e.errno,
                                  "error": os.strerror(e.errno)})
                    break
            finally:
                lat[op].append((time.monotonic_ns() - s) // 1000)
    elapsed = time.monotonic() - t0

    out = {
        "host": socket.gethostname(),
        "rank": a.rank,
        "names": a.names,
        "seconds": round(elapsed, 3),
        "started": started,
        "late_start": late,
        "ok": ok,
        "lost_race": lost,
        "other_errors": other,
        "ops_per_s": round(sum(len(v) for v in lat.values()) / elapsed, 1) if elapsed else 0,
        "lat_us": {},
    }
    for op in OPS:
        v = sorted(lat[op])
        out["lat_us"][op] = {"n": len(v), "p50": pct(v, 50), "p99": pct(v, 99),
                             "p99.9": pct(v, 99.9) if len(v) >= 100000 else None,
                             "max": v[-1] if v else None}
    print(json.dumps(out))
    return 1 if other else 0


if __name__ == "__main__":
    sys.exit(main())
