#!/usr/bin/env python3
"""Host side: one block device's /proc/diskstats counters, sampled on a fixed interval.

Shows, at sub-second resolution, what the drive under a bench LUN did while a workload ran:
reads and writes completed, cache flushes completed and the time spent in them, and requests
in flight.  A dip that every node sees at the same instant is either the drive or something on
clyde sharing it; this says which seconds the drive itself slowed in, and whether a flush was
behind it.

  bench/cmpbench/hostdisk.py <disk> <interval_s> <seconds> <outfile>

Lines: <epoch> reads=<n> writes=<n> flushes=<n> flush_ms=<n> inflight=<n> io_ms=<n> read_ms=<n> write_ms=<n>
(cumulative counters as the kernel keeps them; the reader takes differences.  read_ms and
write_ms are the summed latency of every completed read and write, so the difference over a
window divided by the reads or writes in it is their mean latency there.)
"""
import sys
import time


def sample(disk):
    with open("/proc/diskstats") as f:
        for line in f:
            p = line.split()
            if p[2] == disk:
                # 3 reads, 6 ms reading, 7 writes, 10 ms writing, 11 in flight, 12 ms doing I/O,
                # 17 flushes, 18 ms flushing
                return (int(p[3]), int(p[7]), int(p[17]) if len(p) > 18 else -1,
                        int(p[18]) if len(p) > 18 else -1, int(p[11]), int(p[12]),
                        int(p[6]), int(p[10]))
    return None


def main():
    if len(sys.argv) != 5:
        sys.exit(__doc__)
    disk, step, secs, out = sys.argv[1], float(sys.argv[2]), float(sys.argv[3]), sys.argv[4]
    if sample(disk) is None:
        sys.exit(f"HOSTDISK_FAIL: {disk} is not in /proc/diskstats")
    end = time.time() + secs
    nxt = time.time()
    with open(out, "w") as f:
        while time.time() < end:
            s = sample(disk)
            f.write("%.3f reads=%d writes=%d flushes=%d flush_ms=%d inflight=%d io_ms=%d"
                    " read_ms=%d write_ms=%d\n" % ((time.time(),) + s))
            f.flush()
            nxt += step
            time.sleep(max(0.0, nxt - time.time()))


if __name__ == "__main__":
    main()
