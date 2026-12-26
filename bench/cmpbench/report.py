#!/usr/bin/env python3
"""Tables for the comparison benchmark (bench/README.md, "Report").

Reads $BENCH_STATE/results/<track>/<row>/<N>n/<stamp>/<workload>/r<k>/ and
prints, per track, one table per workload: rows x node counts, each cell the
median over the runs that passed their gate (the mean for a workload in RUNS,
which runs several times per row), with min-max and the coefficient of
variation, plus scaling efficiency against the same row at two nodes.  The
Proxmox guest workloads get their own tables (guests_tables): per track and
metric, filesystems down and guest counts across.

The benchmark reports speed only.  Result sets made before the integrity suite
moved out (integrity/) still hold its workloads; they are skipped here.

A run counts only if its gate.txt says GATE_OK with WORKLOAD_RC 0 and its
whole invocation's verdict.txt says FS_CHECK_OK.  Failed runs are listed with
their reasons, never averaged in.

  report.py [--results DIR] [--track T] [--csv FILE]
"""
import argparse
import csv
import datetime
import glob
import json
import os
import re
import statistics
import sys

ROWS = ["xfs", "mxfs-caw", "mxfs-tcp", "gfs2", "ocfs2", "cetrafs"]

# Workloads that run more than once in a benchmark row, and how many times; each one's result is
# the MEAN of its passed runs (owner's decision, 2026-11-01).  fio-own-buf's read phase is one
# buffered read at a time, so its rate is one over the 870 EVO's own per-read latency, and that
# latency moved 70-100 us across five back-to-back runs with nothing changed (5088-6034 IOPS,
# 17%; bench/cmpbench/results-dev/bufread1): no harness setting decides it, so one run of it is
# not a result.  Every other workload runs once.  cmpbench.sh, bands.py and this report all read
# this table.
RUNS = {"fio-own-buf": 3}

# The speed workloads (cmpbench.sh SUITE_ALL_WL) and the Proxmox guest workloads, guests-<G>.
SPEED_WL = ("fio-own", "fio-own-buf", "fio-shared-overlap", "fio-shared-stripe",
            "md-private", "md-shared", "tree-untar-rm", "tree-walk")


def is_bench(wl):
    """True for a workload this benchmark reports; False for the integrity workloads that older
    result sets hold (integrity, devtree, md-samename, integ-*)."""
    return wl in SPEED_WL or wl.startswith("guests-")


def summary(wl, vals):
    """A workload's result over its passed runs: the mean for a RUNS workload, else the median
    (one run in a benchmark row, where both are that run)."""
    return statistics.mean(vals) if wl in RUNS else statistics.median(vals)


def fio_clients(path):
    """Per-host job results from one fio client-mode JSON file."""
    try:
        with open(path) as f:
            txt = f.read()
        d = json.loads(txt[txt.index("{"):])
    except (OSError, ValueError):
        return None
    out = []
    for j in d.get("client_stats", []):
        if j.get("jobname") == "All clients":
            continue
        out.append(j)
    return out


def lat(side):
    clat = side.get("clat_ns", {})
    pct = clat.get("percentile", {})
    g = lambda k: (pct.get(k) or 0) / 1000.0
    return g("50.000000"), g("99.000000"), clat.get("max", 0) / 1000.0


