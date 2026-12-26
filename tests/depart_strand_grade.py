#!/usr/bin/env python3
"""depart_strand_grade.py -- why a staying master refused departing members'
releases in a whole-cluster unmount lap: where each refused page stood on the
authority ledger at the refusal.

WHY.  D-16NETMESH-WHOLE-CLUSTER-UNMOUNT-LEAVES-VOLUME-REFUSED: a departure goes
unclean when its release barrier ends with releases a staying master keeps
refusing (P-RREL-DEPART-REFUSED why=prepare-refused, P-RREL-DEPART-WANTED).
Counts of refusals do not say why the page was not ready.  This replays every
node's P-TAUTH-PREPARED / P-TAUTH-ACTIVATE lines and classifies each refusal by
the page's last transition before it:

  self-prepared   the refusing master is itself the page's authority and had
                  prepared it to another member (dl_take_back_departing)
  to-me           prepared to the refusing master, which has not taken it
  other-prepared  prepared by another authority to a third member
  other-active    ACTIVE at another member
  unseen          no transition of the page in the logs

A refusal shorter than --min seconds after that transition is an ordinary
hand-off in flight and is counted as "fresh" instead.

Usage: tests/depart_strand_grade.py [--min S] <run_chk_clean dir> [...]
Reads only the row's own unmount: the last burst of departure announcements
(P-DEPART-ROUTE-ANNOUNCE) after the run directory's start stamp, no two of them
further apart than EPISODE_GAP_S.  The kernlogs are followed kmsg and carry
earlier rows and laps, and on a whole board the directory is stamped at the
board's start, an hour before the row runs.  Kernel-log stamps have 1 s
resolution, so ages are whole seconds.
"""
import collections
import datetime
import glob
import gzip
import os
import re
import sys

STAMP = re.compile(r"\[\w{3} (\w{3}) +(\d+) (\d\d:\d\d:\d\d) (\d{4})\]")
PREP = re.compile(r"P-TAUTH-PREPARED page=(\d+) seq=(\d+) .*?auth=(\d+)/\d+ target=(\d+)/")
ACT = re.compile(r"P-TAUTH-ACTIVATE page=(\d+) seq=(\d+) .*?auth=(\d+)/")
REF = re.compile(r"P-RREL-DEPART-REFUSED sender=(\d+) .*?page=(\d+) .*?why=prepare-refused "
                 r"prc=-\d+ routed_master=(\d+)")
WANT = re.compile(r"P-RREL-DEPART-WANTED page=(\d+) sender=(\d+)")
LOCAL = re.compile(r"P-DEPART-ROUTE-ANNOUNCE node=(\d+)/")
UNCLEAN = "P-DEPART-UNCLEAN-UNACKED"
EPISODE_GAP_S = 120     # a whole-cluster unmount's announcements come closer than this


def stamp_of(line):
    s = STAMP.match(line)
    if not s:
        return None
    return datetime.datetime.strptime(" ".join(s.groups()), "%b %d %H:%M:%S %Y")


def unmount_window(files, t0):
    """The last burst of departure announcements at or after t0."""
    seen = []
    for path in files:
        with gzip.open(path, "rt", encoding="latin-1") as f:
            for line in f:
                if "P-DEPART-ROUTE-ANNOUNCE" in line:
                    t = stamp_of(line)
                    if t and t >= t0:
                        seen.append(t)
    if not seen:
        return None
    seen.sort()
    start = seen[-1]
    for t in reversed(seen):
        if (start - t).total_seconds() > EPISODE_GAP_S:
            break
        start = t
    return (start - datetime.timedelta(seconds=5),
            seen[-1] + datetime.timedelta(seconds=EPISODE_GAP_S))


def grade(run, min_s):
    m = re.match(r"run_chk_clean_(\d{8}T\d{6}Z)", os.path.basename(run.rstrip("/")))
    if not m:
        print("%s: not a run_chk_clean directory" % run)
        return
    t0 = datetime.datetime.strptime(m.group(1), "%Y%m%dT%H%M%SZ")
    trans = collections.defaultdict(list)   # page -> (seq, t, state, auth, target)
    refusals = []                           # (t, host, me, page)
    unclean = 0
    files = sorted(glob.glob(os.path.join(run, "kernlog_*.gz")))
    window = unmount_window(files, t0)
    if not window:
        print("%s: no departure announcement in its %d kernlogs: nothing to grade" %
              (os.path.basename(run.rstrip("/")), len(files)))
        return
    t0, t1 = window
    for path in files:
        host = os.path.basename(path)[len("kernlog_"):-3]
        me = 0
        mine = []
        with gzip.open(path, "rt", encoding="latin-1") as f:
            for line in f:
                if "P-" not in line:
                    continue
                t = stamp_of(line)
                if not t or t < t0 or t > t1:
                    continue
                if UNCLEAN in line:
                    unclean += 1
                    continue
                g = PREP.search(line)
                if g:
                    p, q, a, tg = map(int, g.groups())
                    trans[p].append((q, t, "PREPARED", a, tg))
                    continue
                g = ACT.search(line)
                if g:
                    p, q, a = map(int, g.groups())
                    trans[p].append((q, t, "ACTIVE", a, 0))
                    continue
                g = REF.search(line)
                if g:
                    mine.append((t, int(g.group(2)), int(g.group(3))))
                    continue
                g = WANT.search(line)
                if g:
                    mine.append((t, int(g.group(1)), 0))
                    continue
                g = LOCAL.search(line)
                if g and not me:
                    me = int(g.group(1))
        for t, p, routed in mine:
            refusals.append((t, host, me or routed, p))
    cls = collections.Counter()
    ages = collections.defaultdict(int)
    pages = collections.defaultdict(set)
    for t, host, me, p in refusals:
        prior = [x for x in trans.get(p, ()) if x[1] <= t]
        if not prior:
            cls["unseen"] += 1
            continue
        q, tt, state, auth, target = max(prior)
        age = int((t - tt).total_seconds())
        if age < min_s:
            cls["fresh"] += 1
            continue
        if state == "ACTIVE":
            k = "active-here" if auth == me else "other-active"
        elif target == me:
            k = "to-me"
        elif auth == me:
            k = "self-prepared"
        else:
            k = "other-prepared"
        cls[k] += 1
        ages[k] = max(ages[k], age)
        pages[k].add(p)
    print("%s nodes=%d window=%s..%s unclean=%d refusals=%d" %
          (os.path.basename(run.rstrip("/")), len(files), t0.strftime("%H:%M:%S"),
           t1.strftime("%H:%M:%S"), unclean, len(refusals)))
    for k, n in cls.most_common():
        extra = "" if k in ("fresh", "unseen") else \
            " pages=%d max_age_s=%d e.g. %s" % (len(pages[k]), ages[k],
                                              ",".join(map(str, sorted(pages[k])[:6])))
        print("  %-15s %5d%s" % (k, n, extra))


def main():
    args = sys.argv[1:]
    min_s = 2
    if args[:1] == ["--min"]:
        min_s = int(args[1])
        args = args[2:]
    if not args:
        print(__doc__)
        return 2
    for run in args:
        grade(run, min_s)
    return 0


if __name__ == "__main__":
    sys.exit(main())
