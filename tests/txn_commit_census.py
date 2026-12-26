#!/usr/bin/env python3
"""tests/txn_commit_census.py KMSG [KMSG...] [--top N] [--ino INO]

Counts the TCP lock manager's inode transitions from the P-TXN-COMMIT probe lines (dlm/dlm.c dlm_txn_commit, dynamic
debug) in kernel logs kept by a lap (tests/noino_reclaim_lap.sh's kmsg_A.txt / kmsg_B.txt, raw /dev/kmsg records or
dmesg text).  The master of an inode commits every transition of it, so the node whose log prints an inode's lines is
its master.

For each inode (the N with the most transitions, or the one named) and each node that printed it:
  B  rel>=1 and grant>=1: one transition retired a holder and granted (bundled); split by whether the grant went to the
     node the release came from (B_self) or to another (B_other)
  R  rel>=1 and grant=0: a release committed alone
  G  rel=0 and grant>=1: a grant committed alone
  N  rel=0 and grant=0
  PAIR  an R followed by a G for another node than the R's releaser, before any other transition of that inode
  wall  us= per class: count, median, p90, max; rc!=0 and attempts>1 counted
Order within a node is the log's own (the record sequence number, or the line order of dmesg text).

Prints one INO line per inode and node, the class lines under it, and a CENSUS line for the top inode.  Exit 0 when at
least one line was parsed, 2 otherwise.

THE BUSIEST INODE IS NOT NECESSARILY A DIRECTORY.  In the noino_reclaim soak (integrity/node/stampio.py soak) the most
transitions belong to <dir>/counter.dat, the regular file both nodes lock and rewrite; the shared names directory
<dir>/ns is second.  lapq_txc1 and lapq_txc2 graded counter.dat as "the soak directory" (txc1 ino 133; in that run the
directory was 132).  So every inode printed carries kind= and name= as the logs themselves give them: a P-DIRACQ line
or a P-LKUP-DIR-INCARN* line (which also names it) makes it a directory, a P-CLMERGE line's bmode= gives its file type.
--dir NAME picks the directory the logs name NAME; --dirs-only ranks only inodes known to be directories.
"""
import argparse
import re
import statistics
import sys

LINE = re.compile(r"P-TXN-COMMIT ino=(\d+) items=(\d+) rel=(\d+) grant=(\d+) rel_owner=(\d+) grant_owner=(\d+) "
                  r"grant_mode=(\d+) self=(\d+) rc=(-?\d+) us=(\d+) attempts=(\d+)")
# What the logs say an inode is (see the docstring): directory evidence, a named directory, a file type.
DIRACQ = re.compile(r"P-DIRACQ n=\d+ ino=(\d+) ")
DIRNAME = re.compile(r"P-LKUP-DIR-INCARN\S* ino=(\d+) gen=\d+ pino=\d+ name=(\S+)")
CLMERGE = re.compile(r"P-CLMERGE \S+ ino=(\d+) .*?bmode=0?([0-7]+)")


def kind_of(mode_octal):
    fmt = int(mode_octal, 8) & 0o170000
    return {0o040000: "dir", 0o100000: "file", 0o120000: "symlink"}.get(fmt, "mode%o" % fmt)


def learn_kinds(paths):
    """ino -> {"kind": ..., "names": set()} from every log given."""
    seen = {}
    for path in paths:
        with open(path, errors="replace") as f:
            for line in f:
                if "P-DIRACQ" in line:
                    m = DIRACQ.search(line)
                    if m:
                        seen.setdefault(int(m.group(1)), {"kind": None, "names": set()})["kind"] = "dir"
                elif "P-LKUP-DIR-INCARN" in line:
                    m = DIRNAME.search(line)
                    if m:
                        e = seen.setdefault(int(m.group(1)), {"kind": None, "names": set()})
                        e["kind"] = "dir"
                        e["names"].add(m.group(2))
                elif "P-CLMERGE" in line:
                    m = CLMERGE.search(line)
                    if m:
                        e = seen.setdefault(int(m.group(1)), {"kind": None, "names": set()})
                        if e["kind"] is None:
                            e["kind"] = kind_of(m.group(2))
    return seen


def describe(kinds, ino):
    e = kinds.get(ino)
    if not e:
        return "kind=? name=?"
    return "kind=%s name=%s" % (e["kind"] or "?", ",".join(sorted(e["names"])) or "?")


def pct(vals, p):
    if not vals:
        return 0
    s = sorted(vals)
    k = min(len(s) - 1, max(0, int(round(p / 100.0 * (len(s) - 1)))))
    return s[k]


def wall(vals):
    if not vals:
        return "n=0"
    return "n=%d median_us=%d p90_us=%d max_us=%d" % (len(vals), int(statistics.median(vals)), pct(vals, 90), max(vals))