def m_fio(rundir, wl):
    """{metric: (aggregate, per-node list, p50, p99 worst node, max worst node)}"""
    res = {}
    phases = {
        "fio-own": [("seq_write", "write", "bw"), ("seq_read", "read", "bw"),
                    ("rand_write", "write", "iops"), ("rand_read", "read", "iops")],
        "fio-own-buf": [("rand_write_buf", "write", "iops"), ("rand_read_buf", "read", "iops")],
        "fio-shared-overlap": [("measure", "read", "iops"), ("measure", "write", "iops")],
        "fio-shared-stripe": [("measure", "write", "iops")],
    }[wl]
    for ph, side, kind in phases:
        jobs = fio_clients(os.path.join(rundir, ph + ".json"))
        if not jobs:
            continue
        per, per_bw = [], []
        p50s, p99s, maxs = [], [], []
        for j in jobs:
            s = j.get(side, {})
            per_bw.append(s.get("bw", 0) / 1024.0)
            per.append(per_bw[-1] if kind == "bw" else s.get("iops", 0))
            a, b, c = lat(s)
            p50s.append(a); p99s.append(b); maxs.append(c)
        name = "%s_%s" % (ph, side) if ph == "measure" else ph
        lat_fields = {"p50_us": statistics.median(p50s) if p50s else None,
                      "p99_us": max(p99s) if p99s else None,
                      "max_us": max(maxs) if maxs else None}
        res[name] = dict({"unit": "MiB/s" if kind == "bw" else "IOPS", "agg": sum(per), "per": per}, **lat_fields)
        # Every IOPS phase is reported as throughput too: the same fio result in MiB/s.
        if kind == "iops":
            res[name + "_MiBs"] = dict({"unit": "MiB/s", "agg": sum(per_bw), "per": per_bw}, **lat_fields)
    return res


MD_RE = re.compile(r"^\s*(File creation|File stat|File removal)\s+([0-9.]+)")
# mdtest -v: each rank's item count when the stonewall expired, and the stonewall's own time
MD_SW_ITEMS_RE = re.compile(r"Rank\s+(\d+)\s+Line\s+\d+\s+stonewall hit with (\d+) items")
MD_SW_TIME_RE = re.compile(r"File creation \(stonewall\):\s+([0-9.]+) sec")


def m_mdtest(rundir, wl="md-private"):
    """create: when the stonewall expired, what every rank had made by then over its time.  Past
    the stonewall mdtest has each lagging rank catch up to the leader alone, and in one shared
    directory that is uncontended creation at about 2.5x the shared rate (8,215 files in 1.96 s
    against 1,640/s together); the phase's own rate mixes the two by how far the ranks were
    apart, and adds the sync after it (0.22 s in one run, 1.01 s in the next).  A run whose
    ranks all finished their items before the stonewall has no stonewall line, and its phase
    rate has no catch-up in it.
    unlink: the phase's rate.  stat: the phase's rate, md-private only: in one shared directory
    each rank stats its own files, which on GFS2 made one DLM request per node in the whole
    phase and lasted under a second, a local cache figure md-private already measures."""
    res = {}
    try:
        with open(os.path.join(rundir, "mdtest.txt")) as f:
            lines = f.read().splitlines()
    except OSError:
        return res
    in_rate = False
    sw_items, sw_time = {}, None
    for ln in lines:
        m = MD_SW_ITEMS_RE.search(ln)
        if m:
            sw_items[int(m.group(1))] = int(m.group(2))
            continue
        m = MD_SW_TIME_RE.search(ln)
        if m:
            sw_time = float(m.group(1))
            continue
        if ln.startswith("SUMMARY rate"):
            in_rate = True
            continue
        if in_rate and ln.startswith("SUMMARY"):
            in_rate = False
            continue
        m = MD_RE.match(ln) if in_rate else None
        if m:
            key = {"File creation": "create", "File stat": "stat", "File removal": "unlink"}[m.group(1)]
            if key == "stat" and wl == "md-shared":
                continue
            res[key] = {"unit": "ops/s", "agg": float(m.group(2)), "per": [],
                        "p50_us": None, "p99_us": None, "max_us": None}
    if sw_items and sw_time:
        ranks = [sw_items[r] for r in sorted(sw_items)]
        res["create"] = {"unit": "ops/s (stonewall)", "agg": sum(ranks) / sw_time,
                         "per": [x / sw_time for x in ranks],
                         "p50_us": None, "p99_us": None, "max_us": None}
    return res


TREE_RE = re.compile(r"^TREE op=(\w+) host=(\S+) s=([0-9.]+)")


