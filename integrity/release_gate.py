#!/usr/bin/env python3
"""release_gate.py — did the integrity suite pass on the build being released?

  integrity/release_gate.py [--version V] [--srcversion S]     (default: the tree's VERSION and mxfs.ko)
  integrity/release_gate.py --data                             only what the checkers counted (below)

A release ships only when every workload of the suite passed on it under both lock managers at
every node count the release claims (REQUIRED below; the counts are the release table's integrity
rows, data/release_table.json: a release that says it supports N nodes has to keep data intact at
N nodes).  tools/release_status.py asks grade() for those rows, so scripts/release.sh --publish
refuses without them.

Read from the raw results (harness/state.py INTEGRITY_STATE), never from RESULTS.md:
  - only runs whose nodes loaded this version AND this module srcversion count;
  - EVERY such run counts, not the newest: a workload that failed once and passed on a rerun has
    failed, unless an open defect record rated noblock names that run (track/row/Nn/stamp/workload);
  - a VOID run (the platform under it failed) measured nothing, and is neither a pass nor a failure;
  - nor is a failed run integrity/superseded.json names: its verdict came from a harness defect
    since fixed, and the entry says what showed that (a re-grade of its saved logs, a diagnostic
    rerun).  A harness defect never blocks a release, and a fixed one has no open record to name
    the run, so the entry is where that evidence lives;
  - integ-reflink is UNSUPPORTED on MeshXFS (no FICLONE) and is accepted as that and nothing else;
  - a workload with no counted pass is not run, and that is not a pass.
Prints one line per row and workload, then INTEGRITY_RELEASE PASS|FAIL; exit 0 only for PASS.

--data answers what the release text says of the suite, that no write a program was told is on disk
was lost, torn or out of date, which a NOBLOCK row neither shows nor denies.  It adds up what the
checkers counted (node/stampio.py: ok, and LOSS below) in every run the gate counts.  Exit 0 only when
each workload ran at each size, LOSS is all zero, and every failed run has counts to say so.
tools/release_text_check.py asks it.
"""
import argparse
import json
import os
import re
import subprocess
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
REPO = os.path.dirname(HERE)
sys.path.insert(0, HERE)
import report  # noqa: E402

TRACK = "v-sata"
TABLE = os.path.join(REPO, "data", "release_table.json")


def sizes():
    """[(row, nodes)] the release table's integrity rows ask for, in its order."""
    with open(TABLE) as f:
        rows = json.load(f)["rows"]
    return [(suite_row, int(r["nodes"])) for r in rows for suite_row in r.get("integrity", [])]
#: integrity/suite.sh SUITE_ALL_WL without integ-vmlife, which runs on the physical Proxmox pair only
REQUIRED = ("md-samename", "integrity", "devtree", "integ-ledger", "integ-overlap", "integ-raw",
            "integ-churn", "integ-samefile", "integ-append", "integ-reflink", "integ-soak", "integ-stall",
            "integ-powercut", "integ-partition")
#: what MeshXFS does not have, so the workload can only say so
LACKS = ("integ-reflink",)
#: what a checker counts when the data read back is not the data written
LOSS = ("missing", "torn", "stale", "foreign", "future", "gone", "bad")


def superseded():
    """{run: entry} of integrity/superseded.json: runs a since-fixed harness defect failed."""
    with open(os.path.join(HERE, "superseded.json")) as f:
        return {e["run"]: e for e in json.load(f)["runs"]}


def excused(run):
    """The open noblock record that names this run, or ""."""
    key = os.path.dirname(run)      # the record names the workload's run directory, with or without r<k>
    with open(os.path.join(REPO, "data", "defects.json")) as f:
        for rec in json.load(f)["defects"]:
            if str(rec.get("impact") or "").lower() == "noblock" and key in json.dumps(rec):
                return rec["id"]
    return ""


