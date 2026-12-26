#!/usr/bin/env python3
"""Line up per-second guest disk counters with the beats at the cap in one row.

usage: tests/lun_diskstats_grade.py <samples dir> <kept run dir> [--table]

<samples dir> holds <node>.txt from tests/lun_diskstats_sampler.sh collect;
<kept run dir> is the row's MXFS_KEEP_ARTIFACTS directory with kernlog_<node>.gz.

WHY (D-16NODE-SUSTAINED-IO-AUTHORITY-LEASES-RUN-OUT-UNDER-FULL-DATA-LOAD): at 16
nodes the heartbeat's COMPARE AND WRITE hits its 2 s cap in fleet-synchronous
clusters at nearly fixed offsets into each fio phase, with bytes in flight and
PR IN bursts both falsified as the cause (lapq_lig3, lapq_lig4).  This asks what
else the guests put on the LUN and on their root disks in the seconds before a
cluster: cache flushes, small writes, root writeback, queue depth.

Per node, per second (deltas of /proc/diskstats between consecutive samples; the
kernel's field order: reads, reads merged, sectors read, read ms, writes, writes
merged, sectors written, write ms, in flight, io ms, weighted ms, discards x4,
flushes, flush ms):
  lun   the device the mxfs mount sits on (the sampler's H line)
  root  the disk under / (partition mapped to its disk)
Cap events: P-HB-SLOW with write_ms >= 2000 or rc=-110, and 'heartbeat write
failed: -110', after the node's last MXFS_SUSTAINED_IO_ marker, by the kernlog's
own wall-clock stamp (the sampler stamps each sample with the guest's HH:MM:SS).

Prints, for the fleet: each cluster of >= 4 nodes at the cap within 2 s, and for
each metric its fleet sum in the 3 s before the cluster's first second against
the row's median and 90th percentile of the same 3 s window everywhere else.
--table also prints the whole per-second fleet series.  Prints raw numbers; it
decides nothing.
"""
import gzip
import os
import re
import statistics
import sys

RX_MARK = re.compile(r"MXFS_SUSTAINED_IO_\d+_\d+")
RX_STAMP = re.compile(r"^\[\w{3} \w{3} +\d+ (\d+):(\d+):(\d+) \d+\]")
RX_SLOW = re.compile(r"P-HB-SLOW slot=\d+ write_ms=(\d+) lockwait_ms=(\d+) rc=(-?\d+)")
RX_HBFAIL = re.compile(r"heartbeat write failed: -110")
RX_SUSP = re.compile(r"P290-AUTH-SUSPENDED")

# index into the fields after the device name
F_RD, F_WR, F_WSECT, F_WMS, F_INFL, F_FLUSH, F_FLMS = 0, 4, 6, 7, 8, 15, 16
METRICS = ("lun_wr", "lun_wmib", "lun_small_wr", "lun_rd", "lun_flush", "lun_infl",
           "root_wr", "root_flush", "root_infl", "root_wms_per_io")


def hms_sec(h, m, s):
    return int(h) * 3600 + int(m) * 60 + int(s)


def disk_of(dev):
    dev = dev.replace("/dev/", "")
    x = re.match(r"^(sd[a-z]+|vd[a-z]+|xvd[a-z]+)\d*$", dev)
    if x:
        return x.group(1)
    x = re.match(r"^(nvme\d+n\d+)(p\d+)?$", dev)
    if x:
        return x.group(1)
    return dev


def parse_samples(path):
    lun = root = None
    samples = []          # (sec_of_day, {disk: [fields]})
    cur = None
    for raw in open(path, errors="replace"):
        f = raw.split()
        if not f:
            continue
        if f[0] == "H":
            kv = dict(t.split("=", 1) for t in f[2:] if "=" in t)
            lun = disk_of(kv.get("lun", "")) or None
            root = disk_of(kv.get("root", "")) or None
        elif f[0] == "T" and len(f) >= 3:
            h, m, s = f[2].split(":")
            cur = (hms_sec(h, m, s), {})
            samples.append(cur)
        elif cur is not None and len(f) >= 3 + F_FLMS + 1:
            try:
                cur[1][f[2]] = [int(v) for v in f[3:]]
            except ValueError:
                pass
    return lun, root, samples


def per_second(lun, root, samples):
    out = {}
    if root is None or not any(root in s[1] for s in samples):
        vds = sorted({d for s in samples for d in s[1] if d.startswith("vd")})
        root = vds[0] if vds else None
    for (t0, a), (t1, b) in zip(samples, samples[1:]):
        if t1 <= t0:
            continue
        d = {}
        for name, dev in (("lun", lun), ("root", root)):
            if not dev or dev not in a or dev not in b:
                continue
            x, y = a[dev], b[dev]
            dt = t1 - t0
            wr = (y[F_WR] - x[F_WR]) / dt
            wsect = (y[F_WSECT] - x[F_WSECT]) / dt
            d[name + "_wr"] = wr
            d[name + "_flush"] = (y[F_FLUSH] - x[F_FLUSH]) / dt
            d[name + "_infl"] = y[F_INFL]
            if name == "lun":
                d["lun_wmib"] = wsect / 2048.0
                d["lun_rd"] = (y[F_RD] - x[F_RD]) / dt
                # writes that are not part of a 1 MiB data stream: count minus
                # what the bytes would need at the largest request seen (an
                # estimate; merges and splits blur it)
                d["lun_small_wr"] = max(0.0, wr - wsect / 2048.0 * 2)
            else:
                d["root_wms_per_io"] = ((y[F_WMS] - x[F_WMS]) / (y[F_WR] - x[F_WR])
                                        if y[F_WR] > x[F_WR] else 0.0)
        out[t1] = d
    return out