def m_tree(rundir):
    times = {}
    # One file per step and node, <step>.<node>: a VM name or, on the
    # physical pair, an address.
    # walk.<node> held find and ls together in result sets before the two were separate phases.
    paths = [p for step in ("untar", "rm", "walk", "find", "ls") for p in glob.glob(os.path.join(rundir, step + ".*"))]
    for p in paths:
        with open(p) as f:
            for ln in f:
                m = TREE_RE.match(ln)
                if m:
                    times.setdefault(m.group(1), []).append(float(m.group(3)))
    # The wall time of a concurrent step is its slowest node.
    return {op: {"unit": "s (slowest node)", "agg": max(v), "per": v, "p50_us": None,
                 "p99_us": None, "max_us": None} for op, v in times.items()}


# guests-<G> (wl/guests.sh): the fio phases every guest runs at once, summed over the guests.
# first_write is each guest's first write of its whole file (qcow2 cluster and filesystem extent
# allocation), kept apart from the four steady-state phases that follow it on the same blocks.
GUEST_PHASES = (("first_write", "write", "MiB/s"), ("seq_write", "write", "MiB/s"),
                ("seq_read", "read", "MiB/s"), ("rand_write", "write", "IOPS"),
                ("rand_read", "read", "IOPS"))
# The timed Proxmox operations, from timings.txt: (metric, timings.txt name, statistic).  A full
# clone is timed per guest; clone is their mean, one clone's time.  A snapshot and its deletion
# take 1-2 s, where 0.15 s of ssh and qm start-up moved one row's figure 8% from the next: they
# are timed five times (snapshot_create.<k>), a backup three times, and each reported by its
# median; a run from before that has one, which is its own median.
GUEST_TIMES = (("clone", "provision_full_clone.g", "mean"), ("boot", "boot_all_io", "one"),
               ("first_write_all", "first_write_all", "one"), ("migrate", "migrate_live", "one"),
               ("migrate_back", "migrate_back_live", "one"),
               ("migrate_gap", "migrate_max_write_gap", "one"),
               ("snapshot", "snapshot_create", "median"),
               ("snapshot_delete", "snapshot_delete", "median"),
               ("backup", "backup_vzdump", "median"))


def m_guests(rundir):
    """{metric: ...} for one guests-<G> run.  A run with no first_write phase is a linked-clone
    run from before 0.90.137: its guest I/O measured qcow2 overlay growth over a template, not a
    VM disk in use, so it is not comparable and reports nothing."""
    if not glob.glob(os.path.join(rundir, "io.g*.first_write.json")):
        return {}
    res = {}
    for ph, side, unit in GUEST_PHASES:
        agg, per, p99 = 0.0, [], []
        for f in sorted(glob.glob(os.path.join(rundir, "io.g*.%s.json" % ph))):
            try:
                with open(f) as fh:
                    txt = fh.read()
                d = json.loads(txt[txt.index("{"):])["jobs"][0][side]
            except (OSError, ValueError, KeyError, IndexError):
                continue
            v = d["bw"] / 1024.0 if unit == "MiB/s" else d["iops"]
            per.append(v)
            agg += v
            p99.append(d.get("clat_ns", {}).get("percentile", {}).get("99.000000", 0) / 1000.0)
        if per:
            res[ph] = {"unit": unit + " (all guests)", "agg": agg, "per": per,
                       "p50_us": None, "p99_us": max(p99), "max_us": None}
    times = {}
    try:
        with open(os.path.join(rundir, "timings.txt")) as fh:
            for ln in fh:
                f = ln.split()
                if len(f) == 2:
                    times[f[0]] = float(f[1])
    except (OSError, ValueError):
        pass
    for name, key, stat in GUEST_TIMES:
        if stat == "one":
            v = [times[key]] if key in times else []
        else:
            v = [t for k, t in times.items() if k == key or k.startswith(key + ".") or k.startswith(key)]
        if v:
            agg = statistics.median(v) if stat == "median" else statistics.mean(v)
            res[name] = {"unit": "s", "agg": agg, "per": v,
                         "p50_us": None, "p99_us": None, "max_us": None}
    return res


def metrics(rundir, wl):
    if wl.startswith("fio-"):
        return m_fio(rundir, wl)
    if wl in ("md-private", "md-shared"):
        return m_mdtest(rundir, wl)
    if wl.startswith("tree-"):
        return m_tree(rundir)
    if wl.startswith("guests-"):
        return m_guests(rundir)
    return {}


