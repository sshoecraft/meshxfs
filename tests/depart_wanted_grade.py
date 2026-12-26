#!/usr/bin/env python3
"""depart_wanted_grade.py -- grade 8-node whole-cluster unmount laps on how long
staying page owners refused departing members' releases as WANTED (hand-off
pending), per A/B arm.

WHY.  D-8NETMESH-WHOLE-CLUSTER-UNMOUNT-UNACKED-DEPARTURES-DIRTY-79S: a departure
goes unclean when its release barrier ends on its silence bound while a peer
still stays, and the releases it gave up on were refused by a staying owner
whose page hand-off had not arrived.  In 23 instrumented laps every stalled
barrier ended after all peers had announced, so stalled barriers per lap
measure the harmless no-survivor tail; the refusals at owners that had not yet
announced are what the failure needs.  This grades those.

Per lap (one chk_clean run dir): arm, chk_clean verdict, P-RREL-DEPART-WANTED
lines in all and before the printing node's own P-DEPART-ROUTE-ANNOUNCE, the
largest refused_ms among the latter and how many of
them were 2 s or longer (long_pre), pages handed by early and final hand-off
passes (P-TAUTH-DEPART pass=early|final handed=), stalled post barriers, how
many of those were saved by no-survivor, and P-DEPART-UNCLEAN lines.  Then the
per-arm means.

Usage: tests/depart_wanted_grade.py <label> [<label> ...]
  <label>  a lap queue label: reads /mxfs/evidence/lapq_<label>_<n>.console
Arms: lap n is F (defaults) when ((n+1)//2) % 2 == 1, else C (the control),
the F C F C interleave the queues are written in (two lines per lap).
"""
import glob
import gzip
import os
import re
import sys

EVID = "/mxfs/evidence"
RUN_RE = re.compile(r"/mxfs/evidence/run_chk_clean_\S*")
VERDICT_RE = re.compile(r"^\s+(PASS|FAIL)\s+chk_clean", re.M)
REFUSED_RE = re.compile(r"refused_ms=(\d+)")
HANDED_RE = re.compile(r"pass=(early|final) handed=(\d+)")
STALL_RE = re.compile(r"P-RELALL-ACK-BARRIER .*phase=post .*stall=(\d)")


def lap_number(path):
    return int(os.path.basename(path).rsplit("_", 1)[1].split(".")[0])


def grade_node(path, key):
    with gzip.open(path, "rt", errors="replace") as fh:
        lines = fh.read().split("\n")
    start = 0
    for i, l in enumerate(lines):
        if key in l:
            start = i + 1
            break
    r = dict(wanted=0, wanted_pre=0, long_pre=0, refused_max_pre=0, early=0, final=0,
             stalled=0, nosurv=0, unclean=0)
    announced = False
    for l in lines[start:]:
        if "P-DEPART-ROUTE-ANNOUNCE node=" in l:
            announced = True
        elif "P-RREL-DEPART-WANTED " in l:
            r["wanted"] += 1
            if not announced:
                r["wanted_pre"] += 1
                m = REFUSED_RE.search(l)
                if m:
                    r["refused_max_pre"] = max(r["refused_max_pre"], int(m.group(1)))
                    # the line repeats only every 2 s per page, so a
                    # refused_ms >= 2000 is a page refused at least that long
                    if int(m.group(1)) >= 2000:
                        r["long_pre"] += 1
        elif "P-TAUTH-DEPART node=" in l:
            m = HANDED_RE.search(l)
            if m:
                r[m.group(1)] += int(m.group(2))
        elif "P-RELALL-ACK-BARRIER " in l:
            m = STALL_RE.search(l)
            if m and m.group(1) == "1":
                r["stalled"] += 1
        elif "P-DEPART-UNACKED-NO-SURVIVOR" in l:
            r["nosurv"] += 1
        elif "P-DEPART-UNCLEAN" in l:
            r["unclean"] += 1
    return r


def main(labels):
    arms = {}
    for label in labels:
        consoles = sorted(glob.glob("%s/lapq_%s_*.console" % (EVID, label)), key=lap_number)
        for c in consoles:
            text = open(c, errors="replace").read()
            m = RUN_RE.search(text)
            if not m:
                continue
            run = m.group(0)
            n = lap_number(c)
            arm = "F" if ((n + 1) // 2) % 2 == 1 else "C"
            v = VERDICT_RE.search(text)
            verdict = v.group(1) if v else "none"
            key = "mxfs-rowmark " + re.search(r"(\d{8}T\d{6}Z)", os.path.basename(run)).group(1)
            tot = dict(wanted=0, wanted_pre=0, long_pre=0, refused_max_pre=0, early=0, final=0,
                       stalled=0, nosurv=0, unclean=0)
            nlogs = 0
            for f in sorted(glob.glob(run + "/kernlog_*.gz")):
                r = grade_node(f, key)
                nlogs += 1
                for k, val in r.items():
                    tot[k] = max(tot[k], val) if k == "refused_max_pre" else tot[k] + val
            print("%s lap=%d arm=%s verdict=%s nodes=%d wanted=%d wanted_pre=%d "
                  "long_pre=%d refused_max_pre_ms=%d handed_early=%d handed_final=%d stalled=%d "
                  "nosurvivor=%d unclean=%d run=%s"
                  % (label, n, arm, verdict, nlogs, tot["wanted"], tot["wanted_pre"],
                     tot["long_pre"], tot["refused_max_pre"], tot["early"], tot["final"], tot["stalled"],
                     tot["nosurv"], tot["unclean"], os.path.basename(run)))
            arms.setdefault(arm, []).append(tot | {"fail": verdict != "PASS"})
    for arm in sorted(arms):
        rs = arms[arm]
        k = len(rs)
        print("ARM %s laps=%d fails=%d mean_wanted_pre=%.1f mean_long_pre=%.1f mean_refused_max_pre_ms=%.0f "
              "mean_stalled=%.1f unclean_laps=%d handed_early=%d"
              % (arm, k, sum(r["fail"] for r in rs), sum(r["wanted_pre"] for r in rs) / k,
                 sum(r["long_pre"] for r in rs) / k,
                 sum(r["refused_max_pre"] for r in rs) / k, sum(r["stalled"] for r in rs) / k,
                 sum(1 for r in rs if r["unclean"]), sum(r["early"] for r in rs)))


if __name__ == "__main__":
    if len(sys.argv) < 2:
        print(__doc__, file=sys.stderr)
        sys.exit(2)
    main(sys.argv[1:])
