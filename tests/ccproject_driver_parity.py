#!/usr/bin/env python3
"""ccproject_criteria.py / ccproject_defects.py against tools/criteria.py / tools/defects.py.

.ccproject/driver.py serves MXFS's release state through ccproject. Both front-ends read the same
files and grade with the same code, so on the live data they must say the same thing. This runs
both, read-only, and fails on the first disagreement:

    board      every row's mark, for the whole board and at every board configuration
    defects    the release blockers, for every configuration and with none named
    unrated    the count of reaching records passed unrated (the listing's NOTE)
    incidents  the incident listing and its exit status

    tests/ccproject_driver_parity.py [--ccproject DIR]

DIR holds ccproject_criteria.py and ccproject_defects.py (default: found on PATH). Read-only:
nothing is written to the board, the queue or the run ledger.
"""
import argparse
import concurrent.futures
import json
import os
import re
import shutil
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "tools"))

import criteria  # noqa: E402  (tools/criteria.py)

#: One front-end run measures ~0.5 s on the live board (2026-11-07); this is that x2 per run
#: plus process start, a performance assertion for a single read rather than a safety net.
RUN_TIMEOUT_S = 5

STATUSES = sorted(criteria.STATUSES, key=len, reverse=True)


def run(argv: list) -> subprocess.CompletedProcess:
    env = dict(os.environ)
    for knob in ("MXFS_CRIT", "MXFS_SPEC", "MXFS_DEFECTS"):
        env.pop(knob, None)
    return subprocess.run([sys.executable] + argv, cwd=ROOT, capture_output=True, text=True,
                          timeout=RUN_TIMEOUT_S, env=env)


def mxfs_board(at: str) -> dict:
    out = run(["tools/criteria.py", "--no-colour"] + (["--at", at] if at else []))
    marks = {}
    for line in out.stdout.splitlines():
        match = re.match(r"^\s*\d+\s*\|\s*(\S+)\s*\|\s*([A-Z][A-Z ]*?)\s*\|", line)
        if match:
            marks[match.group(1)] = match.group(2)
    return marks


def ccproject_board(tool: str, at: str) -> dict:
    out = run([tool, "--no-colour"] + (["--at", at] if at else []))
    if out.returncode != 0:
        raise SystemExit("ccproject board%s exited %d: %s"
                         % (" at " + at if at else "", out.returncode, out.stderr.strip()))
    marks = {}
    for line in out.stdout.splitlines():
        if "no blocking defects" in line:
            continue
        for status in STATUSES:
            if line.startswith(status + " "):
                marks[line[len(status):].split()[0]] = status
                break
    return marks


def mxfs_blockers(at: str) -> list:
    out = run(["tools/defects.py", "--release", "--json"] + (["--at", at] if at else []))
    return sorted(d["id"] for d in json.loads(out.stdout)["defects"])


def ccproject_blockers(tool: str, at: str) -> list:
    out = run([tool, "--json"] + (["--at", at] if at else ["--gate"]))
    return sorted(d["id"] for d in json.loads(out.stdout)["defects"])


def unrated_note(argv: list) -> int:
    """The count in the listing's NOTE line (records passed unrated), 0 when there is none."""
    match = re.search(r"NOTE: (\d+) ", run(argv).stdout)
    return int(match.group(1)) if match else 0


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--ccproject", help="directory holding the ccproject tools")
    args = parser.parse_args()
    if args.ccproject:
        cc_criteria = str(Path(args.ccproject) / "ccproject_criteria.py")
        cc_defects = str(Path(args.ccproject) / "ccproject_defects.py")
    else:
        cc_criteria, cc_defects = (shutil.which("ccproject_criteria.py"),
                                   shutil.which("ccproject_defects.py"))
        if not cc_criteria or not cc_defects:
            return print("ccproject tools are not on PATH; pass --ccproject DIR") or 2

    views = [""] + list(criteria.CONFIGS)
    failures, checked = [], 0
    with concurrent.futures.ThreadPoolExecutor(max_workers=8) as pool:
        boards = {at: (pool.submit(mxfs_board, at), pool.submit(ccproject_board, cc_criteria, at))
                  for at in views}
        queues = {at: (pool.submit(mxfs_blockers, at), pool.submit(ccproject_blockers, cc_defects, at))
                  for at in views}
        notes = {at: (pool.submit(unrated_note, ["tools/defects.py", "--release"]
                                  + (["--at", at] if at else [])),
                      pool.submit(unrated_note, [cc_defects] + (["--at", at] if at else ["--gate"])))
                 for at in views}
        for at, (theirs, mine) in boards.items():
            theirs, mine = theirs.result(), mine.result()
            checked += 1
            if not theirs:
                failures.append("board %s: tools/criteria.py printed no rows" % (at or "(all)"))
            elif theirs != mine:
                diff = {k: (theirs.get(k), mine.get(k)) for k in set(theirs) | set(mine)
                        if theirs.get(k) != mine.get(k)}
                failures.append("board %s: %s" % (at or "(all)", diff))
        for at, (theirs, mine) in queues.items():
            theirs, mine = theirs.result(), mine.result()
            checked += 1
            if theirs != mine:
                failures.append("blockers %s: only tools/defects.py %s, only ccproject %s"
                                % (at or "(all)", sorted(set(theirs) - set(mine)),
                                   sorted(set(mine) - set(theirs))))
        for at, (theirs, mine) in notes.items():
            theirs, mine = theirs.result(), mine.result()
            checked += 1
            if theirs != mine:
                failures.append("unrated NOTE %s: tools/defects.py %d, ccproject %d"
                                % (at or "(all)", theirs, mine))
    theirs, mine = run(["tools/criteria.py", "incidents"]), run([cc_criteria, "incidents"])
    checked += 1
    if (theirs.returncode, theirs.stdout) != (mine.returncode, mine.stdout):
        failures.append("incidents: exit %d vs %d, %d vs %d lines"
                        % (theirs.returncode, mine.returncode, len(theirs.stdout.splitlines()),
                           len(mine.stdout.splitlines())))
    for failure in failures:
        print("DIFFER  " + failure)
    print("%d views compared, %d differ" % (checked, len(failures)))
    return 1 if failures else 0


if __name__ == "__main__":
    sys.exit(main())
