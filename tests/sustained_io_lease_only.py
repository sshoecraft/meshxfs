#!/usr/bin/env python3
"""Did a failed 16-node sustained_io run fail only by lease lapses that all resumed?

    tests/sustained_io_lease_only.py /mxfs/evidence/run_sustained_io_<run id>

Exit 0 and one line of numbers when every node's own logs show only what
D-16NODE-SUSTAINED-IO-AUTHORITY-LEASES-RUN-OUT-UNDER-FULL-DATA-LOAD records: with the rig's one
disk at its ceiling a node's lease runs out, its I/O waits, and the next heartbeat resumes it.
Exit 1 with every reason when anything else is there, so the run is not that defect and needs
its own look.  Exit 2 when the evidence cannot answer (no kernel log, no marker, no fio result):
a run nobody can read is not a known one.

Read from the row's marker to the end of each node's kernlog_<node>.gz, and from <node>.raw:
  - every P290-AUTH-SUSPENDED has its P290-AUTH-RESUMED, the longest under the stall limit
    (data/release_policy.json stall_limit_s).  P290-AUTH-SUSPENDED-BEAT is a note, not a lapse.
    A lapse that outlasts the peers' dead window ends with P290-AUTH-DEEP-RESUMED instead: the
    node held its I/O until a beat landed and every peer had shown it rides such a stall out;
  - no BUG, Oops, WARNING, corruption, closed lease, fence, unclean departure or I/O error;
  - a task blocked over 30 s only where the guest's own root disk is what it waits on;
  - fio ended with rc=0 in both phases, its longest operation under the stall limit.
"""
import glob
import gzip
import json
import os
import re
import sys

BAD = [("BUG or Oops", r"\bBUG:|Oops|general protection"), ("WARNING", r"\bWARNING: "),
       ("corruption", r"[Cc]orrupt"), ("lease closed", r"P290-AUTH-CLOSED"),
       ("fence", r"P-FENCE|\bFENCED\b"), ("unclean departure", r"P259-DEPART-UNCLEAN|declared dead"),
       ("filesystem shutdown", r"Filesystem has been shut down|Shutting down filesystem|xfs_do_force_shutdown"),
       ("I/O error", r"I/O error")]
ROOT_DISK = r"task (jbd2/dm-0|journal-offline|systemd-journal|kworker/\S*writeback)"


def main() -> int:
    if len(sys.argv) != 2:
        print(__doc__.strip().split("\n")[2].strip(), file=sys.stderr)
        return 2
    run = sys.argv[1]
    policy = json.load(open(os.path.join(os.path.dirname(os.path.abspath(__file__)), "..",
                                         "data", "release_policy.json")))
    limit = policy["stall_limit_s"]
    limit_ms = 1000 * int(limit["value"] if isinstance(limit, dict) else limit)
    logs = sorted(glob.glob(os.path.join(run, "kernlog_*.gz")))
    if not logs:
        print(f"CANNOT_ANSWER {run}: no kernlog_*.gz")
        return 2
    why, unreadable, lapses, deep, longest, longest_io, root_stalls = [], [], 0, 0, 0, 0, 0
    for path in logs:
        node = os.path.basename(path)[len("kernlog_"):-len(".gz")]
        lines, marked = [], False
        with gzip.open(path, "rt", errors="replace") as f:
            for line in f:
                if "MXFS_SUSTAINED_IO" in line:
                    lines, marked = [], True
                elif marked:
                    lines.append(line)
        if not marked:
            unreadable.append(f"{node}: the row's marker is not in its kernel log")
            continue
        suspended = sum("P290-AUTH-SUSPENDED node" in line for line in lines)
        deep += sum("P290-AUTH-DEEP-RESUMED node" in line for line in lines)
        resumed = [int(m[1]) for line in lines if re.search(r"P290-AUTH-(DEEP-)?RESUMED node", line)
                   for m in [re.search(r"suspended_ms=(\d+)", line)] if m]
        lapses += suspended
        longest = max([longest] + resumed)
        if suspended != len(resumed):
            why.append(f"{node}: {suspended} lease lapses, {len(resumed)} resumed")
        for name, pattern in BAD:
            hits = [line.strip() for line in lines if re.search(pattern, line)]
            if hits:
                why.append(f"{node}: {name}, {len(hits)} line(s): {hits[0][:200]}")
        for line in lines:
            if "blocked for more than" in line:
                if re.search(ROOT_DISK, line):
                    root_stalls += 1
                else:
                    why.append(f"{node}: {line.strip()[:200]}")
        try:
            raw = open(os.path.join(run, node + ".raw"), errors="replace").read()
        except OSError:
            raw = ""
        fio = re.findall(r"\b(write|read)=\S+\(rc=(\d+),clat_max=(\d+)ms\)", raw)
        if {f[0] for f in fio} != {"write", "read"}:
            unreadable.append(f"{node}: no fio result for both phases")
        for phase, rc, ms in fio:
            longest_io = max(longest_io, int(ms))
            if rc != "0":
                why.append(f"{node}: fio {phase} rc={rc}")
    if longest >= limit_ms:
        why.append(f"a lease stayed lapsed {longest} ms, over the {limit_ms} ms stall limit")
    if longest_io >= limit_ms:
        why.append(f"an I/O took {longest_io} ms, over the {limit_ms} ms stall limit")
    if not lapses and not why:
        why.append("no lease lapsed, so the row failed on something else")
    numbers = (f"nodes={len(logs)} lapses={lapses} past_the_dead_window={deep} longest_lapse_ms={longest} longest_io_ms={longest_io} "
               f"guest_root_disk_stalls={root_stalls}")
    if why:
        print(f"NOT_ONLY_LEASES {run} {numbers}\n  " + "\n  ".join(why + unreadable))
        return 1
    if unreadable:
        print(f"CANNOT_ANSWER {run} {numbers}\n  " + "\n  ".join(unreadable))
        return 2
    print(f"LEASES_ONLY {run} {numbers}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
