#!/usr/bin/env python3
"""Grade one tests/noino_reclaim_lap.sh evidence directory for the unlinked-list reload's spin
(D-INSERT-RELOAD-SPINS-ON-AN-INACTIVATING-HEAD-WHILE-HOLDING-THE-AGI-IT-NEEDS, H-SPIN1).

It prints the measures lapq_irs1's READ names, per node and for the lap, and decides nothing:

  J  iunl_reload_inact_injected  injections whose member was INACTIVATING when its reload went on
  I  iunl_reload_incore_n        reloads that found the member in core and set its backref (iunl_reload_incore=1)
  P  iunl_reload_spin_n          reloads whose iget was answered -EAGAIN 1000 times

then the P-IUNL-RELOAD-INACT-INJECT lines bucketed by (why, lc), the P-UNL-RELOAD-INCORE lines by lc, every
P-UNL-RELOAD-SPIN line with the lines after it (its stack), whether each injection with lc=inactivating was
followed on its node by an in-core find of the same member, the hung-task reports with the frames after them,
any shutdown/oops line, and the cold audit's error lines.

Usage: tests/iunl_reload_spin_grade.py <evidence-dir> [<evidence-dir> ...]
"""
import collections
import os
import re
import sys

CTRS = ("iunl_reload_incore", "iunl_reload_inact_inject", "iunl_reload_inact_injected", "iunl_reload_incore_n",
        "iunl_reload_spin_n", "iunl_ins_alloc_keep", "recycle_poisoned_reread", "preacq_relock_dead_estale",
        "evict_noino_honor", "cluster_plock")
KV_RE = re.compile(r"(\w+)=(\S+)")
SHUT_RE = re.compile(r"(Filesystem has been shut down|Shutting down filesystem|xfs_do_force_shutdown|"
                     r"Corruption of in-memory data|BUG:|Oops|kernel BUG)")
HUNG_RE = re.compile(r"blocked for more than")
AGINO_LOG = 21


def ctrs(path):
    out = {}
    if os.path.exists(path):
        for line in open(path, errors="replace"):
            m = re.match(r"\s*NCL_CTR (\w+)=(-?\d+)", line)
            if m:
                out[m.group(1)] = int(m.group(2))
    return out


def fields(line, tag):
    body = line.split(tag, 1)[1].split(" -- ", 1)[0]
    return dict(KV_RE.findall(body))


def grade_node(d, node):
    c = ctrs(os.path.join(d, "ctr_%s.txt" % node))
    print("node %s ctr: %s" % (node, " ".join("%s=%s" % (k, c.get(k, "-")) for k in CTRS)))
    path = os.path.join(d, "kmsg_%s.txt" % node)
    if not os.path.exists(path):
        print("node %s kmsg: MISSING" % node)
        return
    lines = open(path, errors="replace").read().splitlines()
    inj, incore, spins, hung, shut = [], [], [], [], []
    for n, line in enumerate(lines):
        if "P-IUNL-RELOAD-INACT-INJECT" in line:
            inj.append((n + 1, fields(line, "P-IUNL-RELOAD-INACT-INJECT")))
        elif "P-UNL-RELOAD-INCORE" in line:
            incore.append((n + 1, fields(line, "P-UNL-RELOAD-INCORE")))
        elif "P-UNL-RELOAD-SPIN" in line:
            spins.append((n + 1, line, lines[n + 1:n + 25]))
        elif HUNG_RE.search(line):
            hung.append((n + 1, line, lines[n + 1:n + 30]))
        elif SHUT_RE.search(line):
            shut.append((n + 1, line))
    b = collections.Counter((f.get("why"), f.get("lc")) for _, f in inj)
    print("node %s P-IUNL-RELOAD-INACT-INJECT lines=%d" % (node, len(inj)))
    for k, v in sorted(b.items(), key=lambda kv: -kv[1]):
        print("    %4d  why=%s lc=%s" % (v, k[0], k[1]))
    b = collections.Counter(f.get("lc") for _, f in incore)
    print("node %s P-UNL-RELOAD-INCORE lines=%d by lc: %s" % (node, len(incore), dict(b)))
    # an injection's member is its ino; an in-core find names next_agino, so match on the AG-relative number.
    # AGINO_LOG is the rig volume's (20 GB, agcount 20): ino 2107367 is AG 1 agino 0x27e7 (2107367 - 2^21).
    for _, f in inj:
        if (f.get("lc") or "").lower() != "inactivating":
            continue
        ino = int(f.get("ino", "0"))
        found = False
        for _, g in incore:
            try:
                na = int(g.get("next_agino", "0x0"), 16)
            except ValueError:
                continue
            if na and ino % (1 << AGINO_LOG) == na:
                found = True
                break
        print("    injection ino=%d lc=inactivating -> in-core find of the same member: %s" % (ino, "yes" if found else "NO"))
    print("node %s P-UNL-RELOAD-SPIN lines=%d" % (node, len(spins)))
    for n, line, after in spins[:4]:
        print("    kmsg_%s.txt:%d %s" % (node, n, line.split(";", 1)[-1][:300]))
        for a in after:
            if "+0x" in a:
                print("        " + a.split(";", 1)[-1][:160])
    print("node %s hung-task reports=%d" % (node, len(hung)))
    for n, line, after in hung[:4]:
        print("    kmsg_%s.txt:%d %s" % (node, n, line.split(";", 1)[-1][:200]))
        for a in after:
            if "+0x" in a:
                print("        " + a.split(";", 1)[-1][:160])
    print("node %s shutdown/oops lines=%d" % (node, len(shut)))
    for n, line in shut[:6]:
        print("    kmsg_%s.txt:%d %s" % (node, n, line.split(";", 1)[-1][:240]))


def grade(d):
    print("=" * 100)
    print("EVIDENCE", d)
    for node in ("A", "B"):
        grade_node(d, node)
    chk = os.path.join(d, "chk.txt")
    if os.path.exists(chk):
        errs = [l.strip() for l in open(chk, errors="replace") if "ERROR" in l]
        print("chk.txt error lines: %d" % len(errs))
        for l in errs[:12]:
            print("    " + l[:240])
    else:
        print("chk.txt: MISSING")


if __name__ == "__main__":
    if len(sys.argv) < 2:
        print(__doc__)
        sys.exit(2)
    for d in sys.argv[1:]:
        grade(d)
