#!/usr/bin/env python3
"""soak_hold_waits.py — an integ-soak run's long operations beside the pre-acquire hold's expiries.

  tools/soak_hold_waits.py <run dir>... [min_s]

For each run directory (.../integ-soak/r1): the module switches in force, how many operations passed
2, 6, 13, 20 and 30 s, the slowest, and for every cluster-wide wait past min_s (default 10) the
P-PREACQ-HOLD-FIRED lines (a hold on an allocation group that only its timer ended) of every node
inside it.  Operations come from slow_ops.<node>.txt (stampio.py watch_ops), whose samples are at most
2 s apart, so an operation's length is its last sampled age: up to 2 s short.  The probes are printed
only when the run turned P-PREACQ and P271- on (CMPBENCH_MXFS_PROBES); a run without them says so.
Kernel times are put on the wall clock with each node's own SLOW_OP lines (monotonic and UTC together).
"""
import glob
import os
import re
import sys
from collections import Counter
from datetime import datetime, timezone

PROBES = ("P271-AGWAIT-PREACQ", "P-PREACQ-HOLD-FIRED", "outcome=taken", "outcome=lost",
          "P-PREACQ-RELOCK-DEAD", "P271-PREACQ-EXHAUST", "P1-AGWAIT")


def hms(t):
    return datetime.fromtimestamp(t, timezone.utc).strftime("%H:%M:%S")


def ops_of(path):
    """[(start, length, what)] and the node's utc-minus-monotonic offset."""
    ops, t, off = {}, 0, None
    for ln in open(path, errors="replace"):
        if ln.startswith("SLOW_OP"):
            m = re.search(r"mono=([\d.]+) utc=(\S+)", ln)
            t = datetime.strptime(m.group(2), "%Y-%m-%dT%H:%M:%SZ").replace(tzinfo=timezone.utc).timestamp()
            off = t - float(m.group(1)) if off is None else off
        elif ln.startswith("  OP "):
            m = re.search(r"tid=(\d+) age_s=([\d.]+) (.*)", ln)
            if "counter" in m.group(3):
                continue
            age = float(m.group(2))
            ops[(m.group(1), m.group(3), round((t - age) / 3))] = (t - age, age, m.group(3))
    return list(ops.values()), off


def run_report(run, lim):
    print("=== " + run)
    for p in sorted(glob.glob(os.path.join(run, "mount.*")))[:1]:
        print("  " + " ".join(re.findall(r"modargs=\[.*?\]", open(p).read())))
    ops, fired, counts = [], [], Counter()
    probed = False
    for path in sorted(glob.glob(os.path.join(run, "slow_ops.*.txt"))):
        node = os.path.basename(path).split(".")[1]
        mine, off = ops_of(path)
        ops += [(s, a, node, w) for s, a, w in mine]
        klog = os.path.join(run, "kmsg.%s.txt" % node)
        for ln in open(klog, errors="replace") if os.path.exists(klog) else ():
            hit = [p for p in PROBES if p in ln]
            if not hit:
                continue
            probed |= hit[0] != "P-PREACQ-RELOCK-DEAD"      # that one is always printed
            counts[hit[0]] += 1
            m = re.match(r"\[\s*([\d.]+)\]", ln)
            if hit[0] == "P-PREACQ-HOLD-FIRED" and m and off is not None:
                fired.append((float(m.group(1)) + off, node, re.search(r"ag=(\d+)", ln).group(1)))
    print("  operations past: " + "  ".join("%ds %d" % (x, sum(a >= x for _, a, _, _ in ops)) for x in (2, 6, 13, 20, 30))
          + "  slowest %.1f s" % max([a for _, a, _, _ in ops] or [0]))
    print("  probes: " + ("  ".join("%s %d" % (p, counts[p]) for p in PROBES) if probed else "none printed (were they on?)"))
    long_ops = sorted(o for o in ops if o[1] >= lim)
    waits = []
    for s, a, node, w in long_ops:
        if waits and s <= waits[-1][1]:
            waits[-1][1] = max(waits[-1][1], s + a)
            waits[-1][2].append((node, a, w))
        else:
            waits.append([s, s + a, [(node, a, w)]])
    empty = 0
    for s, e, who in waits:
        inside = sorted(f for f in fired if s <= f[0] <= e + 2)
        empty += not inside
        print("  wait %s-%s  %d operation(s) on %d node(s), longest %.1f s; holds expired in it: %s"
              % (hms(s), hms(e), len(who), len({n for n, _, _ in who}), max(a for _, a, _ in who),
                 " ".join("%s(%s ag%s)" % (hms(t), n, ag) for t, n, ag in inside) or "none"))
    print("  waits past %g s: %d, %d of them with no hold expired inside" % (lim, len(waits), empty))


def main():
    args, lim = sys.argv[1:], 10.0
    if args and re.fullmatch(r"[\d.]+", args[-1]):
        lim = float(args.pop())
    if not args:
        sys.exit(__doc__)
    for run in args:
        run_report(os.path.join(run, "r1") if os.path.isdir(os.path.join(run, "r1")) else run, lim)


if __name__ == "__main__":
    main()
