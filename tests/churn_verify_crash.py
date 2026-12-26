#!/usr/bin/env python3
# tests/churn_verify_crash.py -- the churn verifier of bench/cmpbench/node/stampio.py
# (verify-churn), for a directory one of whose writers died mid-run.
#
# stampio's verify-churn judges every DEL in a ledger as durable: a file the
# ledger says was deleted and that still exists is "stale".  The churn writer
# never fsyncs the directory after an unlink, so for a writer that was powered
# off (or fenced) the unlink of any file may not have reached the log: POSIX
# leaves it undefined whether that file is still there.  For the writer named
# by --crashed-node only:
#   - a deleted file may be present or absent; if present, every block it was
#     acknowledged with must still be its own (counted ok, or as below);
#   - a file whose create was attempted (W) and never acknowledged may be
#     absent, empty, zeros, or any prefix of its own blocks (counted
#     inflight); anything stamped for another file or offset is foreign.
# Everything else is judged exactly as verify-churn judges it, the dead
# writer's acknowledged creates included: an acknowledged file that is gone or
# short after recovery is a durability failure, whoever wrote it.
#
# The bench's scripts are frozen (bench/cmpbench/results-0.90.134/
# FROZEN-SCRIPTS.sha256), so this imports stampio's own block format and
# readers rather than changing it.
#
# usage: tests/churn_verify_crash.py --run <run> --dir <dir> --crashed-node <n> <ledger>...
# Prints INTEG_CHURN_CRASH <counts> files=<n>, then up to 20 PROBLEM lines.
# Exit 0 iff nothing but ok, inflight and unwritten was counted.
import argparse
import os
import sys

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "integrity", "node"))
import stampio  # noqa: E402


def own_blocks(t, fid, blocks, run, label):
    for b, data in enumerate(blocks):
        st, f = stampio.parse(data)
        if st == "stamped" and (f[0] != run or f[2] != fid or f[3] != b):
            t.add("foreign", "fid=%d block=%d holds fid=%d block=%d node=%d (%s)" % (fid, b, f[2], f[3], f[1], label))
            return False
    return True


def main():
    p = argparse.ArgumentParser()
    p.add_argument("--run", required=True)
    p.add_argument("--dir", required=True)
    p.add_argument("--crashed-node", type=int, required=True)
    p.add_argument("ledgers", nargs="+")
    a = p.parse_args()
    run = stampio.run_id(a.run)
    led = stampio.read_ledgers(a.ledgers)
    t = stampio.Tally("INTEG_CHURN_CRASH")
    present = set()
    for name in os.listdir(a.dir):
        try:
            present.add(int(name[1:-4]))
        except ValueError:
            t.add("foreign", "unexpected name %s" % name)
    for fid in sorted(set(led) | present):
        e = led.get(fid)
        if e is None:
            t.add("foreign", "fid=%d exists but no node ever wrote it" % fid)
            continue
        crashed = fid // 1_000_000 == a.crashed_node
        path = os.path.join(a.dir, stampio.fname(fid))
        if e["del"]:
            if fid not in present:
                continue
            if not crashed:
                t.add("stale", "fid=%d was deleted but still exists" % fid)
                continue
            blocks = stampio.read_file(path)
            if blocks is not None and own_blocks(t, fid, blocks, run, "undurable delete"):
                t.add("ok")
            continue
        if not e["ack"]:
            if fid in present:
                blocks = stampio.read_file(path)
                if blocks is not None and own_blocks(t, fid, blocks, run, "unacknowledged create"):
                    t.add("inflight")
            continue
        blocks = stampio.read_file(path)
        if blocks is None:
            t.add("gone", "fid=%d acked with %d blocks, file missing%s" % (fid, e["nblk"], " (crashed writer)" if crashed else ""))
            continue
        if len(blocks) < e["nblk"]:
            t.add("missing", "fid=%d acked %d blocks, file has %d" % (fid, e["nblk"], len(blocks)))
        for b, data in enumerate(blocks[:e["nblk"]]):
            st, f = stampio.parse(data)
            if st == "zero":
                t.add("missing", "fid=%d block=%d reads zeros" % (fid, b))
            elif st == "torn":
                t.add("torn", "fid=%d block=%d" % (fid, b))
            elif f[0] != run or f[2] != fid or f[3] != b:
                t.add("foreign", "fid=%d block=%d holds fid=%d block=%d node=%d" % (fid, b, f[2], f[3], f[1]))
            else:
                t.add("ok")
    sys.exit(t.report(" files=%d" % len(present)))


if __name__ == "__main__":
    main()
