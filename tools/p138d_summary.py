#!/usr/bin/env python3
"""p138d_summary.py -- sums the P138D stage-d split of slow lock releases in a
lap's kernel logs, per node and inode (lapq_sti1's READ, for
D-2TCP-NOINO-SOAK-OPS-STALL-OVER-30S-WITH-LOCK-TIMEOUTS-ON-THE-SHARED-DIR).
Counts and sums only; no verdict.

Usage: tools/p138d_summary.py <evidence dir> [<ino> ...]   (default inos: all)

Per node and inode: P138D lines, sd_ms total, each span's total and share of
sd_ms, how many lines each span was the largest in; then the P138-BAST sx (wire
unlock, us) total for the same inode.
"""
import collections
import os
import re
import sys

SPANS = ("stale", "prerace", "race", "precore", "core", "h26", "bmbt", "pub", "tail")


def main(argv):
    if len(argv) < 2:
        print("usage: tools/p138d_summary.py <evidence dir> [<ino> ...]")
        return 2
    evdir, want = argv[1], set(argv[2:])
    for node in ("A", "B"):
        path = os.path.join(evdir, "kmsg_%s.txt" % node)
        if not os.path.exists(path):
            print("node %s: (no kmsg_%s.txt)" % (node, node))
            continue
        per = collections.defaultdict(lambda: {"n": 0, "sd": 0, "spans": collections.Counter(),
                                               "top": collections.Counter(), "sx": 0, "bast": 0})
        with open(path, "rb") as f:
            for raw in f:
                line = raw.decode("utf-8", "replace")
                if "P138D " in line:
                    ino = re.search(r"\bino=(\d+)", line).group(1)
                    if want and ino not in want:
                        continue
                    p = per[ino]
                    p["n"] += 1
                    p["sd"] += int(re.search(r"\bsd_ms=(\d+)", line).group(1))
                    vals = {}
                    for s in SPANS:
                        m = re.search(r"\b%s=(-?\d+)" % s, line)
                        v = int(m.group(1)) if m else -1
                        vals[s] = v
                        if v > 0:
                            p["spans"][s] += v
                    p["top"][max(SPANS, key=lambda s: vals[s])] += 1
                elif "P138-BAST " in line:
                    ino = re.search(r"\bino=(\d+)", line).group(1)
                    if want and ino not in want:
                        continue
                    m = re.search(r"\bsx=(\d+)", line)
                    per[ino]["sx"] += int(m.group(1)) if m else 0
                    per[ino]["bast"] += 1
        print("node %s:" % node)
        for ino, p in sorted(per.items(), key=lambda kv: -kv[1]["sd"])[:8]:
            if not p["n"] and not p["bast"]:
                continue
            share = " ".join("%s=%d(%d%%)" % (s, p["spans"][s], 100 * p["spans"][s] // max(p["sd"], 1))
                             for s in SPANS if p["spans"][s])
            print("  ino=%s P138D=%d sd_ms=%d %s" % (ino, p["n"], p["sd"], share))
            print("          largest: %s; P138-BAST=%d sx_ms=%d" % (
                " ".join("%s=%d" % kv for kv in p["top"].most_common()), p["bast"], p["sx"] // 1000))
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
