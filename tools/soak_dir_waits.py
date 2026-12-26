#!/usr/bin/env python3
"""soak_dir_waits.py — line every node's kernel log up on one clock and show what held a directory.

  tools/soak_dir_waits.py <run dir> <ino>                    the slowest waits for <ino>, all nodes
  tools/soak_dir_waits.py <run dir> <ino> <from> <to> [re]   every node's lines between two times
                                                             (epoch seconds), merged in time order

Reads kernel_log.<node>.txt (or kmsg.<node>.txt) of an integrity run.  Each log's own clock is set
against wall time by the realms= field (epoch milliseconds) that P298-ADOPTCENSUS and
P139-TAILCENSUS lines carry; the offset is the median over the log's lines, and its spread is
printed so a log whose clock was not found is not silently misplaced.
"""
import glob
import os
import re
import statistics
import sys

STAMP = re.compile(r"^\[\s*(\d+\.\d+)\]\s?(.*)")


def load(run):
    out = {}
    paths = sorted(glob.glob(os.path.join(run, "kmsg.*.txt"))) or sorted(glob.glob(os.path.join(run, "kernel_log.*.txt")))
    for path in paths:
        node = os.path.basename(path).split(".")[1]
        lines, offs = [], []
        with open(path, errors="replace") as f:
            for raw in f:
                m = STAMP.match(raw.rstrip("\n"))
                if not m:
                    continue
                t = float(m.group(1))
                lines.append((t, m.group(2)))
                r = re.search(r"\brealms=(\d{13})\b", raw)
                if r:
                    offs.append(int(r.group(1)) / 1000.0 - t)
        if not offs:
            print("%s: no realms= line, left out" % node)
            continue
        off = statistics.median(offs)
        print("%s: offset %.3f from %d lines, spread %.3f s, log covers %.1f..%.1f" % (
            node, off, len(offs), max(offs) - min(offs), lines[0][0] + off, lines[-1][0] + off))
        out[node] = [(t + off, s) for t, s in lines]
    return out


def main():
    if len(sys.argv) not in (3, 5, 6):
        sys.exit(__doc__)
    logs, ino = load(sys.argv[1]), sys.argv[2]
    if len(sys.argv) == 3:
        rows = []
        for node, lines in logs.items():
            for t, s in lines:
                m = re.search(r"(P298-ADOPTCENSUS|P139-TAILCENSUS) ino=%s .*?(?:el_ms|elapsed_ms)=(\d+)" % ino, s)
                if m:
                    rows.append((int(m.group(2)), t, node, s))
        for ms, t, node, s in sorted(rows, reverse=True)[:40]:
            print("%6d ms  %.3f..%.3f %s %s" % (ms, t - ms / 1000.0, t, node, s[:230]))
        return
    lo, hi = float(sys.argv[3]), float(sys.argv[4])
    pat = re.compile(sys.argv[5]) if len(sys.argv) == 6 else None
    for t, node, s in sorted((t, n, s) for n, ls in logs.items() for t, s in ls if lo <= t <= hi):
        if pat is None or pat.search(s):
            print("%.3f %s %s" % (t, node, s[:420]))


if __name__ == "__main__":
    main()
