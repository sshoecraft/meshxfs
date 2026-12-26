#!/usr/bin/env python3
"""The integrity suite's results (integrity/README.md): per track, a pass/fail matrix, then what
the integ-* checks counted.

  integrity/report.py [--results DIR] [--track T] [--out FILE]

--out writes the report to FILE instead of stdout; integrity/suite.sh writes integrity/RESULTS.md
with it when a row finishes.  That file is generated: never edit it by hand.

Matrix: filesystems down (with their node count, and for MeshXFS the package version and module
srcversion each row ran), the suite's workloads across.  A cell is PASS when every run of that
workload in that row passed, FAIL p/r when any did not (p of r passed), DNF when the newest failure
did not finish within its bound, VOID when the newest failure's platform failed under it (its
gate.txt says VOID), UNSUPPORTED when it failed because the filesystem lacks what the workload
tests (reflink): never a pass.  Those words appear only in cells and failure lines; the legend
spells them out in lower case, so a search for FAIL, DNF or VOID decides a run.  A run passes only
if its gate.txt says GATE_OK with WORKLOAD_RC 0 and its filesystem check passed (harness/gate.py):
a check that found a lost write, a torn block or a shut-down filesystem fails the run, and so does
a kernel log holding a filesystem error.  The failures are listed below the matrix with their
reasons.

The counts table is integ_summary.py's: per row and integ-* workload, the blocks checked and
failed, and the power-cut and partition cycles run.
"""
import argparse
import contextlib
import datetime
import glob
import io
import os
import re
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.join(os.path.dirname(HERE), "harness"))
from gate import gate_ok, checked_per_run  # noqa: E402
from state import INTEGRITY_STATE  # noqa: E402
sys.path.insert(0, HERE)
import integ_summary  # noqa: E402

ROWS = ["xfs", "mxfs-caw", "mxfs-tcp", "gfs2", "ocfs2", "cetrafs"]
# integrity/suite.sh SUITE_ALL_WL, in its order; a workload found that is not here goes after it.
WORKLOADS = ["md-samename", "integrity", "devtree", "integ-ledger", "integ-overlap", "integ-raw",
             "integ-churn", "integ-powercut", "integ-partition"]

# What harness/node/fs.sh describe writes about the MeshXFS module a row loaded.
MODULE_RE = re.compile(r"^MODULE srcversion=(\S+) version=(\S+)", re.M)
MXFS_MODULE_RE = re.compile(r"^MXFS_MODULE version=(\S+) srcversion=(\S+)", re.M)
PACKAGE_RE = re.compile(r"^PACKAGE mxfs=(\S+)", re.M)


def build_of(inv):
    """(version, srcversion) of the MeshXFS module an invocation's rows ran, or None (no MeshXFS
    module: another filesystem's row, or an invocation stopped before its describe step)."""
    text = ""
    for f in sorted(glob.glob(os.path.join(inv, "describe", "*"))):
        try:
            with open(f, errors="replace") as fh:
                text += fh.read() + "\n"
        except OSError:
            pass
    m = MODULE_RE.search(text)
    if m:
        return m.group(2), m.group(1)
    m = MXFS_MODULE_RE.search(text)
    if m:
        return m.group(1), m.group(2)
    m = PACKAGE_RE.search(text)
    if m:
        return m.group(1), "?"
    return None


def collect(root, track_filter):
    """({track: {(row, n, wl): [(passed, reason, dnf, run-path)]}},
        {track: {(row, n): {(version, srcversion)}}})"""
    out, builds = {}, {}
    for inv in sorted(glob.glob(os.path.join(root, "*", "*", "*n", "*"))):
        track, row, nn, stamp = inv.split(os.sep)[-4:]
        if track_filter and track != track_filter:
            continue
        try:
            n = int(nn[:-1])
        except ValueError:
            continue
        try:
            with open(os.path.join(inv, "verdict.txt")) as f:
                verdict = f.read()
        except OSError:
            continue        # still running, or stopped before its filesystem check
        found = False
        for rundir in sorted(glob.glob(os.path.join(inv, "*", "r*"))):
            wl = rundir.split(os.sep)[-2]
            # Result sets from before the split (the benchmark's, through 0.90.136) hold the speed
            # workloads beside these; --results pointed at one reports its integrity runs only.
            if wl not in WORKLOADS and not wl.startswith("integ-"):
                continue
            ok, why, bound = gate_ok(rundir)
            if ok and "FS_CHECK_OK" not in verdict and not checked_per_run(rundir):
                ok, why = False, "filesystem check failed: " + " ".join(verdict.split())[:160]
            out.setdefault(track, {}).setdefault((row, n, wl), []).append(
                (ok, why, bound, os.path.relpath(rundir, root)))
            found = True
        if found:
            b = build_of(inv)
            if b:
                builds.setdefault(track, {}).setdefault((row, n), set()).add(b)
    return out, builds


