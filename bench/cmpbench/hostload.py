#!/usr/bin/env python3
"""hostload.py -- was clyde quiet while a benchmark row's runs were measured?

  bench/cmpbench/hostload.py <row directory>...             each run of the row: QUIET or LOADED
  bench/cmpbench/hostload.py --minutes <row directory>...   the minutes behind each verdict too

A row takes clyde for itself, but the check at its start (clyde_quiet, harness/row.sh) sees only
VMs and iSCSI initiators.  A program started on clyde itself shares the CPUs under the guests and
the storage threads all the same.  XFS's row of 2026-12-25 is the example: in the minutes when
other programs kept 46-73 % of clyde's CPUs busy its random reads fell from 57,729 to 26,465 IOPS
and its untar, rm, find and ls took 54-79 % longer, while every number it took in the quiet
minutes of the same row repeated 2026-11-02 within the test's noise.

Reads sysstat's one-minute records (/var/log/sysstat/saDD) for every minute that a run's window
(its format's end, mkfs.log, to its workload's end, host.txt) overlaps.  "outside" is the mean busy share of the CPUs
the row pinned nothing to (pin.log): the bench leaves those nearly idle, so what is there is
somebody else's.  A run with a minute over the limit is LOADED: its number is clyde's load and the
filesystem's together, and the run is to be made again.  The verdict never looks at the result.

Exit: 0 every run QUIET, 1 a run is LOADED, 2 a window has no record (sysstat off, or too recent).
"""
import argparse
import datetime
import glob
import os
import re
import subprocess
import sys
import time

SA = "/var/log/sysstat/sa%02d"
LIMIT = 20.0        # percent of the CPUs outside the row's pins, in any one minute
OVERLAP_S = 5       # a minute that a run touches for less than this is not the run's


def pinned_cpus(row):
    """The CPUs pin.sh gave this row's guests and storage threads, from its pin.log."""
    cpus = set()
    with open(os.path.join(row, "pin.log"), errors="replace") as f:
        for line in f:
            if not line.startswith("PIN_APPLIED"):
                continue
            for value in re.findall(r"=(\d[\d,-]*)", line):
                for part in value.split(","):
                    first, dash, last = part.partition("-")
                    cpus.update(range(int(first), int(last if dash else first) + 1))
    return cpus


def records(start, end):
    """[(minute's start, its end, {cpu: busy %})] for the minutes from start to end."""
    minutes = {}
    day = datetime.date.fromtimestamp(start)
    while day <= datetime.date.fromtimestamp(end + 60):
        path = SA % day.day
        if os.path.exists(path):
            text = subprocess.run(["sadf", "-d", "-U", path, "--", "-P", "ALL"], capture_output=True,
                                  text=True, env=dict(os.environ, LC_ALL="C")).stdout
            for line in text.splitlines():
                field = line.split(";")
                if line.startswith("#") or len(field) < 10:
                    continue
                try:
                    length, stamp, cpu = int(field[1]), int(field[2]), int(field[3])
                    busy = sum(float(field[i]) for i in (4, 5, 6, 8))   # user nice system steal
                except ValueError:                                      # a restart record
                    continue
                if cpu >= 0 and stamp > start and stamp - length < end:
                    minutes.setdefault((stamp - length, stamp), {})[cpu] = busy
        day += datetime.timedelta(days=1)
    return [(k[0], k[1], minutes[k]) for k in sorted(minutes)]


def clock(stamp):
    return time.strftime("%H:%M:%S", time.localtime(stamp))


def runs_of(row):
    """[(window's start, its end, "<workload>/r<k>")] of a row's finished runs, in time order."""
    runs = []
    # host.txt gets its "post" lines as the workload ends; workload.log does not mark that (the fio
    # workloads write it as they start, and their numbers to the JSON files)
    for after in glob.glob(os.path.join(row, "*", "r*", "host.txt")):
        out = os.path.dirname(after)
        begin = os.path.join(out, "mkfs.log")
        with open(after, errors="replace") as f:
            ended = re.search(r"^HOSTMEM post ", f.read(), re.M)
        if ended and os.path.exists(begin):
            runs.append((os.path.getmtime(begin), os.path.getmtime(after), os.path.relpath(out, row)))
    return sorted(runs)


def verdicts(row, limit=LIMIT):
    """One dict a finished run of the row: run, start, end, verdict (QUIET, LOADED, NO_RECORD, or
    NO_PINS where pin.log names no CPUs), peak (the busiest minute's outside load), minutes
    [(its end, outside, pinned)]."""
    pinned = pinned_cpus(row)
    out = []
    for start, end, name in runs_of(row):
        minutes, covered = [], start
        for first, last, busy in records(start, end) if pinned else ():
            if min(end, last) - max(start, first) < OVERLAP_S:
                continue
            covered = max(covered, last)
            outside = [v for c, v in busy.items() if c not in pinned]
            inside = [v for c, v in busy.items() if c in pinned]
            minutes.append((last, sum(outside) / len(outside), sum(inside) / len(inside)))
        peak = max((m[1] for m in minutes), default=0.0)
        if not pinned:
            verdict = "NO_PINS"
        elif not minutes or covered < end - OVERLAP_S:
            verdict = "NO_RECORD"
        else:
            verdict = "LOADED" if peak > limit else "QUIET"
        out.append(dict(run=name, start=start, end=end, verdict=verdict, peak=peak, minutes=minutes))
    return out


def judge(row, limit, show):
    """One line a run of this row; returns the worst exit code."""
    worst = 0
    for v in verdicts(row, limit):
        worst = max(worst, {"QUIET": 0, "LOADED": 1}.get(v["verdict"], 2))
        over = ["%s=%.0f" % (clock(m[0])[:5], m[1]) for m in v["minutes"] if m[1] > limit]
        print("HOSTLOAD %-9s %-22s %s..%s minutes=%d outside_max=%.1f%s" % (
            v["verdict"], v["run"], clock(v["start"]), clock(v["end"]), len(v["minutes"]), v["peak"],
            " over_%g%%: %s" % (limit, " ".join(over)) if over else ""))
        for m in v["minutes"] if show else ():
            print("    %s outside=%5.1f pinned=%5.1f" % (clock(m[0]), m[1], m[2]))
    return worst


def main():
    ap = argparse.ArgumentParser(description="was clyde quiet while a benchmark row's runs were measured?")
    ap.add_argument("row", nargs="+", help="a row's directory: .../results/<track>/<row>/<N>n/<stamp>")
    ap.add_argument("--limit", type=float, default=LIMIT, help="percent (default %(default)s)")
    ap.add_argument("--minutes", action="store_true", help="print every minute's load")
    a = ap.parse_args()
    worst = 0
    for row in a.row:
        row = row.rstrip("/")
        if len(a.row) > 1:
            print("== %s" % row)
        worst = max(worst, judge(row, a.limit, a.minutes))
    return worst


if __name__ == "__main__":
    sys.exit(main())
