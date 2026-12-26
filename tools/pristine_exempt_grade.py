#!/usr/bin/env python3
"""pristine_exempt_grade.py -- the measures lapq_pri1's READ grades a
tests/noino_reclaim_lap.sh lap on, for
D-NEW-INODE-FIRST-FLUSH-DROPPED-AS-A-RESURRECTION-THEN-EVICT-OBLIGATION-SHUTDOWN.
It prints counts and the lines they come from; it gives no verdict.

Usage: tools/pristine_exempt_grade.py <evidence dir> [<evidence dir> ...]

Per node (kmsg_A.txt / kmsg_B.txt):
  injected   inos named by P-DBG-GEN-NEAR-INIT (the test-only injector)
  skip       P25-RESURRECT-SKIP lines: total, and those whose ino was injected
  exempt     P25-PRISTINE-EXEMPT lines: total, and those whose ino was injected
  evict      P237-EVICT-OBLIGATION lines
  faults     shutdown lines, BUG:/Oops lines, hung-task reports
Per lap: the cold audit's rc line (chk.txt).  The lap's RESULT line is in the
queue log (QUEUE lap=N rc=...).
"""
import os
import re
import sys

KMSG_RE = re.compile(r"^(\d+),(\d+),(\d+),[^;]*;(.*)$")


def msgs_of(path):
    out = []
    with open(path, "rb") as f:
        for raw in f:
            m = KMSG_RE.match(raw.decode("utf-8", "replace").rstrip("\n"))
            if m:
                out.append(m.group(4))
    return out


def ino_of(msg):
    m = re.search(r"\bino=(\d+)", msg)
    return m.group(1) if m else None


def node_report(evdir, node):
    path = os.path.join(evdir, "kmsg_%s.txt" % node)
    print("node %s:" % node)
    if not os.path.exists(path):
        print("  (no kmsg_%s.txt)" % node)
        return
    msgs = msgs_of(path)
    injected = {ino_of(m) for m in msgs if "P-DBG-GEN-NEAR-INIT" in m}
    injected.discard(None)
    skips = [m for m in msgs if "P25-RESURRECT-SKIP" in m]
    exempts = [m for m in msgs if "P25-PRISTINE-EXEMPT" in m]
    skip_inj = [m for m in skips if ino_of(m) in injected]
    exempt_inj = [m for m in exempts if ino_of(m) in injected]
    evict = [m for m in msgs if "P237-EVICT-OBLIGATION" in m]
    shut = [m for m in msgs if "Filesystem has been shut down" in m
            or "Shutting down filesystem" in m or "Corruption of in-memory data" in m]
    bug = [m for m in msgs if re.search(r"\bBUG:|\bOops\b", m)]
    hung = [m for m in msgs if "blocked for more than" in m]
    print("  injected  %d inos" % len(injected))
    print("  skip      total=%d injected=%d" % (len(skips), len(skip_inj)))
    for m in (skip_inj or skips)[:3]:
        print("            " + m[:260])
    print("  exempt    total=%d injected=%d" % (len(exempts), len(exempt_inj)))
    for m in exempt_inj[:2]:
        print("            " + m[:220])
    print("  evict     P237=%d" % len(evict))
    for m in evict[:2]:
        print("            " + m[:220])
    print("  faults    shutdown=%d bug=%d hung=%d" % (len(shut), len(bug), len(hung)))
    for m in (shut + bug + hung)[:4]:
        print("            " + m[:200])


def lap_report(evdir):
    print("=== %s" % evdir)
    for node in ("A", "B"):
        node_report(evdir, node)
    chk = os.path.join(evdir, "chk.txt")
    if os.path.exists(chk):
        with open(chk, "rb") as f:
            text = f.read().decode("utf-8", "replace")
        rcs = re.findall(r"(?m)^.*\brc=\d+.*$", text)
        print("  chk       clean=%d %s" % (1 if "filesystem clean" in text else 0,
                                           rcs[-1][:160] if rcs else ""))
    else:
        print("  chk       (no chk.txt)")


def main(argv):
    if len(argv) < 2:
        print("usage: tools/pristine_exempt_grade.py <evidence dir> [...]")
        return 2
    for d in argv[1:]:
        if not os.path.isdir(d):
            print("not a directory: %s" % d)
            return 2
        lap_report(d)
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
