#!/usr/bin/env python3
"""The integrity suite's integ-* results as one table (integrity/report.py prints it under its
pass/fail matrix).

  integ_summary.py <results dir> [track]

Reads every <track>/<row>/<N>n/<stamp>/integ-*/r*/ run (wl/integ.sh): its
workload log's INTEG lines and its gate.  Per track, row, node count and
workload: runs, runs passed (workload exit 0 and a clean kernel-log gate),
blocks checked, blocks failed (missing, torn, stale, foreign, future, gone,
error), and for the power cut and partition the cycles run.  Markdown out.
"""
import glob
import os
import re
import sys

BAD = ("missing", "torn", "stale", "foreign", "future", "gone", "error", "stall", "unrenamed")


def counts(line):
    """The verifier's counts from an INTEG line: the part after INTEG_*."""
    m = re.search(r"INTEG_[A-Z_]+ (.*)", line)
    return dict((k, int(v)) for k, v in re.findall(r"(\w+)=(\d+)", m.group(1))) if m else {}


def main(root, track_filter=None):
    rows = {}
    for run in sorted(glob.glob(os.path.join(root, "*", "*", "*n", "*", "integ-*", "r*"))):
        parts = run.split(os.sep)
        track, row, n, stamp, wl = parts[-6], parts[-5], parts[-4], parts[-3], parts[-2]
        if track_filter and track != track_filter:
            continue
        key = (track, row, int(n[:-1]), wl)
        e = rows.setdefault(key, {"runs": 0, "passed": 0, "checked": 0, "failed": 0, "cycles": 0,
                                  "rounds": 0, "stale_reads": 0, "notes": set(), "stamps": set()})
        e["stamps"].add(stamp)
        try:
            log = open(os.path.join(run, "workload.log"), errors="replace").read().splitlines()
            gate = open(os.path.join(run, "gate.txt"), errors="replace").read()
        except OSError:
            continue
        e["runs"] += 1
        if "WORKLOAD_RC 0" in gate and "GATE_OK" in gate:
            e["passed"] += 1
        elif "DNF" in gate:
            e["notes"].add("DNF")
        elif "GATE_FAIL" in gate:
            e["notes"].add("kernel-log gate")
        for line in log:
            if line.startswith("INTEG raw "):
                m = re.search(r"rounds=(\d+)", line)
                e["rounds"] += int(m.group(1)) if m else 0
                m = re.search(r"INTEG_RAW_READ ok=\d+ stale=(\d+) bad=(\d+)", line)
                if m:
                    e["stale_reads"] += int(m.group(1)) + int(m.group(2))
            elif line.startswith("INTEG "):
                c = counts(line)
                e["checked"] += c.get("ok", 0) + sum(c.get(k, 0) for k in BAD)
                e["failed"] += sum(c.get(k, 0) for k in BAD)
            elif line.startswith(("CUT cycle", "PARTITION ")):
                e["cycles"] += 1
            elif line.startswith("CMPBENCH_INTEG_FAIL"):
                e["notes"].add(line.split(": ", 1)[-1][:70])
    print("| track | row | nodes | check | runs passed | blocks checked | blocks failed | cycles | notes |")
    print("|---|---|---:|---|---:|---:|---:|---:|---|")
    for (track, row, n, wl), e in sorted(rows.items()):
        checked = "%d rounds, %d stale" % (e["rounds"], e["stale_reads"]) if wl == "integ-raw" else "{:,}".format(e["checked"])
        failed = e["stale_reads"] if wl == "integ-raw" else e["failed"]
        print("| %s | %s | %d | %s | %d/%d | %s | %d | %s | %s |" % (
            track, row, n, wl, e["passed"], e["runs"], checked, failed,
            e["cycles"] if wl in ("integ-powercut", "integ-partition") else "",
            "; ".join(sorted(e["notes"]))))


if __name__ == "__main__":
    if len(sys.argv) not in (2, 3):
        sys.exit(__doc__)
    main(*sys.argv[1:])
