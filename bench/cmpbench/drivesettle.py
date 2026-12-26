#!/usr/bin/env python3
"""How fast does the drive under a bench LUN answer reads right now?

The Samsung 870 under the v-sata LUN answered a filesystem's reads in 68 us through one md-shared
run and stepped to ~98 us partway through the next, staying there for the rest of it (same work,
same layout, host interrupt path unchanged).  This probe reads, one at a time, random 4 KiB
blocks of the LUN's backing image with O_DIRECT from clyde, and reports their mean latency per
window: blocks just rewritten (a region) or old data (the whole image).  It only reads, so it
never touches the image's contents.

  drivesettle.py probe <image> <window_s> <seconds> [region_bytes]
        one line per window: <epoch> n=<reads> mean_us=<..> p50_us=<..> p99_us=<..>
  drivesettle.py wait <image> <baseline_us> <tolerance_pct> <windows> <timeout_s> [window_s]
        probe until <windows> consecutive windows each average within <tolerance_pct> of
        <baseline_us>; exit 0 then (DRIVE_SETTLED, after how long), 1 at the timeout
        (DRIVE_NOT_SETTLED, with the last windows)

region_bytes limits the reads to the image's first region_bytes (default: all of it), so the
blocks a write burst just rewrote can be read back on their own.  The offsets come from a fixed
seed, so every probe reads the same sequence of blocks.

The probe runs on one CPU (DRIVESETTLE_CPU, default 1: a node-0 core, the socket of the SATA
controller, left to the host by pin.sh).  Unpinned, a probe process landed wherever the
scheduler put it and its mean moved between ~114.5 and ~121 us from one 3 s probe to the next
with the drive's state unchanged: the wake-up of the reading thread is part of each read.
"""
import mmap
import os
import random
import sys
import time

BS = 4096


def windows(image, window_s, region=0):
    fd = os.open(image, os.O_RDONLY | os.O_DIRECT)
    try:
        nblk = os.fstat(fd).st_size // BS
        if region:
            nblk = min(nblk, region // BS)
        if nblk <= 0:
            sys.exit(f"DRIVESETTLE_FAIL: {image} is empty")
        buf = mmap.mmap(-1, BS)
        rnd = random.Random(20261031)
        while True:
            lat = []
            end = time.monotonic() + window_s
            while time.monotonic() < end:
                off = rnd.randrange(nblk) * BS
                t = time.perf_counter_ns()
                if os.preadv(fd, [buf], off) != BS:
                    sys.exit(f"DRIVESETTLE_FAIL: short read at {off}")
                lat.append((time.perf_counter_ns() - t) / 1000.0)
            lat.sort()
            yield (time.time(), len(lat), sum(lat) / len(lat), lat[len(lat) // 2],
                   lat[min(len(lat) - 1, int(len(lat) * 0.99))])
    finally:
        os.close(fd)


def line(w):
    return "%.3f n=%d mean_us=%.1f p50_us=%.1f p99_us=%.1f" % w


def main():
    os.sched_setaffinity(0, {int(os.environ.get("DRIVESETTLE_CPU", "1"))})
    a = sys.argv[1:]
    if a[:1] == ["probe"] and len(a) in (4, 5):
        image, win, secs = a[1], float(a[2]), float(a[3])
        region = int(a[4]) if len(a) == 5 else 0
        t_end = time.monotonic() + secs
        for w in windows(image, win, region):
            print(line(w), flush=True)
            if time.monotonic() >= t_end:
                break
        return 0
    if a[:1] == ["wait"] and len(a) in (6, 7):
        image, base, tol, need, timeout = a[1], float(a[2]), float(a[3]), int(a[4]), float(a[5])
        win = float(a[6]) if len(a) == 7 else 1.0
        t0 = time.monotonic()
        ok, last = 0, []
        for w in windows(image, win):
            last = (last + [w])[-need:]
            ok = ok + 1 if abs(w[2] - base) <= base * tol / 100.0 else 0
            if ok >= need:
                print(f"DRIVE_SETTLED after {time.monotonic() - t0:.1f}s: "
                      + "; ".join(line(x) for x in last))
                return 0
            if time.monotonic() - t0 >= timeout:
                print(f"DRIVE_NOT_SETTLED within {timeout:.0f}s (baseline {base:.0f}us +-{tol:g}%): "
                      + "; ".join(line(x) for x in last))
                return 1
    sys.exit(__doc__)


if __name__ == "__main__":
    sys.exit(main())
