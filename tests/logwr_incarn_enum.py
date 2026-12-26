#!/usr/bin/env python3
"""Enumerate P-LOGWR-INCARN-MISMATCH lines in kept rig run directories.

usage: logwr_incarn_enum.py RUN_DIR [RUN_DIR ...]

Reads RUN_DIR/kernlog_<node> and kernlog_<node>.gz (gzip is detected by name).
Per node, the log is scoped to the row: take the run= value of the LAST
'mxfs-drc-START rank=' line, and keep lines from the FIRST START line carrying
that run=<pid> to end of file.  A node with no START line is reported and
contributes 0 scoped lines.  Prints scoped and unscoped distributions, and every
scoped line that is not (dlm_mode=5 and incore_gen-img_gen in {0,1}) with the
next 3 log lines.  Identical lines are not deduped (a dedupe check reports how
many byte-identical duplicates exist).
"""
import gzip
import os
import re
import sys
from collections import Counter

TAG = "P-LOGWR-INCARN-MISMATCH"
START_RE = re.compile(r"mxfs-drc-START rank=\S+ run=(\S+)")
KV_RE = re.compile(r"(\w+)=(\S+)")
DIST_FIELDS = ["dlm_mode", "staged", "rf", "dem", "comm"]


def read_lines(path):
    opener = gzip.open if path.endswith(".gz") else open
    with opener(path, "rt", errors="replace") as fh:
        return fh.read().split("\n")


def kernlogs(rundir):
    out = {}
    for name in sorted(os.listdir(rundir)):
        m = re.fullmatch(r"kernlog_(.+?)(\.gz)?", name)
        if m:
            out[m.group(1)] = os.path.join(rundir, name)
    return out


def parse(line):
    body = line.split(TAG, 1)[1].split(" -- ", 1)[0]
    return dict(KV_RE.findall(body))


def scope_start(lines):
    runs = [(i, m.group(1)) for i, l in enumerate(lines) if (m := START_RE.search(l))]
    if not runs:
        return None, None
    last = runs[-1][1]
    first = next(i for i, r in runs if r == last)
    return first, last


def dist_report(title, recs):
    print("  %s" % title)
    deltas = Counter()
    modes = Counter()
    for r in recs:
        try:
            deltas[int(r["incore_gen"]) - int(r["img_gen"])] += 1
        except (KeyError, ValueError):
            deltas["unparsable"] += 1
        modes[(r.get("img_mode"), r.get("incore_mode"))] += 1
    ints = {k: v for k, v in deltas.items() if k != "unparsable"}
    print("    (incore_gen - img_gen) exact 0: %d, exact 1: %d, other negative: %d, other positive>1: %d, unparsable: %d; distinct values: %d"
          % (ints.get(0, 0), ints.get(1, 0),
             sum(v for k, v in ints.items() if k < 0),
             sum(v for k, v in ints.items() if k > 1),
             deltas.get("unparsable", 0), len(ints)))
    print("    (incore_gen - img_gen) most common 8:", deltas.most_common(8))
    if len(ints) <= 12:
        print("    (incore_gen - img_gen) full:", dict(sorted(ints.items())))
    print("    (img_mode, incore_mode):", dict(modes))
    for f in DIST_FIELDS:
        print("    %s:" % f, dict(Counter(r.get(f, "<absent>") for r in recs)))


def main(argv):
    if not argv:
        print(__doc__)
        return 2
    fields_seen = Counter()
    example = None
    grand = {"scoped": 0, "unscoped": 0}
    grand_recs = []
    grand_out = []
    for rundir in argv:
        print("=" * 78)
        print("ROW", rundir)
        logs = kernlogs(rundir)
        scoped_recs, unscoped_recs, outclass = [], [], []
        nostart = []
        suppressed = 0
        per_node = {}
        seen_lines = Counter()
        for node, path in logs.items():
            lines = read_lines(path)
            first, run = scope_start(lines)
            if first is None:
                nostart.append(node)
            un = [i for i, l in enumerate(lines) if TAG in l]
            sc = [i for i in un if first is not None and i >= first]
            per_node[node] = (len(un), len(sc), run)
            for i in un:
                seen_lines[lines[i]] += 1
                rec = parse(lines[i])
                for k in rec:
                    fields_seen[k] += 1
                if example is None:
                    example = lines[i]
                unscoped_recs.append(rec)
                if i in set(sc):
                    scoped_recs.append(rec)
                    try:
                        d = int(rec["incore_gen"]) - int(rec["img_gen"])
                    except (KeyError, ValueError):
                        d = None
                    if not (rec.get("dlm_mode") == "5" and d in (0, 1)):
                        outclass.append((node, lines[i], lines[i + 1:i + 4]))
            # 'callbacks suppressed' lines within +-3 lines of any mismatch line
            for i in un:
                for j in range(max(0, i - 3), min(len(lines), i + 4)):
                    if "callbacks suppressed" in lines[j]:
                        suppressed += 1
        print("  per node (node: unscoped, scoped, run):")
        for node, (u, s, run) in per_node.items():
            print("    %s: %d, %d, run=%s" % (node, u, s, run))
        print("  nodes with no START line:", nostart or "none")
        print("  TOTAL unscoped=%d scoped=%d" % (len(unscoped_recs), len(scoped_recs)))
        print("  byte-identical duplicate lines (extra copies beyond first, unscoped):",
              sum(c - 1 for c in seen_lines.values()))
        print("  'callbacks suppressed' lines within 3 lines of a mismatch line:", suppressed)
        dist_report("SCOPED distributions", scoped_recs)
        dist_report("UNSCOPED distributions", unscoped_recs)
        print("  out-of-class scoped lines (count before truncation): %d" % len(outclass))
        for node, line, nxt in outclass:
            print("  OOC row=%s node=%s" % (os.path.basename(rundir), node))
            print("    LINE:", line)
            for n in nxt:
                print("    NEXT:", n)
        grand["scoped"] += len(scoped_recs)
        grand["unscoped"] += len(unscoped_recs)
        grand_recs += scoped_recs
        grand_out += outclass
    print("=" * 78)
    print("FIELDS FOUND (name: occurrences, unscoped, all rows):", dict(fields_seen))
    print("EXAMPLE:", example)
    print("GRAND TOTAL", grand)
    dist_report("GRAND SCOPED distributions", grand_recs)
    print("  GRAND out-of-class scoped count: %d" % len(grand_out))
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
