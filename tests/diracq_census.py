#!/usr/bin/env python3
"""diracq_census.py -- who asks a directory's cluster lock, from P-DIRACQ lines.

The module's dbg_diracq_trace=N knob (xfs/xfs_mxfs_ilock.c) prints the first N
slow-path DLM acquires of a directory inode since the load:

  P-DIRACQ n= ino= req= had= pid= comm= t_us= at F0 < F1 < ... < F8

req/had are lock modes (3 = PR, 5 = EX, 0 = none); the frames start at the
acquire's caller.  For one directory (--ino, or the busiest one in the logs)
this prints, per kernel log and summed:

  (a) the acquires by (req, had);
  (b) for each req, the first frame outside the inode-lock layer and the first
      frame outside the module (the VFS entry above it), as a table of counts;
  (c) PAIRS: a req=3 acquire followed on the same pid by a req=5 had=3 acquire
      within --pair-us (default 50 ms): the PR-then-EX conversion a hand-off
      pays, with its PR caller and its EX caller.

It counts lines and prints tables; it grades nothing.
"""

import argparse
import collections
import re
import sys

LINE = re.compile(r"P-DIRACQ n=(\d+) ino=(\d+) req=(\d+) had=(\d+) pid=(\d+) "
                  r"comm=(\S+) t_us=(\d+) at (.*)$")
FRAME = re.compile(r"^\s*([A-Za-z0-9_.$]+)(?:\+0x[0-9a-f]+/0x[0-9a-f]+)?\s*(\[mxfs\])?")

# The inode-lock layer: what every directory acquire passes through on its
# way to the DLM, whoever called it.
ILOCK_LAYER = (
    "mxfs_dlm_ilock_begin", "xfs_ilock", "mxfs_ilock", "xfs_ilock_data_map_shared",
    "mxfs_ilock_fallible", "xfs_ilock_nowait", "mxfs_ilock_acquire",
)


def in_ilock_layer(name):
    return any(name == p or name.startswith(p + "_") or name.startswith(p)
               for p in ILOCK_LAYER)


def parse_frames(text):
    out = []
    for part in text.split(" < "):
        m = FRAME.match(part)
        if not m:
            out.append((part.strip(), False))
            continue
        out.append((m.group(1), bool(m.group(2))))
    return out


def parse(path):
    recs = []
    with open(path, "r", errors="replace") as fh:
        for line in fh:
            if "P-DIRACQ" not in line:
                continue
            m = LINE.search(line.rstrip("\n"))
            if not m:
                continue
            frames = parse_frames(m.group(8))
            recs.append({
                "n": int(m.group(1)), "ino": int(m.group(2)),
                "req": int(m.group(3)), "had": int(m.group(4)),
                "pid": int(m.group(5)), "comm": m.group(6),
                "t_us": int(m.group(7)), "frames": frames,
            })
    return recs


def callers(frames):
    """(first frame outside the ilock layer, first frame outside the module)."""
    site = "?"
    for name, in_mod in frames:
        if not in_ilock_layer(name):
            site = name
            break
    vfs = "(in module to frame 9)"
    for name, in_mod in frames:
        if not in_mod:
            vfs = name
            break
    return site, vfs


def table(title, counter, total):
    print(title)
    for key, n in counter.most_common():
        pct = 100.0 * n / total if total else 0.0
        print("  %6d %5.1f%%  %s" % (n, pct, key))


def census(label, recs, ino, pair_us):
    mine = [r for r in recs if r["ino"] == ino]
    print("=== %s ino=%d acquires=%d (of %d P-DIRACQ lines, n max %s)" % (
        label, ino, len(mine), len(recs), max((r["n"] for r in recs), default=0)))
    by_mode = collections.Counter("req=%d had=%d" % (r["req"], r["had"]) for r in mine)
    table("(a) by mode", by_mode, len(mine))
    for req in sorted(set(r["req"] for r in mine)):
        sub = [r for r in mine if r["req"] == req]
        c = collections.Counter()
        for r in sub:
            site, vfs = callers(r["frames"])
            c["%s  <-  %s" % (site, vfs)] += 1
        table("(b) req=%d callers (first outside the ilock layer <- first outside the module)" % req,
              c, len(sub))
    # (c) pairs, per pid, in time order
    by_pid = collections.defaultdict(list)
    for r in mine:
        by_pid[r["pid"]].append(r)
    pairs = collections.Counter()
    npairs = 0
    gaps = []
    for pid, lst in by_pid.items():
        lst.sort(key=lambda r: (r["t_us"], r["n"]))
        for i, r in enumerate(lst):
            if r["req"] != 3:
                continue
            for s in lst[i + 1:]:
                if s["t_us"] - r["t_us"] > pair_us:
                    break
                if s["req"] == 5 and s["had"] == 3:
                    pr_site, pr_vfs = callers(r["frames"])
                    ex_site, ex_vfs = callers(s["frames"])
                    pairs["PR %s <- %s  ==>  EX %s <- %s" % (pr_site, pr_vfs, ex_site, ex_vfs)] += 1
                    gaps.append(s["t_us"] - r["t_us"])
                    npairs += 1
                    break
    nreq3 = sum(1 for r in mine if r["req"] == 3)
    print("(c) PAIRS (req=3 then req=5 had=3 on the same pid within %d us): %d of %d req=3" % (
        pair_us, npairs, nreq3))
    if gaps:
        gaps.sort()
        print("    gap_us median=%d p90=%d max=%d" % (
            gaps[len(gaps) // 2], gaps[min(len(gaps) - 1, int(len(gaps) * 0.9))], gaps[-1]))
    table("    by PR caller ==> EX caller", pairs, npairs)
    return mine


def main():
    ap = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    ap.add_argument("kmsg", nargs="+")
    ap.add_argument("--ino", type=int, help="directory inode (default: the most acquired)")
    ap.add_argument("--pair-us", type=int, default=50000)
    ap.add_argument("--examples", type=int, default=0,
                    help="print the full frames of N req=3 lines per caller")
    args = ap.parse_args()

    per_file = [(p, parse(p)) for p in args.kmsg]
    allrecs = [r for _, recs in per_file for r in recs]
    if not allrecs:
        print("no P-DIRACQ lines in", " ".join(args.kmsg))
        return 1
    ino = args.ino
    if ino is None:
        ino = collections.Counter(r["ino"] for r in allrecs).most_common(1)[0][0]
    for path, recs in per_file:
        mine = census(path, recs, ino, args.pair_us)
        if args.examples:
            seen = collections.Counter()
            for r in mine:
                if r["req"] != 3:
                    continue
                key = callers(r["frames"])
                if seen[key] >= args.examples:
                    continue
                seen[key] += 1
                print("    EXAMPLE req=3 had=%d pid=%d comm=%s: %s" % (
                    r["had"], r["pid"], r["comm"],
                    " < ".join(n for n, _ in r["frames"])))
    if len(per_file) > 1:
        census("ALL", allrecs, ino, args.pair_us)
    return 0


if __name__ == "__main__":
    sys.exit(main())
