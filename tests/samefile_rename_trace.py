#!/usr/bin/env python3
"""samefile_rename_trace.py <evidence dir of samefile_rename_lap.sh> <arm> [count] [events]

Takes the arm's slowest renames (each node's SLOWEST or STALL line) apart into their waits for the
two shared directories' locks, from the lap's own kernel lines (kmsg_<n>.txt, debug lines on):

  OP     node, seconds, when it began on that node's kernel clock
  TRIP   one acquisition of a directory's lock by that node: directory (A the parent, B its sub),
         mode, seconds from the end of the one before to its grant, one-second tries that ran out
         meanwhile, and what the lock's master saw of it: the wait's highest age there, upgrades it
         refused (each sends the node back to the end of the queue), entries it dropped and queued anew
  GAP    the time after the last grant, to the end of the rename

With "events" every line of the node and of the master that names it is printed in time order.
Clocks: a node's kernel clock is tied to UTC by its lines that carry realns= (or by start_mono=).
"""
import glob
import re
import sys
import calendar
import time

D, ARM = sys.argv[1], sys.argv[2]
COUNT = int(sys.argv[3]) if len(sys.argv) > 3 else 3
EVENTS = len(sys.argv) > 4

ino = {}
for l in open("%s/a%s.ino.txt" % (D, ARM), errors="replace"):
    m = re.match(r"INO \S+ (\d+) (\S+)", l)
    if m:
        ino[m.group(1)] = "B" if m.group(2).rstrip("/").endswith("/sub") else "A"
KEEP = re.compile(r" ino=(%s)\b" % "|".join(ino))
STAMP = re.compile(r"^\[\s*([0-9.]+)\] ?(.*)")

lines, off, ident = {}, {}, {}
for f in glob.glob(D + "/kmsg_*.txt"):
    n = int(re.search(r"kmsg_(\d+)", f).group(1))
    rows, diffs = [], []
    for l in open(f, errors="replace"):
        m = STAMP.match(l)
        if not m:
            continue
        t, x = float(m.group(1)), m.group(2)
        r = re.search(r"\brealns=(\d{19})\b", x)
        if r:
            diffs.append(int(r.group(1)) / 1e9 - t)
        if n not in ident:
            w = re.search(r"P-LKTIMEOUT-REMOTE .* we=(\d+)", x)
            if w:
                ident[n] = w.group(1)
        if KEEP.search(x) or "removed stale" in x:
            rows.append((t, x))
    lines[n] = rows
    off[n] = sorted(diffs)[len(diffs) // 2] if diffs else None

ops = []
for f in glob.glob("%s/a%s.load_*.txt" % (D, ARM)):
    n = int(re.search(r"load_(\d+)", f).group(1))
    for l in open(f, errors="replace"):
        m = re.match(r"(?:SLOWEST|STALL) INTEG_SAMEFILE_MUTATOR rename .*? took ([0-9.]+) s .*start_utc=(\S+?)\.(\d+)Z(?:.*start_mono=([0-9.]+))?", l)
        if not m:
            continue
        utc = calendar.timegm(time.strptime(m.group(2), "%Y-%m-%dT%H:%M:%S")) + int(m.group(3)) / 1000.0
        t0 = utc - off[n] if off.get(n) else float(m.group(4) or 0)
        ops.append((float(m.group(1)), n, t0, utc))
seen, todo = set(), []
for o in sorted(ops, reverse=True):
    if (o[1], round(o[2])) not in seen:
        seen.add((o[1], round(o[2])))
        todo.append(o)

for took, n, t0, utc in todo[:COUNT]:
    me = ident.get(n, "?")
    print("OP node=%d id=%s took=%.3f start=%.3f" % (n, me, took, t0))
    ev = [(t - t0, "own", x) for t, x in lines[n] if t0 - 0.01 <= t <= t0 + took + 0.01]
    for k, rows in lines.items():
        if k == n or not off.get(k) or not off.get(n):
            continue
        for t, x in rows:
            tt = t + off[k] - off[n]
            if t0 - 0.5 <= tt <= t0 + took + 0.5 and re.search(r"(from=|sender=|target=|for node )%s\b" % me, x):
                ev.append((tt - t0, "master", x))
    ev.sort(key=lambda e: e[0])
    last, tries, age, deny, drop = 0.0, 0, 0, 0, 0
    for t, who, x in ev:
        i = KEEP.search(x)
        d = ino[i.group(1)] if i else "-"
        if EVENTS:
            print("  %8.3f %-6s %s %s" % (t, who, d, x[:230]))
        if who == "own" and "P36-RETRY " in x:
            tries += 1
        elif who == "master" and "P958-ACQ-RETX " in x:
            age = max(age, int(re.search(r"wait_age_ms=(\d+)", x).group(1)))
        elif who == "master" and "P-CONVBLK-DENY" in x:
            deny += 1
        elif who == "master" and "removed stale" in x:
            drop += 1
        elif who == "own" and "P74-GRANT " in x:
            m = re.search(r"mode=(\w+) status=(\d+) .*matched=(\d) have_mirror=(\d)", x)
            print("  TRIP %s %-2s wait=%.3f at=%.3f tries=%d age_ms=%d denied=%d dropped=%d status=%s matched=%s" % (
                d, m.group(1), t - last, t, tries, age, deny, drop, m.group(2), m.group(3)))
            last, tries, age, deny, drop = t, 0, 0, 0, 0
    print("  GAP  %.3f after the last grant; tries=%d denied=%d dropped=%d" % (took - last, tries, deny, drop))
