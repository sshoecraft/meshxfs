#!/usr/bin/env python3
"""manifest_runs.py — did a path row's read-back miss files its LAST run
acknowledged, or names an earlier run left in the same directory?

pathload.py opens its manifest for appending.  A row run twice under one label
writes into one directory, so its read-back expects both runs' files on a volume
that holds only the second run's (the Proxmox suites format it in between).
Each run's laps restart at 0, so the manifest splits where the lap number falls
back.  This separates a stale list from lost data.

Usage: manifest_runs.py <board row evidence dir>...
Prints per node: the runs found (files in each), and how many of the files
verify_<node>_on_*.txt could not read back were acknowledged by the last run.
Exit 0: every one belongs to an earlier run only.  1: at least one was
acknowledged by the last run (lost or bad data).  2: evidence missing or capped.
"""
import glob
import gzip
import os
import re
import sys


def text(path):
    if not os.path.exists(path) and os.path.exists(path + ".gz"):
        return gzip.open(path + ".gz", "rt", errors="replace")
    return open(path, errors="replace")


def main():
    rc = 0
    if len(sys.argv) < 2:
        sys.stderr.write(__doc__)
        return 2
    for row in sys.argv[1:]:
        loads = sorted(glob.glob(os.path.join(row, "load_*")))
        if not loads:
            print(f"{row}: no load_* directory")
            rc = max(rc, 2)
        for load in loads:
            node = os.path.basename(load)[len("load_"):]
            runs, last = [], None
            try:
                with text(os.path.join(load, "manifest")) as f:
                    for line in f:
                        p = line.replace("\x00", "").split()
                        if len(p) != 2:
                            continue
                        lap = int(re.search(r"f(\d+)$", p[1]).group(1))
                        if last is None or lap <= last:
                            runs.append(set())
                        runs[-1].add(p[1])
                        last = lap
            except FileNotFoundError:
                print(f"{row} {node}: no manifest")
                rc = max(rc, 2)
                continue
            if not runs:
                print(f"{row} {node}: empty manifest")
                rc = max(rc, 2)
                continue
            for vf in sorted(glob.glob(os.path.join(row, f"verify_{node}_on_*.txt*"))):
                with text(vf[:-3] if vf.endswith(".gz") else vf) as f:
                    lines = f.read().splitlines()
                summary = [line for line in lines if line.startswith("VERIFY ")]
                failed = [line.split() for line in lines if line.startswith(("MISSING ", "BAD "))]
                mine = [f for f in failed if f[1] in runs[-1]]
                total = re.search(r"bad=(\d+) missing=(\d+)", summary[-1]) if summary else None
                if not total:
                    print(f"{row} {node}: {os.path.basename(vf)} has no VERIFY line")
                    rc = max(rc, 2)
                    continue
                count = int(total.group(1)) + int(total.group(2))
                print(f"{os.path.basename(row)} {node}: runs={[len(r) for r in runs]} "
                      f"union={len(set().union(*runs))} not_read_back={count} listed={len(failed)} "
                      f"acknowledged_by_last_run={len(mine)} | {summary[-1]}")
                if mine:
                    rc = max(rc, 1)
                    for f in mine[:10]:
                        print("   LAST RUN:", " ".join(f))
                elif count > len(failed):
                    print("   the list is capped: some failed files are not named")
                    rc = max(rc, 2)
    return rc


sys.exit(main())