def parse(path):
    out = []
    with open(path, errors="replace") as f:
        for i, line in enumerate(f):
            m = LINE.search(line)
            if not m:
                continue
            ino, items, rel, grant, rown, gown, gmode, self_id, rc, us, att = (int(x) for x in m.groups())
            out.append({"order": i, "ino": ino, "items": items, "rel": rel, "grant": grant, "rel_owner": rown,
                        "grant_owner": gown, "grant_mode": gmode, "self": self_id, "rc": rc, "us": us,
                        "attempts": att})
    return out


def census(recs):
    cls = {"B_other": [], "B_self": [], "R": [], "G": [], "N": []}
    pairs = 0
    pair_us = []
    rc_bad = sum(1 for r in recs if r["rc"] != 0)
    retried = sum(1 for r in recs if r["attempts"] > 1)
    for i, r in enumerate(recs):
        if r["rel"] >= 1 and r["grant"] >= 1:
            cls["B_self" if r["grant_owner"] == r["rel_owner"] else "B_other"].append(r["us"])
        elif r["rel"] >= 1:
            cls["R"].append(r["us"])
            nxt = recs[i + 1] if i + 1 < len(recs) else None
            if nxt and nxt["rel"] == 0 and nxt["grant"] >= 1 and nxt["grant_owner"] != r["rel_owner"]:
                pairs += 1
                pair_us.append(r["us"] + nxt["us"])
        elif r["grant"] >= 1:
            cls["G"].append(r["us"])
        else:
            cls["N"].append(r["us"])
    return cls, pairs, pair_us, rc_bad, retried


def main():
    ap = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    ap.add_argument("kmsg", nargs="+")
    ap.add_argument("--top", type=int, default=3)
    ap.add_argument("--ino", type=int)
    ap.add_argument("--dir", metavar="NAME", help="the directory the logs name NAME (P-LKUP-DIR-INCARN* name=)")
    ap.add_argument("--dirs-only", action="store_true", help="rank only inodes the logs show to be directories")
    a = ap.parse_args()
    per = {}
    total = 0
    for path in a.kmsg:
        recs = parse(path)
        total += len(recs)
        print("FILE %s lines=%d" % (path, len(recs)))
        for r in recs:
            per.setdefault((r["ino"], path), []).append(r)
    if not total:
        print("CENSUS none: no P-TXN-COMMIT line in %s" % " ".join(a.kmsg))
        return 2
    kinds = learn_kinds(a.kmsg)
    by_ino = {}
    for (ino, path), recs in per.items():
        by_ino[ino] = by_ino.get(ino, 0) + len(recs)
    if a.ino is not None:
        inos = [a.ino]
    elif a.dir is not None:
        inos = [i for i, e in kinds.items() if e["kind"] == "dir" and a.dir in e["names"]]
        if not inos:
            print("CENSUS none: no directory named %s in the logs (P-LKUP-DIR-INCARN* name=)" % a.dir)
            return 2
    else:
        ranked = sorted(by_ino.items(), key=lambda kv: -kv[1])
        if a.dirs_only:
            ranked = [kv for kv in ranked if kinds.get(kv[0], {}).get("kind") == "dir"]
        inos = [i for i, _ in ranked[:a.top]]
    print("INODES with transitions=%d; top: %s" % (len(by_ino), " ".join("%d:%d" % (i, by_ino.get(i, 0)) for i in inos)))
    for ino in inos:
        print("KIND ino=%d %s" % (ino, describe(kinds, ino)))
    first = None
    for ino in inos:
        for path in a.kmsg:
            recs = sorted(per.get((ino, path), []), key=lambda r: r["order"])
            if not recs:
                continue
            cls, pairs, pair_us, rc_bad, retried = census(recs)
            b = len(cls["B_other"]) + len(cls["B_self"])
            print("INO %d on %s transitions=%d B=%d (B_other=%d B_self=%d) R=%d G=%d N=%d PAIR=%d rc_nonzero=%d "
                  "retried=%d items_max=%d" % (ino, path, len(recs), b, len(cls["B_other"]), len(cls["B_self"]),
                                               len(cls["R"]), len(cls["G"]), len(cls["N"]), pairs, rc_bad, retried,
                                               max(r["items"] for r in recs)))
            for k in ("B_other", "B_self", "R", "G", "N"):
                print("  %-7s %s" % (k, wall(cls[k])))
            print("  PAIR    %s (the R's us plus the G's)" % wall(pair_us))
            if first is None:
                first = (ino, path, b, pairs, len(recs))
    if first:
        ino, path, b, pairs, n = first
        print("CENSUS ino=%d %s master_log=%s transitions=%d B=%d PAIR=%d verdict=%s" % (
            ino, describe(kinds, ino), path, n, b, pairs, "PAIR>=B" if pairs >= b else "B>PAIR"))
    return 0


if __name__ == "__main__":
    sys.exit(main())