def cap_events(kpath):
    with gzip.open(kpath, "rt", errors="replace") as fh:
        lines = fh.readlines()
    marks = [i for i, l in enumerate(lines) if RX_MARK.search(l)]
    if not marks:
        return None, [], []
    t0 = None
    x = RX_STAMP.search(lines[marks[-1]])
    if x:
        t0 = hms_sec(*x.groups())
    caps, susp = [], []
    for l in lines[marks[-1]:]:
        x = RX_STAMP.search(l)
        if not x:
            continue
        t = hms_sec(*x.groups())
        s = RX_SLOW.search(l)
        if (s and (int(s.group(1)) >= 2000 or int(s.group(3)) == -110)) or RX_HBFAIL.search(l):
            caps.append(t)
        elif RX_SUSP.search(l):
            susp.append(t)
    return t0, caps, susp


def clusters(cap_by_node):
    """>= 4 distinct nodes at the cap within 2 s: (first second, nodes)."""
    ev = sorted((t, n) for n, ts in cap_by_node.items() for t in set(ts))
    out, i = [], 0
    while i < len(ev):
        t = ev[i][0]
        nodes = {n for tt, n in ev if t <= tt <= t + 2}
        if len(nodes) >= 4:
            out.append((t, sorted(nodes)))
            while i < len(ev) and ev[i][0] <= t + 2:
                i += 1
        else:
            i += 1
    return out


def main():
    if len(sys.argv) < 3:
        print(__doc__)
        sys.exit(2)
    sdir, rdir = sys.argv[1], sys.argv[2]
    table = "--table" in sys.argv
    fleet = {}
    cap_by_node, t0s, nsusp = {}, [], 0
    nodes = sorted((f[:-4] for f in os.listdir(sdir) if f.endswith(".txt")),
                   key=lambda s: int(re.sub(r"\D", "", s) or 0))
    for n in nodes:
        lun, root, samples = parse_samples(f"{sdir}/{n}.txt")
        ps = per_second(lun, root, samples)
        kp = f"{rdir}/kernlog_{n}.gz"
        t0, caps, susp = cap_events(kp) if os.path.exists(kp) else (None, [], [])
        if t0 is not None:
            t0s.append(t0)
        cap_by_node[n] = caps
        nsusp += len(susp)
        print(f"{n} lun={lun} root={root} samples={len(samples)} seconds={len(ps)} "
              f"marker={'yes' if t0 is not None else 'NO'} caps={len(caps)} susp={len(susp)}")
        for t, d in ps.items():
            agg = fleet.setdefault(t, {m: 0.0 for m in METRICS})
            agg.setdefault("nodes", 0)
            agg["nodes"] += 1
            for m in METRICS:
                agg[m] += d.get(m, 0.0)
    if not fleet or not t0s:
        print("NO DATA: no samples or no row marker")
        sys.exit(1)
    T0 = min(t0s)
    secs = sorted(t for t in fleet if t >= T0)
    cl = clusters(cap_by_node)
    print(f"row_start={T0} seconds_sampled={len(secs)} caps={sum(len(v) for v in cap_by_node.values())} "
          f"susp={nsusp} clusters_of_4plus={len(cl)}")

    def window(t):
        w = [fleet[s] for s in range(t - 3, t) if s in fleet]
        return {m: sum(x[m] for x in w) / max(1, len(w)) for m in METRICS}

    near = {s for t, _ in cl for s in range(t - 3, t + 3)}
    base = [window(s) for s in secs if s not in near and s - 3 >= T0]
    for t, ns in cl:
        w = window(t)
        parts = []
        for m in METRICS:
            vals = sorted(b[m] for b in base) or [0.0]
            med = statistics.median(vals)
            p90 = vals[min(len(vals) - 1, int(0.9 * len(vals)))]
            parts.append(f"{m}={w[m]:.1f}(med {med:.1f} p90 {p90:.1f})")
        print(f"CLUSTER +{t - T0}s nodes={len(ns)} [{' '.join(ns)}]")
        print("   3s-before " + " ".join(parts))
    if table:
        print("t " + " ".join(METRICS) + " caps")
        for s in secs:
            c = sum(1 for v in cap_by_node.values() if s in v)
            print(f"+{s - T0} " + " ".join(f"{fleet[s][m]:.1f}" for m in METRICS) + f" {c}")


if __name__ == "__main__":
    main()
