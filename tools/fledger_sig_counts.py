#!/usr/bin/env python3
"""Count the kernel-log signatures a fenced-ledger lap is graded on, per node.

Usage: tools/fledger_sig_counts.py [--all] [--sig NAME=TEXT[&TEXT...]] <evidence-dir>...

Each <evidence-dir> is one lap's directory (/mxfs/evidence/<stamp>_fledger_<label>).
For every node, the followed kernel log test<N>_kmsg.txt is read once (or, for
older laps that kept no followed log, test<N>_kmsg_full.gz), and each line is
counted for every signature whose text it contains.  A signature named with
several texts joined by '&' counts a line only when it contains all of them.
Only non-zero counts are printed unless --all is given; a TOTAL line sums the
nodes.  The first line of the lap's verdict.txt is printed when it exists.

The default set covers the parts of
D-8NETMESH-RECOVERY-BLOCKED-LEAVES-QUEUED-SURVIVOR-ACQUIRES-PARKED-FOREVER
(a: queued waits re-decided; b: blocked-only creates fail EIO; c: the seal
barrier passing a blocked member), the inode allocator's blocked-AG skip, the
blocked verdict itself, deaths and shutdowns, and the hand-off of pages to a
member that is not live (D-HANDOFF-PREPARES-PAGES-TO-A-RECOVERY-BLOCKED-MEMBER-
REQUESTS-PARK-FOREVER).  A count is a count of printed lines: a ratelimited or
capped probe under-reports, so read the probe's own n=/total= field when the
number matters.
"""
import argparse
import glob
import os
import subprocess
import sys

DEFAULT_SIGS = [
    # part a: a queued re-send decided again
    ("a:REDECIDE", [b"P958-ACQ-RETX-REDECIDE"]),
    # part b: creates whose only candidates are blocked
    ("b:SWEEP-RETRY", [b"P-DIALLOC-SWEEP-RETRY"]),
    ("b:RBLK-EIO", [b"P-DIALLOC-RBLK-EIO"]),
    # the inode allocator passing a blocked AG over, and its control's refusal
    ("SKIP-AG", [b"P-DIALLOC-RBLK-SKIP-AG"]),
    ("AGLOCK-112", [b"P-DIALLOC-TRYAG-ERR", b"step=ag-lock", b"err=-112"]),
    # part c: the seal barrier and the second victim's recovery
    ("c:SEAL-FAIL", [b"P-TAUTH-SEAL-BARRIER-FAIL"]),
    ("c:SEAL-SKIP", [b"P-TAUTH-SEAL-BARRIER-SKIP-BLOCKED"]),
    ("P163-COMPLETE", [b"P163-RECOVERY-COMPLETE"]),
    ("P163-RECOVERED", [b"P163-RECOVERED"]),
    # the blocked verdict
    ("V:BLOCKED", [b"P238-FENCE-BLOCKED slot="]),
    ("V:IMPORTED", [b"P238-FENCE-BLOCKED-IMPORTED"]),
    ("V:ADOPTED", [b"P238-FENCE-BLOCKED-ADOPTED"]),
    # deaths and shutdowns
    ("HB-EXPIRED", [b"heartbeat expired"]),
    ("SHUTDOWN", [b"Shutting down filesystem"]),
    ("WITHDRAW", [b"P-WITHDRAW "]),
    ("SELF-FENCE", [b"P131-SELF-FENCE"]),
    ("BUG", [b"BUG:"]),
    ("OOPS", [b"Oops"]),
    ("HUNG", [b"blocked for more than"]),
    # waits and fail-fast answers
    ("QUAR-PARK", [b"P240-QUAR-PARK"]),
    ("RBLK-EIO-ABORT", [b"P240-RBLK-EIO-ABORT"]),
    ("LADDER-END", [b"P-ACQ-LADDER-END"]),
    ("COVERS-DEAD-MASTER", [b"P-RBLK-COVERS-DEAD-MASTER"]),
    # hand-off to a member that is not live
    ("H:REMASTER-PARKED", [b"P-TAUTH-REMASTER-PARKED"]),
    ("H:TAKE-BACK-PARKED", [b"P-TAUTH-TAKE-BACK-PARKED"]),
    ("H:SKIP-DEAD-TARGET", [b"P-HANDOFF-SKIP-DEAD-TARGET"]),
    ("H:TAKEOVER-SKIP-DEAD", [b"P-TAKEOVER-SKIP-DEAD-OWNER"]),
    ("H:DENY-HANDED-OFF", [b"P-RBLK-DENY-DEAD-AUTHORITY", b"via=handed-off"]),
]


