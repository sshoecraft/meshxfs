#!/usr/bin/env python3
"""Each read clyde's drive served during a timed phase: when, where on the drive, how long.

phasedisk.py gives a phase's mean drive latency; inside one cold tree walk that mean hid two
regimes (~115-165 us early, ~82-88 us later, switching 50-550 ms in, at another point every run).
Whether the slow reads are tied to TIME (the drive busy with its own work for a while: any block
read then is slow) or to PLACE (some blocks slower to read than others: the same blocks are slow in
every run, however long the walk takes to reach them) decides what can make the walk reproduce.
This lines every read up with its sector.

  sudo trace-cmd record -C mono -e block:block_rq_issue -e block:block_rq_complete \\
       -f 'dev == <dev_t>' -o <trace.dat> ...      while the runs run, then
  trace-cmd report -i <trace.dat> > <report.txt>
  bench/cmpbench/blklat.py <report.txt> <mono_to_epoch> <run-dir>...

<mono_to_epoch> is CLOCK_REALTIME minus CLOCK_MONOTONIC on clyde while the trace ran (epoch =
mono + offset), so a phase's t0/t1 (the guests' clocks are set from clyde's) find its reads.  For
every timed line under each <run-dir> that has t0= and t1= and is a find (tree.sh), prints one
summary line and then, with BLKLAT_EACH=1, every read:

  <run> <op> reads=<n> mean_us= first_half_us= second_half_us= slow_share=<reads over 100 us>
  READ t=<s into the phase> sector=<n> rank=<order of its sector among the phase's reads> us=<n>
"""
import os
import re
import sys

LINE = re.compile(r"\s(\d+\.\d+):\s+block_rq_(issue|complete):\s+(\d+),(\d+)\s+(\S+)\s.*?(\d+)\s+\+\s+(\d+)")


def reads(report):
    """[(issue_mono, complete_mono, sector, nr)] for every read issued and completed."""
    pending, out = {}, []
    for line in open(report, errors="replace"):
        m = LINE.search(line)
        if not m:
            continue
        t, kind, rwbs, sector, nr = float(m.group(1)), m.group(2), m.group(5), int(m.group(6)), int(m.group(7))
        if "R" not in rwbs:
            continue
        if kind == "issue":
            pending[sector] = (t, nr)
        elif sector in pending:
            t0, n = pending.pop(sector)
            out.append((t0, t, sector, n))
    return out


def main():
    if len(sys.argv) < 4:
        sys.exit(__doc__)
    rs = reads(sys.argv[1])
    off = float(sys.argv[2])
    each = os.environ.get("BLKLAT_EACH") == "1"
    for top in sys.argv[3:]:
        for d, _, files in sorted(os.walk(top)):
            for f in sorted(files):
                if not f.startswith("find."):
                    continue
                text = open(os.path.join(d, f)).read()
                m = re.search(r"op=(\S+).* t0=(\S+) t1=(\S+)", text)
                if not m:
                    continue
                op, t0, t1 = m.group(1), float(m.group(2)) - off, float(m.group(3)) - off
                mine = [r for r in rs if t0 - 0.01 <= r[0] <= t1 + 0.01]
                if not mine:
                    print(f"{os.path.relpath(d, top)} {op} NO_READS in the trace")
                    continue
                lat = [(r[1] - r[0]) * 1e6 for r in mine]
                half = len(lat) // 2
                order = {s: i for i, s in enumerate(sorted(r[2] for r in mine))}
                print(f"{os.path.relpath(d, top)} {op} reads={len(mine)} mean_us={sum(lat) / len(lat):.1f} "
                      f"first_half_us={sum(lat[:half]) / max(half, 1):.1f} "
                      f"second_half_us={sum(lat[half:]) / max(len(lat) - half, 1):.1f} "
                      f"slow_share={sum(1 for x in lat if x > 100) / len(lat):.2f}")
                # the shape of each 100 ms of the phase: a drive busy with its own work serves most
                # reads at its usual speed and stalls a few for long; slower storage for some blocks
                # moves every read of them
                t_end = max(r[0] for r in mine) - t0
                k = 0
                while k * 0.1 <= t_end:
                    w = sorted(x for r, x in zip(mine, lat) if k * 0.1 <= r[0] - t0 < (k + 1) * 0.1)
                    if w:
                        q = lambda p: w[min(len(w) - 1, int(p * len(w)))]
                        print(f"  {k * 100:4d}ms n={len(w):3d} mean={sum(w) / len(w):5.0f} p10={q(0.1):4.0f} "
                              f"p50={q(0.5):4.0f} p90={q(0.9):4.0f} p99={q(0.99):5.0f} max={w[-1]:5.0f} "
                              f"over200={sum(1 for x in w if x > 200):3d}")
                    k += 1
                if each:
                    for r, x in zip(mine, lat):
                        print(f"READ t={r[0] - t0:.4f} sector={r[2]} rank={order[r[2]]} us={x:.0f}")


if __name__ == "__main__":
    main()
