#!/usr/bin/env python3
"""quiet_rerun.py -- make a benchmark's disturbed runs again until each was measured on a quiet clyde.

  bench/cmpbench/quiet_rerun.py --since <stamp> [--tries N] [--wait-h H] [--dry-run] <track> <row>/<N>...

  CMPBENCH_MXFS_RELEASE=... CMPBENCH_MXFS_DEB=... bench/cmpbench/quiet_rerun.py \\
      --since 20261225T233000Z v-sata xfs/1 mxfs-caw/2 mxfs-tcp/2

For each row it takes, workload by workload, the newest invocation from <stamp> on that ran it (the
one bench/RESULTS.md shows: report_page.py) and asks hostload.py about that invocation's runs of it.
The workloads with a LOADED run, or with a run that never ended, are made again together, in one
cmpbench.sh invocation of only those workloads, as soon as clyde has been quiet for QUIET_MIN
minutes.  Then it asks again, for up to <tries> rounds.

What is made again is decided by clyde's load alone: this program reads no result, so it cannot
pick one.  A run that failed on a quiet clyde is a result and stays as it is.

It takes the environment cmpbench.sh takes, and passes it on.  It starts nothing while a benchmark
row runs (cmpbench.sh's own locks refuse it), so start it once the queue before it has ended.

Last line: QUIET_RERUN_DONE (exit 0, every workload was measured on a quiet clyde), or
QUIET_RERUN_LEFT with what is still disturbed (exit 1), or QUIET_RERUN_NEVER_QUIET (exit 3).
"""
import argparse
import glob
import os
import subprocess
import sys
import time

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
import hostload  # noqa: E402
import report  # noqa: E402  (also puts harness/ on the path, for state)
from state import BENCH_STATE  # noqa: E402

QUIET_MIN = 3       # minutes in a row under the limit before a run may start


def say(text):
    print("%s %s" % (time.strftime("%F %T"), text), flush=True)


def disturbed(track, row, nodes, since):
    """{workload: why} to make again for this row."""
    out = {}
    base = os.path.join(BENCH_STATE, "results", track, row, "%dn" % nodes)
    stamps = sorted(s for s in os.listdir(base) if s >= since)
    for wl in report.SPEED_WL:
        ran = [s for s in stamps if glob.glob(os.path.join(base, s, wl, "r*"))]
        if not ran:
            continue
        inv = os.path.join(base, ran[-1])
        judged = {v["run"]: v for v in hostload.verdicts(inv) if v["run"].startswith(wl + "/")}
        for run in sorted(glob.glob(os.path.join(inv, wl, "r*"))):
            name = os.path.relpath(run, inv)
            if name not in judged:
                out[wl] = "%s %s never ended" % (ran[-1], name)
            elif judged[name]["verdict"] != "QUIET":
                out[wl] = "%s %s %s outside_max=%.1f" % (ran[-1], name, judged[name]["verdict"], judged[name]["peak"])
    return out


def wait_quiet(hours):
    """True once the last QUIET_MIN minutes each kept clyde under the limit; the bench is idle here,
    so every CPU's load is somebody else's."""
    until, said = time.time() + hours * 3600, 0
    while time.time() < until:
        now = time.time()
        last = hostload.records(now - 60 * (QUIET_MIN + 1), now)[-QUIET_MIN:]
        loads = [sum(m[2].values()) / len(m[2]) for m in last]
        if len(loads) == QUIET_MIN and max(loads) <= hostload.LIMIT:
            say("clyde is quiet: %s %% busy over the last %d minutes" % (" ".join("%.0f" % x for x in loads), QUIET_MIN))
            return True
        if now - said > 600:
            say("waiting for a quiet clyde: %s %% busy" % " ".join("%.0f" % x for x in loads))
            said = now
        time.sleep(30)
    return False


def main():
    ap = argparse.ArgumentParser(description="make a benchmark's disturbed runs again on a quiet clyde")
    ap.add_argument("track")
    ap.add_argument("row", nargs="+", help="<row>/<node count>, e.g. mxfs-caw/2")
    ap.add_argument("--since", required=True, help="the first invocation stamp that counts")
    ap.add_argument("--tries", type=int, default=4, help="rounds (default %(default)s)")
    ap.add_argument("--wait-h", type=float, default=6, help="longest wait for a quiet clyde, hours (default %(default)s)")
    ap.add_argument("--dry-run", action="store_true", help="say what would be made again, start nothing")
    a = ap.parse_args()
    rows = [(r.partition("/")[0], int(r.partition("/")[2])) for r in a.row]
    for turn in range(a.tries + 1):
        if turn:
            time.sleep(75)      # sysstat writes the last run's minute after it has ended
        todo = {k: disturbed(a.track, k[0], k[1], a.since) for k in rows}
        for (row, nodes), wls in todo.items():
            for wl, why in wls.items():
                say("QUIET_RERUN %s/%d %s: %s" % (row, nodes, wl, why))
        if not any(todo.values()):
            say("QUIET_RERUN_DONE every workload of %s was measured on a quiet clyde" % " ".join(a.row))
            return 0
        if a.dry_run or turn == a.tries:
            break
        for (row, nodes), wls in todo.items():
            if not wls:
                continue
            if not wait_quiet(a.wait_h):
                say("QUIET_RERUN_NEVER_QUIET in %g h" % a.wait_h)
                return 3
            say("QUIET_RERUN round %d: %s/%d %s" % (turn + 1, row, nodes, " ".join(wls)))
            rc = subprocess.run([os.path.join(HERE, "cmpbench.sh"), a.track, row, str(nodes)] + list(wls),
                                stdin=subprocess.DEVNULL).returncode
            say("QUIET_RERUN %s/%d rc=%d" % (row, nodes, rc))
    say("QUIET_RERUN_LEFT " + "; ".join("%s/%d: %s" % (k[0], k[1], " ".join(v)) for k, v in todo.items() if v))
    return 1


if __name__ == "__main__":
    sys.exit(main())
