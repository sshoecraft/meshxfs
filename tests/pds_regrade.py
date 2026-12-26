#!/usr/bin/env python3
"""tests/pds_regrade.py <evidence dir> [...]: the survivors' stall AFTER THE SECOND DEATH for a
tests/prover_death_at_snapshot_lap.sh lap.

The lap's own stall_max is the longest gap between completed operations that overlaps the window
from B's destroy to the end of the watch, counted whole.  That window holds B's death detection and
the 12 s the lap's rman_inject=4 holds A at SNAPSHOTTING on purpose, so every lap carries at least
that much by construction.  The defect's bar is about the survivors after the second death
(D-4TCP-TWO-DEATHS-BACK-TO-BACK-MANIFEST-NEVER-SEALS-SURVIVORS-STALL-OVER-120S: 'stalled more than
121 s after the second death'), so this prints, per survivor, the longest part of any gap that lies
after A's destroy: max(b - max(a, tA)) over consecutive completions a < b with b >= tA, plus the
open gap to the end of the log when the last completion is before the end.

tA is the host time of the lap's 'DESTROY A=' summary line (second resolution, so the figure is
good to about a second), moved onto each node's clock with its measured offset (clock_<node>:
'<node ms - host ms> <rtt>').  The end is the lap's verdict line (its 'PDS ... verdict=' summary
line, or the ABORT/INCONCLUSIVE one); the load runs until the lap stops it about 10 s before that.
A survivor with no completion after tA, or none in the last 20 s before the end, is printed OPEN>=
(it stalled and did not come back inside the lap), never as a finite stall.
"""
import datetime
import glob
import gzip
import os
import re
import sys


def host_ms(line, day):
    m = re.match(r"\[(\d\d):(\d\d):(\d\d)\]", line)
    if not m:
        return None
    t = datetime.datetime.strptime(day + " %s:%s:%s" % m.groups(), "%Y%m%d %H:%M:%S")
    return int(t.replace(tzinfo=datetime.timezone.utc).timestamp() * 1000)


def open_text(path):
    """path, or its .gz once tests/lap_queue.sh (LAPQ_COMPRESS_AT_DONE) or tools/compress_evidence.py replaced it"""
    if not os.path.exists(path) and os.path.exists(path + ".gz"):
        return gzip.open(path + ".gz", "rt", errors="replace")
    return open(path, errors="replace")


def ends_of(opslog):
    ends = []
    with open_text(opslog) as f:
        for line in f:
            p = line.replace("\x00", "").split()
            if len(p) >= 4 and p[0].isdigit() and p[1].isdigit() and p[3] == "ok":
                ends.append(int(p[1]))
    return sorted(ends)


OPEN_TAIL_MS = 20000


def after(ends, ta, te):
    """(longest part after ta, open).  te is the verdict line on the node's clock.  The load runs
    until the lap stops it, about 10 s before the verdict, so a survivor that resumed has
    completions up to then.  OPEN: no completion at all from ta to te, or none in the last
    OPEN_TAIL_MS before te (it stalled and never came back inside the lap); the figure is then a
    lower bound, never a finite stall.  A completion after te (read-back, cleanup) is ignored."""
    ends = [t for t in ends if t <= te]
    worst = 0
    for a, b in zip(ends, ends[1:]):
        if b >= ta:
            worst = max(worst, b - max(a, ta))
    last = ends[-1] if ends else None
    open_gap = last is None or last < ta or last < te - OPEN_TAIL_MS
    if open_gap:
        worst = max(worst, te - max(last if last is not None else ta, ta))
    return worst, open_gap


def one(d):
    summ = os.path.join(d, "summary.txt")
    day = os.path.basename(d.rstrip("/"))[:8]
    ta = te = None
    left = []
    with open(summ, errors="replace") as f:
        for line in f:
            if " DESTROY A=" in line:
                ta = host_ms(line, day)
                m = re.search(r"left=\[([^\]]*)\]", line)
                left = m.group(1).split() if m else []
            elif "verdict=" in line and line.split("] ", 1)[-1].startswith("PDS "):
                te = host_ms(line, day)
    if ta is None or te is None or not left:
        print("PDS_REGRADE %s ABORT no DESTROY A / verdict line / survivors in %s" % (d, summ))
        return
    out = []
    worst, anyopen = 0, False
    for n in left:
        with open(os.path.join(d, "clock_" + n)) as f:
            off = int(f.read().split()[0])
        w, op = after(ends_of(os.path.join(d, "load_" + n, "ops.log")), ta + off, te + off)
        worst = max(worst, w)
        anyopen = anyopen or op
        out.append("%s:%s%dms" % (n, "OPEN>=" if op else "", w))
    print("PDS_REGRADE %s stall_after_second_death=[%s] max=%s window_s=%d" %
          (os.path.basename(d.rstrip("/")), " ".join(out),
           ("OPEN>=%d (never completed inside the watch)" % worst) if anyopen else str(worst),
           (te - ta) // 1000))


if len(sys.argv) == 5 and sys.argv[1] == "--ops":
    # the lap's own call: --ops <ops.log> <tA node ms> <end node ms>, the end being when the lap
    # stopped the loads
    w, op = after(ends_of(sys.argv[2]), int(sys.argv[3]), int(sys.argv[4]))
    print("AFTER max_ms=%d open=%d" % (w, 1 if op else 0))
    sys.exit(0)
for arg in sys.argv[1:]:
    for d in sorted(glob.glob(arg)):
        one(d)
