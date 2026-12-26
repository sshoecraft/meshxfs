#!/usr/bin/env python3
"""When did each node's longest operation of a path row begin and end?

    tests/mpath/stall_timeline.py <row evidence dir> [<node with the fault>]

A path row fails on the longest stall of one survivor.  That figure is the operation's length, so
it also counts what the operation waited before the fault and after the others went on.  This puts
every node's longest operation (load_<node>/ops.log: start ms, end ms, what) on one time line.  The
same end on every node is the detection and fence time, whatever the lengths; an end of its own on
one node means something held that node longer.

Times are seconds from the first line of links.log that names the faulty node, or from the start of
the longest operation when there is none.  The last line gives the ends' median and the survivors
that ended more than 3 s after it.
"""
import datetime
import glob
import os
import re
import statistics
import sys


def longest(path: str):
    """(length ms, start ms, end ms, what) of the longest operation in one ops.log."""
    best = None
    for line in open(path, errors="replace"):
        part = line.split()
        if len(part) > 2 and part[0].isdigit() and part[1].isdigit():
            op = (int(part[1]) - int(part[0]), int(part[0]), int(part[1]), " ".join(part[2:4]))
            best = op if best is None or op > best else best
    return best


def main() -> int:
    if len(sys.argv) not in (2, 3):
        print(__doc__.strip().split("\n")[2].strip(), file=sys.stderr)
        return 2
    row, victim = sys.argv[1], sys.argv[2] if len(sys.argv) == 3 else ""
    ops = {}
    for path in glob.glob(os.path.join(row, "load_*", "ops.log")):
        op = longest(path)
        if op:
            ops[os.path.basename(os.path.dirname(path))[len("load_"):]] = op
    if not ops:
        print(f"no load_*/ops.log with an operation in {row}")
        return 2
    zero, zero_is = max(ops.values())[1], "the start of the longest operation"
    try:
        links = open(os.path.join(row, "links.log"), errors="replace").read().splitlines()
    except OSError:
        links = []
    for line in links:
        m = re.search(r"(\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d(?:\.\d+)?)Z", line)
        if m and " down" in line and victim in line:
            at = datetime.datetime.fromisoformat(m[1]).replace(tzinfo=datetime.timezone.utc)
            zero, zero_is = int(at.timestamp() * 1000), line.strip()[:100]
            break
    print(f"0 s = {zero_is}")
    for node, (ms, start, end, what) in sorted(ops.items(), key=lambda kv: -kv[1][0]):
        print(f"  {node:8} {ms / 1000:6.1f} s  from {(start - zero) / 1000:+7.1f} to {(end - zero) / 1000:+7.1f}  {what}"
              f"{'  (the faulty node)' if node == victim else ''}")
    ends = {n: (op[2] - zero) / 1000 for n, op in ops.items() if n != victim}
    middle = statistics.median(ends.values())
    late = sorted(n for n, e in ends.items() if e > middle + 3)
    print(f"ENDS median {middle:+.1f} s over {len(ends)} node(s); more than 3 s later: {' '.join(late) or 'none'}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