def grade(row, nodes, version, srcversion, results=None):
    """[(workload, state, detail)]; state is PASS, NOBLOCK, UNSUPPORTED, FAIL or NOT RUN."""
    root = results or os.path.join(report.INTEGRITY_STATE, "results")
    data, _ = report.collect(root, TRACK)
    grid = data.get(TRACK, {})
    on_build = {}
    gone = superseded()
    out = []
    for wl in REQUIRED:
        counted, state, detail, skipped = 0, "NOT RUN", "", 0
        for ok, why, _, run in grid.get((row, nodes, wl), []):
            inv = os.path.join(root, *run.split(os.sep)[:4])
            if inv not in on_build:
                on_build[inv] = report.build_of(inv) == (version, srcversion)
            if not on_build[inv] or report.void(root, run):
                continue
            if run in gone and not ok:
                skipped += 1
                continue
            counted += 1
            if ok:
                if state == "NOT RUN":
                    state = "PASS"
                continue
            if wl in LACKS and report.unsupported(root, run):
                if state == "NOT RUN":
                    state = "UNSUPPORTED"
                continue
            record = excused(run)
            if record:
                if state != "FAIL":
                    state, detail = "NOBLOCK", "%s: %s" % (run, record)
                continue
            state, detail = "FAIL", "%s: %s" % (run, why)
        note = ", %d failed by a fixed harness defect (integrity/superseded.json)" % skipped if skipped else ""
        out.append((wl, state, (detail or "%d run(s) on this build" % counted) + note))
    return out


def counts(root, run):
    """What one run's checkers counted, added up over the nodes that checked ({}: no such line)."""
    total = {}
    with open(os.path.join(root, run, "workload.log"), errors="replace") as f:
        for line in f:
            m = re.match(r"INTEG \S+ \S+=\S+ .*?(INTEG_[A-Z_]+ .*)", line)
            for key, n in re.findall(r"\b([a-z]+)=(\d+)\b", m[1]) if m else ():
                total[key] = total.get(key, 0) + int(n)
    return total


def data_read_back(version, srcversion, results=None):
    """(totals, [what leaves it open]) over every run on this build at every size of the release table."""
    root = results or os.path.join(report.INTEGRITY_STATE, "results")
    grid = report.collect(root, TRACK)[0].get(TRACK, {})
    gone, total, still_open = superseded(), dict.fromkeys(("ok",) + LOSS, 0), []
    for row, nodes in sizes():
        for wl in REQUIRED:
            if wl in LACKS:
                continue
            ran = False
            for ok, _, _, run in grid.get((row, nodes, wl), []):
                inv = os.path.join(root, *run.split(os.sep)[:4])
                if (run in gone and not ok) or report.void(root, run) or report.build_of(inv) != (version, srcversion):
                    continue
                ran, seen = True, counts(root, run)
                if not ok and "ok" not in seen:
                    still_open.append("%s failed and counted nothing" % run)
                if any(seen.get(k) for k in LOSS):
                    still_open.append("%s: %s" % (run, " ".join("%s=%d" % (k, seen[k]) for k in LOSS if seen.get(k))))
                for k in total:
                    total[k] += seen.get(k, 0)
            if not ran:
                still_open.append("%s %dn %s: not run on this build" % (row, nodes, wl))
    return total, still_open


def problem(row, nodes, version, srcversion):
    """(state, reason) as tools/release_status.py states a source: ok, bad or unrun."""
    graded = grade(row, nodes, version, srcversion)
    failed = [w for w, s, _ in graded if s == "FAIL"]
    unrun = [w for w, s, _ in graded if s == "NOT RUN"]
    if failed:
        return "bad", "integrity suite %s %dn: %s failed" % (row, nodes, ", ".join(failed))
    if unrun:
        return "unrun", "integrity suite %s %dn: not run on the release build (%s)" % (row, nodes, ", ".join(unrun))
    return "ok", ""


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--version")
    ap.add_argument("--srcversion")
    ap.add_argument("--data", action="store_true", help="only whether the data written was read back, by the checkers' counts")
    a = ap.parse_args()
    version = a.version or open(os.path.join(REPO, "VERSION")).read().strip()
    srcv = a.srcversion or subprocess.run(
        ["modinfo", "-F", "srcversion", os.path.join(REPO, "mxfs.ko")],
        capture_output=True, text=True).stdout.strip()
    if a.data:
        total, still_open = data_read_back(version, srcv)
        for line in still_open:
            print("  " + line)
        print("INTEGRITY_DATA %s %s version=%s srcversion=%s" % (
            "OPEN" if still_open or not srcv else "CLEAN", " ".join("%s=%d" % kv for kv in total.items()), version, srcv or "none"))
        return 1 if still_open or not srcv else 0
    good = bool(srcv)
    for row, nodes in sizes():
        for wl, state, detail in grade(row, nodes, version, srcv):
            print("%-9s %3dn %-16s %-11s %s" % (row, nodes, wl, state, detail))
        good = good and problem(row, nodes, version, srcv)[0] == "ok"
    print("INTEGRITY_RELEASE %s version=%s srcversion=%s" % ("PASS" if good else "FAIL", version, srcv or "none"))
    return 0 if good else 1


if __name__ == "__main__":
    sys.exit(main())
