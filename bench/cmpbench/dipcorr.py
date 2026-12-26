#!/usr/bin/env python3
"""Line up a workload's per-second fio IOPS logs with the drive under the LUN, second by second.

The fio jobs log one IOPS value a second with epoch timestamps (write_iops_log, log_avg_msec=1000,
log_unix_epoch=1); hostdisk.py logs the drive's /proc/diskstats on a sub-second interval.  For
every logged second this prints each node's IOPS and what the drive completed in that same
second: reads, writes, cache flushes and the milliseconds spent flushing, and the most requests
it had in flight.  Seconds where any node fell below <pct>% of its median are marked DIP.

  bench/cmpbench/dipcorr.py <run-dir> <hostdisk-file> [pct]    (pct default 93)
  bench/cmpbench/dipcorr.py window <hostdisk-file> <t0> <t1>   what the drive did between two
                                                              epoch times: reads, writes, and
                                                              their mean latency

<run-dir> is one workload run (.../<workload>/r<k>/) holding *_iops.*.log.* files.
"""
import glob
import os
import statistics
import sys


def fio_logs(rdir):
    out = {}
    for f in sorted(glob.glob(os.path.join(rdir, "*_iops.*.log.*"))):
        node = f.rsplit(".", 1)[1]
        vals = {}
        for line in open(f):
            p = [x.strip() for x in line.split(",")]
            # epoch ms of the END of the 1 s averaging window
            vals[int(p[0]) // 1000] = int(p[1])
        out[node] = vals
    return out


def host(path):
    rows = []
    for line in open(path):
        p = line.split()
        d = {"t": float(p[0])}
        for kv in p[1:]:
            k, v = kv.split("=")
            d[k] = int(v)
        rows.append(d)
    return rows


def window(rows, t0, t1):
    """Drive deltas over [t0, t1): first sample at or after t0 to first at or after t1."""
    a = next((r for r in rows if r["t"] >= t0), None)
    b = next((r for r in rows if r["t"] >= t1), None)
    if a is None or b is None:
        return None
    inside = [r["inflight"] for r in rows if t0 <= r["t"] < t1]
    return {k: b[k] - a[k] for k in ("reads", "writes", "flushes", "flush_ms", "io_ms")} | \
        {"inflight_max": max(inside) if inside else -1}


def drive_window(hpath, t0, t1):
    rows = host(hpath)
    a = next((r for r in rows if r["t"] >= t0), None)
    b = next((r for r in rows if r["t"] >= t1), rows[-1] if rows else None)
    if a is None or b is None or "read_ms" not in a:
        sys.exit("DIPCORR_FAIL: no host samples with read_ms/write_ms over that window")
    d = {k: b[k] - a[k] for k in ("reads", "writes", "read_ms", "write_ms", "flushes", "io_ms")}
    span = b["t"] - a["t"]
    print(f"window {a['t']:.1f}-{b['t']:.1f} ({span:.1f}s) reads={d['reads']} writes={d['writes']} "
          f"read_lat={d['read_ms'] / d['reads'] * 1000 if d['reads'] else 0:.0f}us "
          f"write_lat={d['write_ms'] / d['writes'] * 1000 if d['writes'] else 0:.0f}us "
          f"flushes={d['flushes']} busy={d['io_ms'] / span / 10 if span else 0:.0f}%")


def main():
    if len(sys.argv) == 5 and sys.argv[1] == "window":
        drive_window(sys.argv[2], float(sys.argv[3]), float(sys.argv[4]))
        return
    if len(sys.argv) not in (3, 4):
        sys.exit(__doc__)
    rdir, hpath = sys.argv[1], sys.argv[2]
    pct = float(sys.argv[3]) if len(sys.argv) == 4 else 93.0
    logs = fio_logs(rdir)
    if not logs:
        sys.exit(f"DIPCORR_FAIL: no *_iops.*.log.* files in {rdir}")
    rows = host(hpath)
    meds = {n: statistics.median(v.values()) for n, v in logs.items()}
    secs = sorted(set().union(*[set(v) for v in logs.values()]))
    nodes = sorted(logs)
    print("epoch      " + " ".join(f"{n:>8s}" for n in nodes)
          + "  drv_r/s  drv_w/s flush flush_ms io_ms infl_max")
    t_first = secs[0]
    for s in secs:
        w = window(rows, s - 1, s)
        dip = any(logs[n].get(s, meds[n]) < meds[n] * pct / 100 for n in nodes)
        cells = " ".join(f"{logs[n].get(s, -1):8d}" for n in nodes)
        if w is None:
            drv = "   (no host sample)"
        else:
            drv = (f" {w['reads']:8d} {w['writes']:8d} {w['flushes']:5d} {w['flush_ms']:8d}"
                   f" {w['io_ms']:5d} {w['inflight_max']:8d}")
        print(f"{s} +{s - t_first:3d} {cells} {drv}{'  DIP' if dip else ''}")
    print("median " + " ".join(f"{n}={meds[n]:.0f}" for n in nodes))


if __name__ == "__main__":
    main()
