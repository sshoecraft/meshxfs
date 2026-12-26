"""Whether one run passed, read from what harness/row.sh wrote for it: one definition for both
suites (bench/cmpbench/report.py, bands.py; integrity/report.py).

A run directory is <results>/<track>/<row>/<N>n/<stamp>/<workload>/r<k>/.  Its gate.txt holds the
kernel-log gate (GATE_OK), the workload's exit code (WORKLOAD_RC), the filesystem check of the
run's own filesystem (FS_CHECK_OK/FS_CHECK_FAIL, UMOUNT_FAIL), and DNF or VOID when the run did
not finish or the platform under it failed.
"""
import os
import re

DNF_RE = re.compile(r"DNF bound=(\d+)s")


def gate_ok(rundir):
    """(ok, reason, dnf-bound-or-None)"""
    try:
        with open(os.path.join(rundir, "gate.txt")) as f:
            g = f.read()
    except OSError:
        return False, "no gate.txt", None
    m = DNF_RE.search(g)
    if m:
        return False, "did not finish within %ss" % m.group(1), int(m.group(1))
    # A run with a filesystem of its own carries that filesystem's check (harness/row.sh
    # retire_fs); older result sets checked once per row (the caller reads verdict.txt).
    if "FS_CHECK_FAIL" in g or "UMOUNT_FAIL" in g:
        return False, "filesystem check failed after this run: " + " ".join(g.split())[:160], None
    if "VOID" in g:
        return False, " ".join(g.split())[:200], None
    if "GATE_OK" in g and "WORKLOAD_RC 0" in g:
        return True, "", None
    return False, " ".join(g.split())[:200], None


def checked_per_run(rundir):
    """True when the run's own filesystem was checked (its gate.txt has the verdict)."""
    try:
        with open(os.path.join(rundir, "gate.txt")) as f:
            return "FS_CHECK_" in f.read()
    except OSError:
        return False
