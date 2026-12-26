#!/usr/bin/env python3
"""Line up the target's per-CAW stage times with the beats at the cap in one row.

usage: tests/scst_cmd_timing_grade.py <trace dir> <kept run dir> [--table] [--slow]

<trace dir>    /mxfs/evidence/<label> from tests/scst_cmd_timing.sh (trace.txt,
               active.txt, device.txt)
<kept run dir> the row's MXFS_KEEP_ARTIFACTS directory with kernlog_<node>.gz

WHY (D-16NODE-SUSTAINED-IO-AUTHORITY-LEASES-RUN-OUT-UNDER-FULL-DATA-LOAD): the
heartbeat's COMPARE AND WRITE hits its 2 s bound in clusters of >= 4 nodes, and
the guests' block layer shows nothing leading them (lapq_lds1).  This splits each
CAW's time at the target into stages and asks which stage holds the slow ones.

Per CAW (tests/bpf/scst_cmd_timing.bt's probes, ms):
  queue  CDB received -> execution starts, less any time held on a block
         (iscsi rx done, parse, waiting for a per-initiator thread)
  held   scst_do_check_blocked_dev said blocked -> said free (atomicity overlap
         with an earlier CAW or read, a device block, a serialized command)
  exec   execution: the CAW's own READ(16), compare and WRITE on the backing file
  xmit   execution done -> response sent (iscsi wr)
  total  CDB received -> response sent
A CAW is SLOW at total >= 1500 ms.  Its dominant stage is the largest of the four.

Clusters: the same definition as tests/lun_diskstats_grade.py (>= 4 distinct
nodes at the cap within 2 s, from the kept kernlogs after the row marker, by the
guest's own UTC wall-clock stamp).  The tracer stamps in UTC too.  A cluster's
CAW window is its first second -2 .. +6 (a beat is logged at its 2 s bound and
can complete seconds later, P-HB-IO-LATE).

Prints raw numbers; it decides nothing.
"""
import os
import re
import statistics
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from lun_diskstats_grade import cap_events, clusters  # noqa: E402

RX_CAW = re.compile(r"^CAW (\d+):(\d+):(\d+) (\d+) (\S+) t0=(\d+) blk=(\d+) unblk=(\d+) "
                    r"x=(\d+) d=(\d+) end=(\d+)")
RX_SEC = re.compile(r"^SEC (\d+):(\d+):(\d+) (\d+)")
RX_VAL = re.compile(r"^@(\w+): (-?\d+)")
RX_A = re.compile(r"^A (\d+):(\d+):(\d+) (\d+) (.*)$")
STAGES = ("queue", "held", "exec", "xmit")
SEC_KEYS = ("dn", "pre_avg", "pre_max", "ex_avg", "ex_max")


def sod(h, m, s):
    return int(h) * 3600 + int(m) * 60 + int(s)


def ms(a, b):
    return (b - a) / 1e6 if a and b and b >= a else None


def parse_trace(path):
    caws, secs, begin, end, lost, no_t0 = [], {}, None, None, 0, 0
    cur = None
    for raw in open(path, errors="replace"):
        line = raw.rstrip("\n")
        if line.startswith("BEGIN "):
            begin = line
            continue
        if line.startswith("END "):
            end = line
            continue
        if "lost" in line.lower():
            lost += 1
        x = RX_CAW.match(line)
        if x:
            cur = None
            t0, blk, unblk, xx, d, e = (int(v) for v in x.groups()[5:])
            if not t0:
                no_t0 += 1
                continue
            held = 0.0
            if blk:
                held = ms(blk, unblk or xx) or 0.0
            c = {
                "t": sod(*x.groups()[:3]), "thread": x.group(5),
                "held": held,
                "queue": max(0.0, (ms(t0, xx) or 0.0) - held),
                "exec": ms(xx, d) or 0.0,
                "xmit": ms(d, e) or 0.0,
                "total": ms(t0, e) or 0.0,
                "ns": (t0, blk, unblk, xx, d, e),
            }
            caws.append(c)
            continue
        x = RX_SEC.match(line)
        if x:
            cur = {k: 0 for k in SEC_KEYS}
            secs[sod(*x.groups()[:3])] = cur
            continue
        x = RX_VAL.match(line)
        if x and cur is not None and x.group(1) in SEC_KEYS:
            cur[x.group(1)] = int(x.group(2))
    return caws, secs, begin, end, lost, no_t0


def parse_active(path):
    out = {}
    if not os.path.exists(path):
        return out
    for raw in open(path, errors="replace"):
        x = RX_A.match(raw.strip())
        if not x:
            continue
        vals = {}
        for kv in x.group(5).split():
            k, _, v = kv.partition("=")
            if v.isdigit():
                vals[k] = int(v)
        out[sod(*x.groups()[:3])] = vals
    return out


def pct(vals, p):
    vals = sorted(vals)
    if not vals:
        return 0.0
    return vals[min(len(vals) - 1, int(p * len(vals)))]


