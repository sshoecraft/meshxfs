#!/usr/bin/env python3
"""How far the drive under a bench LUN has moved freshly written data out of its fast cache.

A cold tree walk on XFS (tree-walk's find) read its first ~150-1,550 blocks at a median of
~115 us and the rest at ~89 us, with the boundary at another place every run (bench/cmpbench/
blklat.py over a block trace of three walks): the walk reads the tree in about the order the
untar wrote it, and the Samsung 870 EVO writes into an SLC cache first and moves the oldest data
into TLC while it is idle.  Blocks still in SLC read at ~89 us, blocks already moved at the speed
of any old data (~115 us).  So the walk's time depends on how much the drive moved during the
seconds between the untar and the walk.  This measures that from clyde alone: write a region,
wait, read it back in the order it was written.

  bench/cmpbench/drivefold.py <image> <offset_gib> <size_mib> <gap_s>[,<gap_s>...] [stride_kib=256]

For each gap: the region is written start to end with 1 MiB O_DIRECT writes (fresh data each
time), then after <gap_s> idle it is read back one 4 KiB block every <stride_kib>, in ascending
order, one at a time, with O_DIRECT; one line per 5% of the region:

  GAP <s> write_s=<s> part=<k>/20 mean_us= p50_us= p90_us=
  GAP <s> FOLDED <share of reads at or above slow_us before the first run of 32 fast ones>

DRIVEFOLD_POKE_S=<s> reads one 4 KiB block at the start of the image (outside any region past
it) every <s> seconds through the gap: whether a host command now and then restarts the drive's
idle clock, so that only the time since the host's last command decides how much has moved.

DESTRUCTIVE to the region it writes: run it only on a bench LUN's image with no initiator logged
in (every bench run formats the LUN anyway).  The process runs on one CPU (DRIVEFOLD_CPU,
default 1, a node-0 core left to the host by pin.sh) so its wake-ups are the same every read.
"""
import mmap
import os
import statistics
import sys
import time

BS = 4096
MB = 1 << 20


def main():
    if len(sys.argv) < 5:
        sys.exit(__doc__)
    image, off, size = sys.argv[1], int(sys.argv[2]) << 30, int(sys.argv[3]) * MB
    gaps = [float(g) for g in sys.argv[4].split(",")]
    stride = (int(sys.argv[5]) if len(sys.argv) > 5 else 256) * 1024
    slow_us = float(os.environ.get("DRIVEFOLD_SLOW_US", "100"))
    os.sched_setaffinity(0, {int(os.environ.get("DRIVEFOLD_CPU", "1"))})
    fd = os.open(image, os.O_RDWR | os.O_DIRECT)
    wbuf = mmap.mmap(-1, MB)
    rbuf = mmap.mmap(-1, BS)
    if os.fstat(fd).st_size < off + size:
        sys.exit("DRIVEFOLD_FAIL: the region runs past the image")
    for gap in gaps:
        t0 = time.time()
        for pos in range(off, off + size, MB):
            wbuf[:] = os.urandom(MB)
            os.pwrite(fd, wbuf, pos)
        wsec = time.time() - t0
        poke = float(os.environ.get("DRIVEFOLD_POKE_S", "0"))
        if poke > 0:
            end, pokes = time.time() + gap, 0
            while time.time() + poke < end:
                time.sleep(poke)
                os.preadv(fd, [rbuf], 0)
                pokes += 1
            time.sleep(max(0.0, end - time.time()))
            print(f"GAP {gap:g} POKES {pokes} reads, one every {poke:g} s")
        else:
            time.sleep(gap)
        lat = []
        for pos in range(off, off + size, stride):
            a = time.perf_counter()
            os.preadv(fd, [rbuf], pos)
            lat.append((time.perf_counter() - a) * 1e6)
        n = len(lat)
        for k in range(20):
            part = sorted(lat[k * n // 20:(k + 1) * n // 20])
            print(f"GAP {gap:g} write_s={wsec:.1f} part={k + 1}/20 mean_us={statistics.mean(part):.0f} "
                  f"p50_us={part[len(part) // 2]:.0f} p90_us={part[int(len(part) * 0.9)]:.0f}")
        # the moved part: reads up to the first run of 32 in a row under slow_us
        first_fast = n
        for i in range(n - 32):
            if all(x < slow_us for x in lat[i:i + 32]):
                first_fast = i
                break
        print(f"GAP {gap:g} FOLDED {first_fast / n:.2f} (first run of 32 reads under {slow_us:g} us at read {first_fast} of {n})")
        sys.stdout.flush()
    os.close(fd)


if __name__ == "__main__":
    main()