def node_logs(lapdir):
    """(node, path) for each node's kernel log, followed log preferred."""
    found = {}
    for path in glob.glob(os.path.join(lapdir, "test*_kmsg.txt")):
        found[os.path.basename(path)[: -len("_kmsg.txt")]] = path
    for path in glob.glob(os.path.join(lapdir, "test*_kmsg_full.gz")):
        node = os.path.basename(path)[: -len("_kmsg_full.gz")]
        found.setdefault(node, path)

    def order(node):
        digits = "".join(ch for ch in node if ch.isdigit())
        return int(digits) if digits else 0

    return [(node, found[node]) for node in sorted(found, key=order)]


FLOOD_RE = "FLEDGER-KMSG-FLOOD sig=[A-Za-z0-9-]+ kept=[0-9]+ dropped=[0-9]+"


def ere_escape(text):
    return "".join("\\" + chr(b) if chr(b) in ".[]()*+?{}|^$\\" else chr(b)
                   for b in text)


def count_file(path, sigs):
    """One grep pass over the file; each match is classified by its signature.

    A flooded log runs to hundreds of megabytes, so the file is never read
    line by line here: grep -o prints only the matching text, a literal
    signature's match IS its text, and a multi-text signature's match starts
    with its first text (the texts appear in that order in the line)."""
    counts = [0] * len(sigs)
    literal = {}
    multi = []
    # the lap keeps the first lines of a flooding signature and counts the rest into one
    # 'FLEDGER-KMSG-FLOOD sig=<text> kept=<n> dropped=<n>' line (tests/fenced_ledger_rig_lap.sh
    # KAWK): the dropped lines are added back to that signature's count
    alts = [FLOOD_RE]
    for i, (name, texts) in enumerate(sigs):
        alts.append(".*".join(ere_escape(t) for t in texts))
        if len(texts) == 1:
            literal[texts[0]] = i
        else:
            multi.append((texts[0], i))
    env = dict(os.environ, LC_ALL="C")
    if path.endswith(".gz"):
        zcat = subprocess.Popen(["zcat", path], stdout=subprocess.PIPE)
        grep = subprocess.Popen(["grep", "-aoE", "|".join(alts)], stdin=zcat.stdout,
                                stdout=subprocess.PIPE, env=env)
        zcat.stdout.close()
    else:
        zcat = None
        grep = subprocess.Popen(["grep", "-aoE", "|".join(alts), path],
                                stdout=subprocess.PIPE, env=env)
    for m in grep.stdout:
        m = m.rstrip(b"\n")
        if m.startswith(b"FLEDGER-KMSG-FLOOD "):
            fields = dict(f.split(b"=", 1) for f in m.split()[1:] if b"=" in f)
            j = literal.get(fields.get(b"sig", b""))
            if j is not None:
                counts[j] += int(fields.get(b"dropped", b"0"))
            continue
        i = literal.get(m)
        if i is None:
            for first, j in multi:
                if m.startswith(first):
                    i = j
                    break
        if i is not None:
            counts[i] += 1
    grep.wait()
    if zcat:
        zcat.wait()
    if grep.returncode > 1:
        print("  grep failed rc=%d on %s" % (grep.returncode, path), file=sys.stderr)
    return counts, os.path.getsize(path)


def fmt(sigs, counts, show_all):
    parts = []
    for sig, c in zip(sigs, counts):
        if c or show_all:
            parts.append("%s=%d" % (sig[0], c))
    return " ".join(parts) if parts else "(none)"


def main():
    ap = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    ap.add_argument("--all", action="store_true", help="print zero counts too")
    ap.add_argument("--sig", action="append", default=[],
                    help="extra signature NAME=TEXT[&TEXT...]")
    ap.add_argument("dirs", nargs="+")
    args = ap.parse_args()

    sigs = list(DEFAULT_SIGS)
    for spec in args.sig:
        if "=" not in spec:
            sys.exit("--sig wants NAME=TEXT[&TEXT...], got %r" % spec)
        name, text = spec.split("=", 1)
        sigs.append((name, [t.encode() for t in text.split("&") if t]))

    for lapdir in args.dirs:
        lapdir = lapdir.rstrip("/")
        label = os.path.basename(lapdir)
        if "_fledger_" in label:
            label = label.split("_fledger_", 1)[1]
        print("=== %s  (%s)" % (label, lapdir))
        verdict = os.path.join(lapdir, "verdict.txt")
        if os.path.isfile(verdict):
            with open(verdict, "rb") as fh:
                first = fh.readline().decode("utf-8", "replace").rstrip()
            print("  verdict: %s" % first[:220])
        logs = node_logs(lapdir)
        if not logs:
            print("  NO KERNEL LOGS")
            continue
        total = [0] * len(sigs)
        for node, path in logs:
            counts, size = count_file(path, sigs)
            total = [t + c for t, c in zip(total, counts)]
            print("  %-7s %6.1fMB %s" % (node, size / 1e6, fmt(sigs, counts, args.all)))
        print("  TOTAL   %s" % fmt(sigs, total, args.all))


if __name__ == "__main__":
    main()
