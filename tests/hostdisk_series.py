#!/usr/bin/env python3
"""Per-second series from a run.sh host sample (hostdisk_*.txt and its .mem).

Each sampler line: <epoch ms> <dev> <writes completed> <sectors written>
<ms spent writing> <in flight> <ms doing io> (cumulative /proc/diskstats).
The .mem file: MEM <epoch ms> <Dirty kB> <Writeback kB> <MemAvailable kB>.

Prints one line per sample interval: UTC time, write MiB/s, writes/s, mean ms per
completed write, in-flight at the sample, % of the second the device was busy,
and the host's Dirty/Writeback MiB nearest that second.  Optional HH:MM:SS
from/to (UTC) bound the output.

usage: tests/hostdisk_series.py <hostdisk_*.txt> [HH:MM:SS HH:MM:SS]
"""
import sys
import time


def hms(ms):
    return time.strftime("%H:%M:%S", time.gmtime(ms / 1000.0))


def main(argv):
    path = argv[0]
    lo = argv[1] if len(argv) > 1 else None
    hi = argv[2] if len(argv) > 2 else None
    rows = []
    for line in open(path, errors="replace"):
        p = line.split()
        if len(p) == 7 and p[0].isdigit():
            rows.append([int(p[0])] + [int(x) for x in p[2:]])
    mem = []
    try:
        for line in open(path + ".mem", errors="replace"):
            p = line.split()
            if len(p) == 5 and p[0] == "MEM":
                mem.append((int(p[1]), int(p[2]), int(p[3])))
    except OSError:
        pass
    print("utc       wMiB/s  w/s   ms/w  inflt busy%  dirtyMiB wbMiB")
    for a, b in zip(rows, rows[1:]):
        t = hms(b[0])
        if lo and t < lo or hi and t > hi:
            continue
        dt = (b[0] - a[0]) / 1000.0
        dw, dsec, dms, dio = b[1] - a[1], b[2] - a[2], b[3] - a[3], b[5] - a[5]
        near = min(mem, key=lambda m: abs(m[0] - b[0])) if mem else (0, 0, 0)
        print("%s %7.0f %5.0f %6.1f %5d %5.0f  %8.0f %5.0f" % (
            t, dsec * 512 / 1048576.0 / dt, dw / dt, dms / dw if dw else 0.0, b[4],
            100.0 * dio / (dt * 1000.0), near[1] / 1024.0, near[2] / 1024.0))
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