# gate_ok and checked_per_run: whether a run passed (harness/gate.py, shared with the integrity
# suite's report); bands.py reads them through this module.
sys.path.insert(0, os.path.join(os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__)))), "harness"))
from gate import gate_ok, checked_per_run  # noqa: E402


def collect(root, track_filter, keep_failed_metrics=False):
    cells = {}      # (track, wl, metric) -> {(row, N): [values]}
    detail = {}     # (track, wl, metric, row, N) -> list of metric dicts
    dnf = {}        # (track, wl) -> {(row, N): bound}
    failures = []
    runs = []       # one record per run, passed or not: the data file's rows
    for inv in sorted(glob.glob(os.path.join(root, "*", "*", "*n", "*"))):
        track, row, nn, stamp = inv.split(os.sep)[-4:]
        if track_filter and track != track_filter:
            continue
        n = int(nn[:-1])
        # No verdict yet: the invocation is still running (or was stopped
        # before its filesystem check), so none of its runs is a result.
        try:
            with open(os.path.join(inv, "verdict.txt")) as f:
                verdict = f.read()
        except OSError:
            if not keep_failed_metrics:
                continue
            verdict = "invocation stopped before its filesystem check"
        fs_ok = "FS_CHECK_OK" in verdict
        for rundir in sorted(glob.glob(os.path.join(inv, "*", "r*"))):
            wl = rundir.split(os.sep)[-2]
            if not is_bench(wl):
                continue
            ok, why, bound = gate_ok(rundir)
            if bound is not None:
                dnf.setdefault((track, wl), {})[(row, n)] = bound
            if not fs_ok and not checked_per_run(rundir):
                ok, why = False, "filesystem check failed: " + " ".join(verdict.split())[:160]
            rep = rundir.split(os.sep)[-1]
            mets = metrics(rundir, wl) if ok or keep_failed_metrics else {}
            host = ""
            try:
                with open(os.path.join(rundir, "host.txt")) as f:
                    host = f.read().strip()
            except OSError:
                pass
            runs.append({"track": track, "row": row, "nodes": n, "workload": wl,
                         "invocation": stamp, "run": rep, "passed": ok,
                         "reason": why or None, "dnf_bound_s": bound, "host": host or None,
                         "metrics": mets,
                         "raw": os.path.relpath(rundir, os.path.dirname(root))})
            if not ok:
                failures.append((track, row, n, wl, stamp, rep, why))
                continue
            for name, m in mets.items():
                cells.setdefault((track, wl, name), {}).setdefault((row, n), []).append(m["agg"])
                detail.setdefault((track, wl, name, row, n), []).append(m)
    return cells, detail, dnf, failures, runs


def fmt(v):
    if v is None:
        return ""
    return "{:,.0f}".format(v) if v >= 100 else "{:,.2f}".format(v)


def cell_text(wl, vals):
    s = fmt(summary(wl, vals))
    if len(vals) > 1:
        cv = statistics.pstdev(vals) / statistics.mean(vals) * 100 if statistics.mean(vals) else 0
        s += " (%s-%s, cv %.0f%%, n=%d)" % (fmt(min(vals)), fmt(max(vals)), cv, len(vals))
    return s