def unsupported(root, run):
    """The filesystem lacks what the workload tests (integ-reflink on a filesystem with no
    FICLONE): the workload printed INTEG_UNSUPPORTED and failed.  Shown as such, never a pass."""
    try:
        with open(os.path.join(root, run, "workload.log"), errors="replace") as f:
            return any(line.startswith("INTEG_UNSUPPORTED") for line in f)
    except OSError:
        return False


def void(root, run):
    """The platform under the run failed (harness/row.sh wrote VOID into its gate.txt)."""
    try:
        with open(os.path.join(root, run, "gate.txt"), errors="replace") as f:
            return "VOID" in f.read()
    except OSError:
        return False


def cell(runs, root):
    p = sum(1 for r in runs if r[0])
    if p == len(runs):
        return "PASS" if p == 1 else "PASS %d/%d" % (p, p)
    last_fail = [r for r in runs if not r[0]][-1]
    if unsupported(root, last_fail[3]):
        return "UNSUPPORTED"
    if last_fail[2] is not None:
        return "DNF %d/%d" % (p, len(runs))
    if void(root, last_fail[3]):
        return "VOID %d/%d" % (p, len(runs))
    return "FAIL %d/%d" % (p, len(runs))


def build_cell(builds, track, row, n):
    """'version srcversion' of each build a row ran, '-' for a row with no MeshXFS module."""
    bs = builds.get(track, {}).get((row, n))
    if not bs:
        return "-", "-"
    return (", ".join(sorted({v for v, _ in bs})), ", ".join(sorted({s for _, s in bs})))


def report(results, track, out):
    data, builds = collect(results, track)
    w = out.write
    w("# MeshXFS integrity suite: results\n\n")
    w("Generated by `integrity/report.py` at %s from %s%s.  Do not edit by hand: "
      "integrity/suite.sh rewrites this file when a row finishes.\n\n" % (
          datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
          "the suite's results" if results == os.path.join(INTEGRITY_STATE, "results")
          else "`%s`" % results, " (track %s)" % track if track else ""))
    w("A cell reads pass (every run passed), failed p/r (p of r runs passed), did not finish "
      "within its bound, void (the platform under the newest failure failed), or unsupported "
      "(the filesystem lacks what the workload tests).  Version and srcversion are the MeshXFS "
      "package and module each row ran (- for another filesystem).  The failed, unfinished and "
      "void runs are listed under each track with their reasons.\n")
    if not data:
        w("\nNo finished integrity runs found.\n")
    for trk in sorted(data):
        grid = data[trk]
        seen = {wl for (_, _, wl) in grid}
        wls = [x for x in WORKLOADS if x in seen] + sorted(seen - set(WORKLOADS))
        w("\n### %s: pass/fail\n\n" % trk)
        w("| row | version | srcversion | " + " | ".join(wls) + " |\n")
        w("|---|---|---|" + "---|" * len(wls) + "\n")
        for row in ROWS + sorted({r for (r, _, _) in grid} - set(ROWS)):
            for n in sorted({n for (r, n, _) in grid if r == row}):
                ver, srcv = build_cell(builds, trk, row, n)
                w("| %s %dn | %s | %s | %s |\n" % (row, n, ver, srcv, " | ".join(
                    cell(grid[(row, n, x)], results) if (row, n, x) in grid else "" for x in wls)))
        fails = [(k, r) for k, runs in sorted(grid.items()) for r in runs if not r[0]]
        if fails:
            w("\nRuns that did not pass:\n\n")
            for (row, n, wl), r in fails:
                kind = ("DNF" if r[2] is not None else
                        "UNSUPPORTED" if unsupported(results, r[3]) else
                        "VOID" if void(results, r[3]) else "FAIL")
                w("- %s %s %dn %s `%s`: %s\n" % (kind, row, n, wl, r[3], r[1]))
    w("\n### integ-* counts\n\n")
    buf = io.StringIO()
    with contextlib.redirect_stdout(buf):
        integ_summary.main(results, track)
    w(buf.getvalue())


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--results", default=os.path.join(INTEGRITY_STATE, "results"))
    ap.add_argument("--track")
    ap.add_argument("--out", help="write the report here (integrity/RESULTS.md) instead of stdout")
    a = ap.parse_args()
    if not a.out:
        report(a.results, a.track, sys.stdout)
        return 0
    tmp = a.out + ".tmp"
    with open(tmp, "w") as f:
        report(a.results, a.track, f)
    os.replace(tmp, a.out)
    return 0


if __name__ == "__main__":
    sys.exit(main())
