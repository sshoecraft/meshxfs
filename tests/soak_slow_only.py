#!/usr/bin/env python3
"""Was a soak row that ran out its budget only slow?

    tests/soak_slow_only.py /mxfs/evidence/run_soak_<run id>

Exit 0 when the node's kernel log, from the row's marker to its end, holds nothing but slow
work: what D-SOAK-1112-OPS-OVERRAN-40S-BESIDE-SIX-BOARDS records (a fixed number of file
operations on a disk that several boards share).  Exit 1 with the reasons for anything else: a
kernel fault, corruption, a lapsed lease, a fence, a shutdown, an I/O error, a blocked task, a
wait at or over the stall limit (data/release_policy.json stall_limit_s), or a log that went
silent that long.  Exit 2 when there is no log or no marker to read.
"""
import datetime
import glob
import gzip
import json
import os
import re
import sys

BAD = (r"\bBUG:|Oops|general protection|WARNING: |[Cc]orrupt|has been shut down|Shutting down filesystem|"
       r"P290-AUTH-SUSPENDED node|P290-AUTH-CLOSED|P-FENCE|P259-DEPART-UNCLEAN|I/O error|blocked for more than")


def stamp(line: str):
    """Seconds, from '[Fri Dec 25 03:11:53 2026]' or '[ 4777.134314]'."""
    m = re.match(r"\[\w{3} (\w{3} +\d+ \d\d:\d\d:\d\d \d{4})\]", line)
    if m:
        return datetime.datetime.strptime(" ".join(m[1].split()), "%b %d %H:%M:%S %Y").timestamp()
    m = re.match(r"\[ *(\d+\.\d+)\]", line)
    return float(m[1]) if m else None


def main() -> int:
    if len(sys.argv) != 2:
        print(__doc__.strip().split("\n")[2].strip(), file=sys.stderr)
        return 2
    policy = json.load(open(os.path.join(os.path.dirname(os.path.abspath(__file__)), "..",
                                         "data", "release_policy.json")))["stall_limit_s"]
    limit = int(policy["value"] if isinstance(policy, dict) else policy)
    logs = sorted(glob.glob(os.path.join(sys.argv[1], "kernlog_*.gz")))
    if not logs:
        print(f"CANNOT_ANSWER {sys.argv[1]}: no kernlog_*.gz")
        return 2
    why, unreadable, numbers = [], [], []
    for path in logs:
        node = os.path.basename(path)[len("kernlog_"):-len(".gz")]
        lines, marked = [], False
        with gzip.open(path, "rt", errors="replace") as f:
            for line in f:
                if "MXFS_SOAK_" in line:
                    lines, marked = [line], True
                elif marked:
                    lines.append(line)
        if not marked:
            unreadable.append(f"{node}: the row's marker is not in its kernel log")
            continue
        hits = [line.strip()[:200] for line in lines if re.search(BAD, line)]
        if hits:
            why.append(f"{node}: {len(hits)} serious line(s): {hits[0]}")
        times = [t for t in map(stamp, lines) if t is not None]
        silence = max((b - a for a, b in zip(times, times[1:])), default=0)
        wait = max((int(ms) for line in lines
                    for ms in re.findall(r"\b(?:waited_ms|wait_ms|total_ms|elapsed_ms)=(\d+)", line)), default=0)
        if wait >= 1000 * limit or silence >= limit:
            why.append(f"{node}: a wait of {wait} ms, a silence of {silence:.0f} s; the stall limit is {limit} s")
        numbers.append(f"{node}: {len(lines)} lines over {times[-1] - times[0]:.0f} s, longest wait {wait} ms, "
                       f"longest silence {silence:.0f} s" if times else f"{node}: {len(lines)} lines")
    verdict, rc = ("NOT_ONLY_SLOW", 1) if why else ("CANNOT_ANSWER", 2) if unreadable else ("SLOW_ONLY", 0)
    print(f"{verdict} {sys.argv[1]}\n  " + "\n  ".join(numbers + why + unreadable))
    return rc


if __name__ == "__main__":
    sys.exit(main())