def guests_tables(cells, detail, dnf, emit, cell_records):
    """The Proxmox guest workloads: per track and metric one table, filesystems down (with their
    node count, since XFS runs on one node) and guest counts across, the four steady-state phases
    and first_write in the order wl/guests.sh runs them, then the Proxmox operation times."""
    order = [p for p, _, _ in GUEST_PHASES] + [t for t, _, _ in GUEST_TIMES]
    grids = {}      # (track, metric) -> {(row, n, G): [values]}
    for (track, wl, name), grid in cells.items():
        if not wl.startswith("guests-"):
            continue
        g = int(wl[len("guests-"):])
        for (row, n), vals in grid.items():
            grids.setdefault((track, name), {})[(row, n, g)] = (vals, detail[(track, wl, name, row, n)])
    dnfs = {}       # track -> {(row, n, G): bound}
    for (track, wl), d in dnf.items():
        if wl.startswith("guests-"):
            for (row, n), b in d.items():
                dnfs.setdefault(track, {})[(row, n, int(wl[len("guests-"):]))] = b
    for track in sorted({t for t, _ in grids}):
        for name in sorted({m for t, m in grids if t == track}, key=lambda m: order.index(m) if m in order else len(order)):
            grid = grids[(track, name)]
            dg = dnfs.get(track, {})
            gs = sorted({g for (_, _, g) in grid} | {g for (_, _, g) in dg})
            unit = next(iter(grid.values()))[1][0]["unit"]
            emit("\n### %s / guests / %s (%s)\n" % (track, name, unit))
            emit("| row | " + " | ".join("G=%d" % g for g in gs) + " |")
            emit("|---|" + "---:|" * len(gs))
            for row in ROWS:
                for n in sorted({n for (r, n, _) in grid if r == row} | {n for (r, n, _) in dg if r == row}):
                    out = []
                    for g in gs:
                        wl = "guests-%d" % g
                        if (row, n, g) not in grid:
                            out.append("DNF >%ds" % dg[(row, n, g)] if (row, n, g) in dg else "")
                            continue
                        vals, ds = grid[(row, n, g)]
                        txt = cell_text(wl, vals)
                        p99 = [d["p99_us"] for d in ds if d.get("p99_us") is not None]
                        if p99:
                            txt += " p99 %sus" % fmt(statistics.median(p99))
                        out.append(txt)
                        mean = statistics.mean(vals)
                        cell_records.append({
                            "track": track, "workload": wl, "metric": name, "unit": unit,
                            "row": row, "nodes": n, "guests": g, "runs": len(vals),
                            "statistic": "median", "median": summary(wl, vals),
                            "min": min(vals), "max": max(vals),
                            "cv_pct": (statistics.pstdev(vals) / mean * 100) if mean else None,
                            "scaling_efficiency_vs_2": None,
                            "p99_us_median": statistics.median(p99) if p99 else None,
                            "dnf_bound_s": None})
                    emit("| %s %dn | %s |" % (row, n, " | ".join(out)))


README_START = "<!-- cmpbench: start (written by bench/cmpbench/report.py from bench/comparison.json; edit the tool, not this table) -->"
README_END = "<!-- cmpbench: end -->"