def main():
    if len(sys.argv) < 3:
        print(__doc__)
        sys.exit(2)
    tdir, rdir = sys.argv[1], sys.argv[2]
    table = "--table" in sys.argv
    slowlist = "--slow" in sys.argv
    caws, secs, begin, end, lost, no_t0 = parse_trace(f"{tdir}/trace.txt")
    active = parse_active(f"{tdir}/active.txt")
    dev = open(f"{tdir}/device.txt").readline().strip() if os.path.exists(f"{tdir}/device.txt") else "?"
    print(f"trace {dev} begin={'yes' if begin else 'NO'} end={'yes' if end else 'NO'} "
          f"caw={len(caws)} caw_without_t0={no_t0} sec_lines={len(secs)} active_samples={len(active)} "
          f"lost_lines={lost} threads={len({c['thread'] for c in caws})} "
          f"tgt_devs={len({re.sub(r'_[0-9]+$', '', c['thread']) for c in caws})}")

    cap_by_node, t0s, nsusp = {}, [], 0
    for f in sorted(os.listdir(rdir)):
        x = re.match(r"kernlog_(.+)\.gz$", f)
        if not x:
            continue
        t0, caps, susp = cap_events(f"{rdir}/{f}")
        if t0 is not None:
            t0s.append(t0)
        cap_by_node[x.group(1)] = caps
        nsusp += len(susp)
    if not t0s:
        print("NO DATA: no row marker in the kept kernlogs")
        sys.exit(1)
    T0 = min(t0s)
    row = [c for c in caws if T0 <= c["t"] <= T0 + 140]
    tot = [c["total"] for c in row]
    print(f"row_start={T0} kernlogs={len(cap_by_node)} markers={len(t0s)} caps={sum(len(v) for v in cap_by_node.values())} "
          f"susp={nsusp} row_caw={len(row)} total_ms p50={pct(tot, .5):.1f} p90={pct(tot, .9):.1f} "
          f"p99={pct(tot, .99):.1f} max={max(tot, default=0):.1f} slow={sum(1 for v in tot if v >= 1500)} "
          f"ge2000={sum(1 for v in tot if v >= 2000)}")
    for s in STAGES:
        v = [c[s] for c in row]
        print(f"   row {s:5s} p50={pct(v, .5):.1f} p90={pct(v, .9):.1f} p99={pct(v, .99):.1f} max={max(v, default=0):.1f}")

    row_secs = [s for s in sorted(secs) if T0 <= s <= T0 + 140]
    act_sum = {s: sum(v.values()) for s, v in active.items()}

    def base(series, near):
        vals = [series[s] for s in row_secs if s in series and s not in near]
        return statistics.median(vals) if vals else 0.0, pct(vals, .9)

    cl = clusters(cap_by_node)
    print(f"clusters_of_4plus={len(cl)}")
    near = {s for t, _ in cl for s in range(t - 3, t + 7)}
    pre_max = {s: secs[s]["pre_max"] for s in secs}
    ex_max = {s: secs[s]["ex_max"] for s in secs}
    dn = {s: secs[s]["dn"] for s in secs}
    tally = {s: 0 for s in STAGES}
    nslow_all = 0
    for t, ns in cl:
        w = [c for c in caws if t - 2 <= c["t"] <= t + 6]
        slow = [c for c in w if c["total"] >= 1500]
        nslow_all += len(slow)
        dom = {s: 0 for s in STAGES}
        for c in slow:
            d = max(STAGES, key=lambda s: c[s])
            dom[d] += 1
            tally[d] += 1
        print(f"CLUSTER +{t - T0}s nodes={len(ns)} [{' '.join(ns)}]")
        print(f"   caws_in_window={len(w)} slow={len(slow)} dominant " +
              " ".join(f"{s}={dom[s]}" for s in STAGES) +
              " | window max " + " ".join(f"{s}={max((c[s] for c in w), default=0):.0f}" for s in STAGES) +
              f" total={max((c['total'] for c in w), default=0):.0f} ms")
        parts = []
        for name, series in (("dev_pre_max_us", pre_max), ("dev_ex_max_us", ex_max),
                             ("dev_cmds_per_s", dn), ("active_sum", act_sum)):
            med, p90 = base(series, near)
            wv = [series[s] for s in range(t - 3, t + 4) if s in series]
            parts.append(f"{name} max={max(wv, default=0)} (row med {med:.0f} p90 {p90:.0f})")
        print("   seconds -3..+3: " + "; ".join(parts))
        if slowlist and slow:
            # every slow CAW's stage stamps, ms from the earliest CDB among them:
            # releases that coincide across initiators point at one device-wide
            # hold; releases spread one by one point at per-LBA atomicity waits
            base_ns = min(c["ns"][0] for c in slow)
            print("   slow: thread t0 blk unblk x d end (ms from first CDB) held exec")
            for c in sorted(slow, key=lambda c: c["ns"][0]):
                rel = " ".join(f"{(v - base_ns) / 1e6:.0f}" if v else "-" for v in c["ns"])
                print(f"     {c['thread']} {rel} held={c['held']:.0f} exec={c['exec']:.0f}")
    print(f"SLOW CAWS IN CLUSTER WINDOWS: {nslow_all}; dominant stage " +
          " ".join(f"{s}={tally[s]}" + (f" ({100.0 * tally[s] / nslow_all:.0f}%)" if nslow_all else "")
                   for s in STAGES))
    if table:
        print("sec caws caw_total_max dev_cmds pre_max_us ex_max_us active_sum caps")
        for s in row_secs:
            w = [c for c in caws if c["t"] == s]
            capn = sum(1 for v in cap_by_node.values() if s in v)
            print(f"+{s - T0} {len(w)} {max((c['total'] for c in w), default=0):.0f} {dn.get(s, 0)} "
                  f"{pre_max.get(s, 0)} {ex_max.get(s, 0)} {act_sum.get(s, 'NA')} {capn}")


if __name__ == "__main__":
    main()
