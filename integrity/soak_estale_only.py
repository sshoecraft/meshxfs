#!/usr/bin/env python3
"""soak_estale_only.py — did an integ-soak run fail only by ESTALE from contended names?

  integrity/soak_estale_only.py <run directory>...      (.../<stamp>/integ-soak[/r1])

Reads the run's own files and proves, or refuses, that its only failure is the one recorded as
D-2NODE-SHARED-DIR-RENAME-UNLINK-CONTENTION-RETURNS-EIO-CAW-ESTALE-TCP: an open, rename or unlink
of a shared name returned ESTALE and did nothing.  ONLY_ESTALE yes needs all of:
  - the filesystem check and the kernel-log gate passed (gate.txt);
  - every node finished (SOAK_DONE) and every reader reported;
  - no tally but error and unrenamed is non-zero, and the counter thread's error is 0;
  - every error printed is errno 116 (stampio prints the first 20 a node; the rest are counted);
  - the temp files left behind are exactly those acknowledged and never reported renamed.
Prints one line a run; exits 0 only when every run is ONLY_ESTALE yes.
"""
import glob
import os
import re
import sys

BAD = ("missing", "torn", "stale", "foreign", "future", "unwritten", "inflight", "gone", "stall")


def tallies(line):
    return {k: int(v) for k, v in re.findall(r"\b([a-z]+)=(\d+)", line)}


def check(run):
    if os.path.isdir(os.path.join(run, "r1")):
        run = os.path.join(run, "r1")
    why = []
    with open(os.path.join(run, "gate.txt")) as f:
        gate = f.read().split()
    why += ["no " + w for w in ("FS_CHECK_OK", "GATE_OK") if w not in gate]
    ack, ren, errors, printed = 0, 0, 0, 0
    ledgers = sorted(glob.glob(os.path.join(run, "soak.*")))
    readers = sorted(glob.glob(os.path.join(run, "verify.soak.*")))
    if not ledgers or len(ledgers) != len(readers):
        why.append("%d ledgers, %d readers" % (len(ledgers), len(readers)))
    for path in ledgers:
        node, seen = os.path.basename(path)[5:], set()
        with open(path, errors="replace") as f:
            for line in f:
                w = line.split()
                if not w:
                    continue
                if w[0] in ("SOAK_DONE", "INTEG_SOAK_NAMES", "INTEG_SOAK_COUNTER"):
                    seen.add(w[0])
                if w[0] == "ACK":
                    ack += 1
                elif w[0] == "REN":
                    ren += 1
                elif w[0].startswith("INTEG_SOAK_"):
                    t = tallies(line)
                    why += ["%s %s %s=%d" % (node, w[0], k, t[k]) for k in BAD if t.get(k)]
                    if w[0] == "INTEG_SOAK_COUNTER" and t.get("error"):
                        why.append("%s counter error=%d" % (node, t["error"]))
                    if w[0] == "INTEG_SOAK_NAMES":
                        errors += t.get("error", 0)
                elif w[0] == "PROBLEM":
                    printed += 1
                    if "[Errno 116]" not in line:
                        why.append("%s: %s" % (node, line.strip()[:160]))
        if len(seen) != 3:
            why.append("%s did not finish" % node)
    left = set()
    for path in readers:
        with open(path, errors="replace") as f:
            result = [ln for ln in f if ln.startswith("INTEG_SOAK ")]
        if len(result) != 1:
            why.append("%s: no result" % os.path.basename(path))
            continue
        t = tallies(result[0])
        why += ["%s %s=%d" % (os.path.basename(path), k, t[k]) for k in BAD + ("error",) if t.get(k)]
        left.add(t.get("unrenamed", 0))
    if left != {ack - ren}:
        why.append("unrenamed %s, acknowledged and never renamed %d" % (sorted(left), ack - ren))
    if not errors:
        why.append("no names error counted")
    print("ONLY_ESTALE %s %s nodes=%d names_errors=%d printed=%d(all errno 116: %s) acked=%d renamed=%d left=%s%s" % (
        "no" if why else "yes", run, len(ledgers), errors, printed,
        "no" if any("PROBLEM" in w for w in why) else "yes", ack, ren, sorted(left),
        " -- " + "; ".join(why[:6]) if why else ""))
    return not why


if __name__ == "__main__":
    if len(sys.argv) < 2:
        sys.exit(__doc__)
    sys.exit(0 if all([check(r.rstrip("/")) for r in sys.argv[1:]]) else 1)
