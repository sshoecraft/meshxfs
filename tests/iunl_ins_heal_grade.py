#!/usr/bin/env python3
"""Grade one tests/noino_reclaim_lap.sh evidence directory for the insert heal's guard
(D-2TCP-SOAK-UNLINKED-INODE-LOST-FROM-ITS-AGI-BUCKET-ORPHANED-AT-THE-COLD-AUDIT, H-ORPH1).

It prints the measures a lapq_iuh* READ names, per node and for the lap, and decides nothing:

  J  iunl_ins_race_injected   injections whose iget of the head succeeded
  N  iunl_ins_alloc_n         heals whose -ENOENT head the disk agreed on and the inode btree called allocated
  K  iunl_ins_alloc_kept      of those, kept and chained to
  X  iunl_ins_heal_cut        heads cut

then every P-INS-ENOENT-HEAD line bucketed by (inj, asked, imap, alloc, keep, brset, lc0, lc1), each
P-IUNL-INS-RACE-INJECT rc, the cold audit's error lines with each orphan's inode matched against the heads
the P-INS-ENOENT-HEAD lines name (a cut head or the inode it was inserted ahead of), and the kernel lines
that mark a shutdown, a hung task, or a task in xfs_iunlink_reload_next.

Usage: tests/iunl_ins_heal_grade.py <evidence-dir> [<evidence-dir> ...]
"""
import collections
import os
import re
import sys

CTRS = ("iunl_ins_alloc_keep", "iunl_ins_race_inject", "iunl_ins_race_injected", "iunl_ins_alloc_n",
        "iunl_ins_alloc_kept", "iunl_ins_heal_cut", "preacq_relock_dead_estale", "recycle_poisoned_reread",
        "evict_noino_honor", "cluster_plock")
HEAD_RE = re.compile(r"P-INS-ENOENT-HEAD (.*?) -- (.*)$")
INJ_RE = re.compile(r"P-IUNL-INS-RACE-INJECT (.*?) -- ")
KV_RE = re.compile(r"(\w+)=(\S+)")
SHUT_RE = re.compile(r"(Filesystem has been shut down|xfs_do_force_shutdown|Corruption of in-memory data|"
                     r"metadata I/O error|Internal error|BUG:|Oops|WARNING: CPU|kernel BUG)")
HANG_RE = re.compile(r"(blocked for more than|hung_task|xfs_iunlink_reload_next)")
ORPHAN_RE = re.compile(r"inode (\d+): allocated, nlink=0, on NO AGI unlinked bucket")


def ctrs(path):
    out = {}
    if not os.path.exists(path):
        return out
    for line in open(path, errors="replace"):
        m = re.match(r"\s*NCL_CTR (\w+)=(-?\d+)", line)
        if m:
            out[m.group(1)] = int(m.group(2))
    return out


def scan_kmsg(path):
    heads, injs, shut, hang = [], [], [], []
    if not os.path.exists(path):
        return None
    with open(path, errors="replace") as f:
        for n, line in enumerate(f, 1):
            if "P-INS-ENOENT-HEAD" in line:
                m = HEAD_RE.search(line)
                if m:
                    d = dict(KV_RE.findall(m.group(1)))
                    d["why"] = m.group(2).strip()
                    d["line"] = n
                    heads.append(d)
            elif "P-IUNL-INS-RACE-INJECT" in line:
                m = INJ_RE.search(line)
                if m:
                    d = dict(KV_RE.findall(m.group(1)))
                    d["line"] = n
                    injs.append(d)
            elif SHUT_RE.search(line):
                shut.append((n, line.rstrip()[:300]))
            elif HANG_RE.search(line):
                hang.append((n, line.rstrip()[:300]))
    return heads, injs, shut, hang


def grade(d):
    print("=" * 100)
    print("EVIDENCE", d)
    agcount_ino = None
    all_heads = []
    for node in ("A", "B"):
        c = ctrs(os.path.join(d, "ctr_%s.txt" % node))
        print("node %s ctr: %s" % (node, " ".join("%s=%s" % (k, c.get(k, "-")) for k in CTRS)))
        r = scan_kmsg(os.path.join(d, "kmsg_%s.txt" % node))
        if r is None:
            print("node %s kmsg: MISSING" % node)
            continue
        heads, injs, shut, hang = r
        all_heads += [(node, h) for h in heads]
        rc = collections.Counter(i.get("rc") for i in injs)
        print("node %s P-IUNL-INS-RACE-INJECT lines=%d by rc: %s" % (node, len(injs), dict(rc)))
        b = collections.Counter((h.get("inj"), h.get("asked"), h.get("imap"), h.get("alloc"), h.get("keep"),
                                 h.get("brset"), h.get("lc0"), h.get("lc1"), h.get("nlink0"),
                                 "mode0set" if h.get("mode0", "00") not in ("00", "0") else "mode0=0")
                                for h in heads)
        print("node %s P-INS-ENOENT-HEAD lines=%d" % (node, len(heads)))
        for k, v in sorted(b.items(), key=lambda kv: -kv[1]):
            print("    %4d  inj=%s asked=%s imap=%s alloc=%s keep=%s brset=%s lc0=%s lc1=%s nlink0=%s %s" % ((v,) + k))
        bad = [h for h in heads if h.get("alloc") == "1" and h.get("keep") == "0"]
        print("node %s alloc=1 keep=0 lines: %d" % (node, len(bad)))
        print("node %s shutdown/oops/error lines: %d" % (node, len(shut)))
        for n, l in shut[:8]:
            print("    kmsg_%s.txt:%d %s" % (node, n, l))
        print("node %s hang/reload lines: %d" % (node, len(hang)))
        for n, l in hang[:8]:
            print("    kmsg_%s.txt:%d %s" % (node, n, l))
    chk = os.path.join(d, "chk.txt")
    if os.path.exists(chk):
        text = open(chk, errors="replace").read()
        errs = [l for l in text.splitlines() if "ERROR" in l]
        print("chk.txt error lines: %d" % len(errs))
        for l in errs[:20]:
            print("    " + l.strip()[:240])
        orphans = [int(x) for x in ORPHAN_RE.findall(text)]
        for o in orphans:
            as_ins = [(node, h) for node, h in all_heads if h.get("ino") == str(o)]
            as_head = [(node, h) for node, h in all_heads if head_ino(h) == o]
            print("    orphan %d: inserted ino of %d line(s), head of %d line(s)%s" % (
                o, len(as_ins), len(as_head),
                "".join(" [head %s kmsg_%s:%s inj=%s alloc=%s keep=%s]" % (
                    node, node, h["line"], h.get("inj"), h.get("alloc"), h.get("keep"))
                    for node, h in as_head[:6])))
        if orphans:
            print("    an orphan that is no line's head may still be the tail behind a cut head: read its chain")
    else:
        print("chk.txt: MISSING")


def head_ino(h):
    """The head's inode number: the inserted inode's AG base (its ino less its agino) plus the head's agino."""
    try:
        ino = int(h["ino"])
        return ino - int(h["agino"], 16) + int(h["head"], 16)
    except (KeyError, ValueError):
        return None


if __name__ == "__main__":
    if len(sys.argv) < 2:
        print(__doc__)
        sys.exit(2)
    for d in sys.argv[1:]:
        grade(d)
