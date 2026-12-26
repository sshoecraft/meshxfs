#!/usr/bin/env python3
"""Windowed kernel-log census for dir_reuse rows (run_dir_reuse_coherency_<stamp>-... dirs).

Each node's kept kernlog_testN.gz is a `dmesg -T` ring that usually begins inside the
PREVIOUS row, so a line counts only if its timestamp is at or after the row's start, which
is the run dir's own stamp (UTC; the guests' dmesg -T clock is UTC).  Lines without a
parseable timestamp are skipped and counted as such, so a format change cannot read as
a clean zero.

Usage: tools/drc_row_kernlog_census.py RUN_DIR [RUN_DIR ...]
Prints, per row: kernlogs found, lines in window, unparsed lines, and per-pattern counts
summed over nodes with a per-node split; then up to --show verbatim lines of every pattern
that is a finding (anything but the exposure pattern).
"""
import argparse
import datetime as dt
import gzip
import os
import re
import sys

PATTERNS = [
    ("write_ioerr", r"I/O error, dev sd\w+, sector \d+ op 0x1:\(WRITE\)"),
    ("read_ioerr", r"I/O error, dev sd\w+, sector \d+ op 0x0:\(READ\)"),
    ("dm_mpath_fail", r"device-mapper: multipath: \d+:\d+: Failing path"),
    ("p_ioend_err", r"P-IOEND-ERR"),
    ("drc_wrerr", r"mxfs-drc-WRERR"),
    ("ebade", r"P-EBADE-BOUNDARY"),
    ("bug_oops", r"\bBUG:|Oops|general protection fault|KFENCE|kernel BUG"),
    ("hung_task", r"blocked for more than \d+ seconds"),
    ("shutdown", r"Shutting down filesystem|Corruption of in-memory data|xfs_do_force_shutdown"),
    ("dblfree", r"P3-SKIP-DBLFREE"),
    ("content_mismatch", r"CONTENT MISMATCH"),
    ("boot", r"Linux version "),
]
EXPOSURE_ONLY = {"write_ioerr", "read_ioerr", "dm_mpath_fail", "boot"}
STAMP = re.compile(r"run_dir_reuse_coherency_(\d{8}T\d{6}Z)")
TS = re.compile(r"^\[(\w{3} \w{3} +\d+ \d\d:\d\d:\d\d \d{4})\]")


def row_start(run_dir):
    m = STAMP.search(os.path.basename(run_dir.rstrip("/")))
    if not m:
        sys.exit(f"{run_dir}: no run stamp in the name")
    return dt.datetime.strptime(m.group(1), "%Y%m%dT%H%M%SZ")


def census(run_dir, show):
    start = row_start(run_dir)
    logs = sorted(f for f in os.listdir(run_dir) if re.fullmatch(r"kernlog_test\d+\.gz", f))
    totals = {k: 0 for k, _ in PATTERNS}
    per_node = {k: {} for k, _ in PATTERNS}
    samples = {k: [] for k, _ in PATTERNS}
    in_window = unparsed = 0
    for f in logs:
        node = f[len("kernlog_"):-len(".gz")]
        with gzip.open(os.path.join(run_dir, f), "rt", errors="replace") as fh:
            for line in fh:
                m = TS.match(line)
                if not m:
                    if line.strip():
                        unparsed += 1
                    continue
                when = dt.datetime.strptime(" ".join(m.group(1).split()), "%a %b %d %H:%M:%S %Y")
                if when < start:
                    continue
                in_window += 1
                for key, pat in PATTERNS:
                    if re.search(pat, line):
                        totals[key] += 1
                        per_node[key][node] = per_node[key].get(node, 0) + 1
                        if len(samples[key]) < show:
                            samples[key].append(f"{node}: {line.rstrip()}")
    print(f"ROW {os.path.basename(run_dir.rstrip('/'))}")
    print(f"  start={start:%Y-%m-%dT%H:%M:%SZ} kernlogs={len(logs)} lines_in_window={in_window} unparsed={unparsed}")
    for key, _ in PATTERNS:
        split = " ".join(f"{n}={c}" for n, c in sorted(per_node[key].items()))
        print(f"  {key}={totals[key]}" + (f" [{split}]" if split else ""))
    for key, _ in PATTERNS:
        if key in EXPOSURE_ONLY and key != "boot":
            continue
        for s in samples[key]:
            print(f"  LINE {key}: {s}")
    return totals


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("run_dirs", nargs="+")
    ap.add_argument("--show", type=int, default=5, help="verbatim lines kept per finding pattern")
    a = ap.parse_args()
    for d in a.run_dirs:
        census(d, a.show)


if __name__ == "__main__":
    main()
