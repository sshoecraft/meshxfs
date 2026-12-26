#!/usr/bin/env python3
"""Per-row summary of a dir_reuse lap queue (tests/dir_reuse_path_flap.sh rows).

Reads every /mxfs/evidence/lapq_<label>_<n>.console that carries a RESULT line and
prints one line per row with the fields a round-7 READ grades: run_rc, rounds_min,
plat=[...], content/drc counts, the inner row verdict, the max stall, the slowest
create, the fork counters summed over every node, and, from the row's run dir, the
per-node round counts (test*.raw rounds=, nodes under 7) and the drc-WRSTAT totals.
The fork counters are cumulative since the block's prep: a sum here is a running
total, not a per-row figure, unless the row is the first after a prep.

A field that cannot be found prints as '?', never as 0, so a format change cannot read
as a clean zero.

Usage: tools/drc_lap_grade.py LABEL [--evidence DIR]
"""
import glob
import os
import re
import sys

SUMMED = ["lrb", "lrb_chg", "rel_undurable", "sz_above", "sz_sever", "flip_reg",
          "flip_regshell", "flip_open", "fo_stale", "inact_stale", "skip_dblfree",
          "owed_unl", "c_exrel", "c3_rec_nc", "c3_rec_other", "stale_total"]


def field(line, pat):
    m = re.search(pat, line)
    return m.group(1) if m else "?"


def forks_sum(line):
    m = re.search(r"forks=\[(.*?)\] logs=", line)
    if not m:
        return None, 0
    sums = {k: 0 for k in SUMMED}
    nodes = 0
    for node in m.group(1).split():
        if ":" not in node:
            continue
        nodes += 1
        for kv in node.split(":", 1)[1].split(","):
            if "=" not in kv:
                continue
            k, v = kv.split("=", 1)
            if k in sums and v.isdigit():
                sums[k] += int(v)
    return sums, nodes


def run_dir_stats(logs):
    if not logs or not os.path.isdir(logs):
        return "raw=?"
    raws = sorted(glob.glob(os.path.join(logs, "test*.raw")))
    rounds = []
    wr_checks = wr_diff = wr_unknown = wr_lines = 0
    for raw in raws:
        txt = open(raw, errors="replace").read()
        r = re.findall(r"\brounds=(\d+)", txt)
        rounds.append(int(r[-1]) if r else -1)
        for m in re.finditer(r"drc-WRSTAT rank=\d+ checks=(\d+) diff=(\d+) unknown=(\d+)", txt):
            wr_lines += 1
            wr_checks += int(m.group(1))
            wr_diff += int(m.group(2))
            wr_unknown += int(m.group(3))
    kern = len(glob.glob(os.path.join(logs, "kernlog_test*.gz")))
    known = [x for x in rounds if x >= 0]
    return ("raws=%d kernlogs=%d raw_rounds_min=%s rounds_lt7=%d rounds_unread=%d "
            "wrstat=[lines=%d checks=%d diff=%d unknown=%d]" % (
                len(raws), kern, min(known) if known else "?",
                sum(1 for x in known if x < 7), rounds.count(-1),
                wr_lines, wr_checks, wr_diff, wr_unknown))


def main():
    if len(sys.argv) < 2:
        print(__doc__)
        return 2
    label = sys.argv[1]
    ev = "/mxfs/evidence"
    if "--evidence" in sys.argv:
        ev = sys.argv[sys.argv.index("--evidence") + 1]
    cons = glob.glob(os.path.join(ev, "lapq_%s_*.console" % label))
    cons.sort(key=lambda p: int(re.search(r"_(\d+)\.console$", p).group(1)))
    for c in cons:
        lap = re.search(r"_(\d+)\.console$", c).group(1)
        res = [l for l in open(c, errors="replace") if l.startswith("RESULT:")]
        if not res:
            continue
        line = res[-1]
        sums, nodes = forks_sum(line)
        logs = field(line, r" logs=(\S+)")
        out = ["lap=%s" % lap,
               "verdict=%s" % field(line, r"^RESULT: (\S+)"),
               "label=%s" % field(line, r"label=(\S+)"),
               "run_rc=%s" % field(line, r"run_rc=(\S+)"),
               "rounds_min=%s" % field(line, r"rounds_min=(\d+)"),
               "content_mismatch=%s" % field(line, r"content_mismatch=(\d+)"),
               "drc_fail=%s" % field(line, r"drc_fail=(\d+)"),
               "plat=[%s]" % field(line, r"plat=\[(.*?)\]"),
               "row=%s" % field(line, r"row=\[\s*(\S+)"),
               "nodes_pass=%s" % field(line, r"nodes_pass=(\S+)"),
               "row_rounds=%s" % field(line, r"\(nodes_pass=.*? rounds=(\d+)"),
               "max_stall_ms=%s" % field(line, r"max_stall_ms=(\d+)"),
               "creates_max_ms=%s" % field(line, r"creates=\[max_ms=(\d+)"),
               "wall=%s" % field(line, r"\[(\d+s/\d+s)\]"),
               "sig=[%s]" % field(line, r"sig=\[(.*?)\]"),
               "fork_nodes=%d" % nodes]
        if sums is not None:
            out.append("forks_sum=[%s]" % ",".join("%s=%d" % (k, sums[k]) for k in SUMMED))
        else:
            out.append("forks_sum=?")
        out.append(run_dir_stats(None if logs == "?" else logs))
        out.append("logs=%s" % logs)
        print(" ".join(out))
    return 0


if __name__ == "__main__":
    sys.exit(main())