def main():
    ap = argparse.ArgumentParser()
    here = os.path.dirname(os.path.abspath(__file__))
    bench = os.path.dirname(here)
    from state import BENCH_STATE
    ap.add_argument("--results", default=os.path.join(BENCH_STATE, "results"))
    ap.add_argument("--track")
    ap.add_argument("--csv")
    ap.add_argument("--json", nargs="?", const=os.path.join(bench, "comparison.json"),
                    help="write the data file (default bench/comparison.json)")
    ap.add_argument("--shakeout", default=os.path.join(BENCH_STATE, "shakeout"),
                    help="the harness's first runs, written to the data file as their own set")
    ap.add_argument("--readme", nargs="?", const=os.path.join(bench, "README.md"),
                    help="rewrite the tables between the cmpbench markers in bench/README.md")
    a = ap.parse_args()

    cells, detail, dnf, failures, runs = collect(a.results, a.track)
    rows_csv = []
    cell_records = []
    md = []
    def emit(*args):    # the tables go to stdout and, with --readme, into the README
        line = " ".join(str(x) for x in args)
        md.append(line)
        print(line)
    for (track, wl, name) in sorted(cells):
        if wl.startswith("guests-"):
            continue
        grid = cells[(track, wl, name)]
        dgrid = dnf.get((track, wl), {})
        ns = sorted({n for (_, n) in grid} | {n for (_, n) in dgrid})
        unit = detail[(track, wl, name) + next(iter(grid)) ][0]["unit"]
        lower_is_better = unit.startswith("s ")
        emit("\n### %s / %s / %s (%s)\n" % (track, wl, name, unit))
        emit("| row | " + " | ".join("%d node%s" % (n, "" if n == 1 else "s") for n in ns) + " |")
        emit("|---|" + "---:|" * len(ns))
        for row in ROWS:
            if not any((row, n) in grid or (row, n) in dgrid for n in ns):
                continue
            out = []
            for n in ns:
                vals = grid.get((row, n))
                if not vals:
                    if (row, n) in dgrid:
                        out.append("DNF >%ds" % dgrid[(row, n)])
                        cell_records.append({
                            "track": track, "workload": wl, "metric": name, "unit": unit,
                            "row": row, "nodes": n, "runs": 0, "median": None, "min": None,
                            "max": None, "cv_pct": None, "scaling_efficiency_vs_2": None,
                            "p99_us_median": None, "dnf_bound_s": dgrid[(row, n)]})
                    else:
                        out.append("")
                    continue
                txt = cell_text(wl, vals)
                base = grid.get((row, 2))
                eff = None
                if n > 2 and base and not lower_is_better:
                    eff = (summary(wl, vals) / summary(wl, base)) * (2.0 / n)
                    txt += " E=%.2f" % eff
                ds = detail[(track, wl, name, row, n)]
                p99 = [d["p99_us"] for d in ds if d.get("p99_us") is not None]
                if p99:
                    txt += " p99 %sus" % fmt(statistics.median(p99))
                out.append(txt)
                mean = statistics.mean(vals)
                rows_csv.append([track, wl, name, unit, row, n, summary(wl, vals),
                                 min(vals), max(vals), len(vals)])
                cell_records.append({
                    "track": track, "workload": wl, "metric": name, "unit": unit,
                    "row": row, "nodes": n, "runs": len(vals),
                    "statistic": "mean" if wl in RUNS else "median",
                    "median": summary(wl, vals), "min": min(vals), "max": max(vals),
                    "cv_pct": (statistics.pstdev(vals) / mean * 100) if mean else None,
                    "scaling_efficiency_vs_2": eff,
                    "p99_us_median": statistics.median(p99) if p99 else None,
                    "dnf_bound_s": None})
            emit("| %s | %s |" % (row, " | ".join(out)))
    guests_tables(cells, detail, dnf, emit, cell_records)
    if failures:
        emit("\n### Runs that failed their gate (no numbers shown)\n")
        for f in failures:
            emit("- %s %s %dn %s %s %s: %s" % f)
    if a.csv:
        with open(a.csv, "w", newline="") as fh:
            w = csv.writer(fh)
            w.writerow(["track", "workload", "metric", "unit", "row", "nodes", "median", "min", "max", "runs"])
            w.writerows(rows_csv)
    if a.json:
        doc = {"generated_utc": datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
               "method": "bench/README.md, 'Comparison against GFS2, OCFS2 and XFS'",
               "raw": os.path.relpath(a.results, os.path.dirname(a.json)),
               "cells": cell_records, "runs": runs}
        if a.shakeout and os.path.isdir(a.shakeout):
            _, _, _, _, sruns = collect(a.shakeout, a.track, keep_failed_metrics=True)
            doc["shakeout"] = {
                "note": ("The harness's first runs (2026-10-27, NVMe LUN, 2 nodes): one run per "
                         "workload, on a harness with defects since fixed. Never part of the cells "
                         "above. Every run's metrics are kept, passed or not. tree-walk failed on "
                         "every row because the harness compared ls -lR's line count, which is lower "
                         "than the file count on every filesystem; fio-shared-stripe was not "
                         "time-bounded. MeshXFS rows were removed: they ran a development build, "
                         "not the release users run."),
                "raw": os.path.relpath(a.shakeout, os.path.dirname(a.json)),
                "runs": sruns}
        with open(a.json, "w") as fh:
            json.dump(doc, fh, indent=1, sort_keys=False)
            fh.write("\n")
    if a.readme:
        with open(a.readme) as fh:
            text = fh.read()
        if README_START not in text or README_END not in text:
            print("report.py: %s has no cmpbench markers" % a.readme, file=sys.stderr)
            return 1
        head, rest = text.split(README_START, 1)
        _, tail = rest.split(README_END, 1)
        body = "\n".join(md).strip("\n")
        with open(a.readme, "w") as fh:
            fh.write(head + README_START + "\n" + body + "\n" + README_END + tail)
    return 0


if __name__ == "__main__":
    sys.exit(main())
