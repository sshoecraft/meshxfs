#!/usr/bin/env python3
"""bench/RESULTS.md: every published benchmark result, rebuilt from the raw data.

The page is bench/cmpbench/results_template.md with its marker lines replaced:

  <!-- results: boards -->            the release boards' MeshXFS-against-native-XFS tables
                                      (tools/bench_report.py, from data/criteria.json), inside
                                      bench_report's own marker pair, which
                                      tools/release_text_check.py checks at every release
  <!-- results: speed <track> -->     the filesystem test on <track>: per node count, an I/O
                                      table and a metadata-and-tree table, filesystems down
  <!-- results: tables <track> -->    a Proxmox track: one table per guest count
  <!-- results: runs <track> -->      when that track's runs on the page ran, on what kernel
                                      and MeshXFS package (each run's own config.txt)
  <!-- results: asof -->              the date of the newest run on the page

Each marker sits alone on its line.  The template holds the text that does not change with the
numbers; it quotes none, so a rebuild from newer runs never leaves its text disagreeing with
its tables.

Which runs count: those that passed their gate and filesystem check (report.collect), and of
those, for each track, filesystem, node count and workload, only the newest invocation's: a
cell never mixes a run of an older harness into a newer one.  SINCE drops a track's
invocations from before the harness its current rows were run on.  EXCLUDED keeps a
filesystem off the page, with a line saying why.

In every table the best value of each column is bold: highest MiB/s, IOPS or operations per
second, lowest seconds, compared as displayed.  Ties are all bold; a column where every
filesystem ties has none.

  report_page.py [--results DIR]            print the page
  report_page.py --write                    write bench/RESULTS.md
  report_page.py --check                    write it, and exit 1 if that changed it

scripts/release.sh writes it on a build and runs --check before publishing, so a release never
ships a stale page.
"""
import argparse
import datetime
import os
import re
import statistics
import sys
import zoneinfo

HERE = os.path.dirname(os.path.abspath(__file__))
BENCH = os.path.dirname(HERE)
ROOT = os.path.dirname(BENCH)
sys.path.insert(0, HERE)
sys.path.insert(0, os.path.join(ROOT, "tools"))
import report  # noqa: E402  (also puts harness/ on the path, for state)
import bench_report  # noqa: E402
from state import BENCH_STATE  # noqa: E402

TEMPLATE = os.path.join(HERE, "results_template.md")
OUT = os.path.join(BENCH, "RESULTS.md")
TZ = zoneinfo.ZoneInfo("America/Chicago")   # the owner's local time, for every date shown

LABELS = {"xfs": "XFS", "mxfs-caw": "MeshXFS CAW", "mxfs-tcp": "MeshXFS TCP",
          "gfs2": "GFS2", "ocfs2": "OCFS2", "cetrafs": "CetraFS"}
# On the Proxmox tracks XFS is mounted on one of the two hosts only.
PAIR_LABELS = dict(LABELS, xfs="XFS (pve1 only)")

# Rows kept off the page, and the line the page prints in their place, e.g.
# {"cetrafs": "CetraFS results follow once its unmount oops (cetrafs/cetrafs#8) is fixed."}, which
# held CetraFS off from 2026-11-03 until 0.9.4 ran clean at 2, 4 and 8 guests on 2026-11-05.
EXCLUDED = {}

# The MeshXFS package each track's benchmark rows run (bench/README.md, "Tracks").  A MeshXFS run
# of any other version is not on the page: the defect work runs cmpbench on the same VMs with its
# development builds, and those runs land in the same results store.
MXFS_RELEASE = {"v-sata": "0.90.138", "p-drbd": "0.90.134", "p-qnap": "0.90.134"}

# A track's invocations from before this stamp are not on the page: v-sata's rows were rerun
# on 2026-11-02 on the harness in use since (a fresh filesystem per run, every run restored
# from a saved guest); its 4-node GFS2 and OCFS2 rows of 2026-10-27 ran on the one before.
SINCE = {"v-sata": "20261102T000000Z"}

# Proxmox tracks: (metric in report.m_guests, column heading, higher is better)
GUEST_COLUMNS = (("seq_write", "Seq write MiB/s", True), ("seq_read", "Seq read MiB/s", True),
                 ("rand_write", "Rand write IOPS", True), ("rand_read", "Rand read IOPS", True),
                 ("first_write_all", "First write s", False), ("clone", "Clone s", False),
                 ("boot", "Boot s", False), ("migrate", "Migrate s", False),
                 ("snapshot", "Snapshot s", False), ("backup", "Backup s", False))

# The filesystem test: two tables per node count, (workload, metric, heading, higher is better)
SPEED_TABLES = (
    ("I/O", (("fio-own", "seq_write", "Seq write MiB/s", True),
             ("fio-own", "seq_read", "Seq read MiB/s", True),
             ("fio-own", "rand_write", "Rand write IOPS", True),
             ("fio-own", "rand_read", "Rand read IOPS", True),
             ("fio-own-buf", "rand_write_buf", "Buffered rand write IOPS", True),
             ("fio-own-buf", "rand_read_buf", "Buffered rand read IOPS", True),
             ("fio-shared-overlap", "measure_read", "Shared file read IOPS", True),
             ("fio-shared-overlap", "measure_write", "Shared file write IOPS", True),
             ("fio-shared-stripe", "measure_write", "Striped file write IOPS", True))),
    ("Metadata and trees", (("md-private", "create", "Create/s own dir", True),
                            ("md-private", "stat", "Stat/s own dir", True),
                            ("md-private", "unlink", "Unlink/s own dir", True),
                            ("md-shared", "create", "Create/s shared dir", True),
                            ("md-shared", "unlink", "Unlink/s shared dir", True),
                            ("tree-untar-rm", "untar", "Untar s", False),
                            ("tree-untar-rm", "rm", "rm -r s", False),
                            ("tree-walk", "find", "find s", False),
                            ("tree-walk", "ls", "ls -lR s", False))),
)

MARK = re.compile(r"^<!-- results: (tables|runs|speed) (\S+) -->$|^<!-- results: (asof|boards) -->$")


def shown(value, higher_is_better):
    """The value as the table prints it: whole MiB/s, IOPS and ops/s; seconds to 0.1 under 100."""
    if higher_is_better or value >= 100:
        return "{:,.0f}".format(value)
    return "{:.1f}".format(value)


def run_date(stamp):
    """An invocation stamp (20261104T014642Z) as the owner's local date."""
    t = datetime.datetime.strptime(stamp, "%Y%m%dT%H%M%SZ").replace(tzinfo=datetime.timezone.utc)
    return t.astimezone(TZ).date()


def board_tables(strict):
    """bench_report's tables.  bench_report stops when a released configuration's board holds no
    PASS (it never publishes a gap or a guess): strict (a publish) stops with it; otherwise the
    section says which configurations have no passing result, so a preview or a build still
    shows everything else."""
    import contextlib
    import io
    err = io.StringIO()
    try:
        with contextlib.redirect_stderr(err):
            return bench_report.tables().rstrip("\n")
    except SystemExit:
        sys.stderr.write(err.getvalue())
        if strict:
            raise
        return ("The release boards' results are published here once every released configuration's "
                "board holds a passing result.")


class Page:
    def __init__(self, results, strict=False):
        self.results = results
        self.strict = strict
        self.runs = {}          # track -> report.collect's run records
        self.used = []          # every run that put a number on the page
        self.pkg = {}           # invocation dir -> its MeshXFS package version
        self.noted = set()

    def track_runs(self, track):
        if track not in self.runs:
            self.runs[track] = report.collect(self.results, track)[4]
        return self.runs[track]

    def chosen(self, track, guests):
        """What the page shows for a track, per filesystem, node count and workload: the newest
        invocation that ran it (not excluded, not before SINCE), passed or not.  Returns its
        passed runs, and {(row, n, wl): "DNF" | "failed"} for a newest invocation none of whose
        runs passed: an older pass never stands in for a newer failure.  A passed run with no
        numbers (a guests run of the linked-clone harness) counts as not having run."""
        cand = [r for r in self.track_runs(track)
                if r["row"] not in EXCLUDED and r["invocation"] >= SINCE.get(track, "")
                and r["workload"].startswith("guests-") == guests
                and (r["metrics"] or not r["passed"]) and self.release_ok(track, r)]
        newest = {}
        for r in cand:
            k = (r["row"], r["nodes"], r["workload"])
            newest[k] = max(newest.get(k, ""), r["invocation"])
        mine = [r for r in cand if r["invocation"] == newest[(r["row"], r["nodes"], r["workload"])]]
        out = [r for r in mine if r["passed"]]
        have = {(r["row"], r["nodes"], r["workload"]) for r in out}
        missing = {}
        for r in mine:
            k = (r["row"], r["nodes"], r["workload"])
            if k not in have:
                missing[k] = "DNF" if r["dnf_bound_s"] is not None or missing.get(k) == "DNF" else "failed"
                print("report_page.py: %s %s %dn %s %s: %s" % (track, k[0], k[1], k[2], r["invocation"],
                                                             (r["reason"] or "")[:140]), file=sys.stderr)
        self.used += mine
        return out, missing

    def release_ok(self, track, run):
        """False for a MeshXFS run whose package is not the track's MXFS_RELEASE (read from its
        own config.txt); every other row passes."""
        if not run["row"].startswith("mxfs") or track not in MXFS_RELEASE:
            return True
        inv = os.path.join(os.path.dirname(self.results), os.path.dirname(os.path.dirname(run["raw"])))
        if inv not in self.pkg:
            self.pkg[inv] = None
            try:
                with open(os.path.join(inv, "config.txt"), errors="replace") as f:
                    m = re.search(r"^PACKAGE .*\bmxfs=(\S+)", f.read(), re.M)
                    self.pkg[inv] = m.group(1) if m else None
            except OSError:
                pass
        if self.pkg[inv] != MXFS_RELEASE[track]:
            if inv not in self.noted:
                self.noted.add(inv)
                print("report_page.py: %s left out: MeshXFS %s, not %s" % (inv, self.pkg[inv], MXFS_RELEASE[track]),
                      file=sys.stderr)
            return False
        return True

    def excluded_note(self, track):
        lines = [why for row, why in EXCLUDED.items() if any(r["row"] == row for r in self.track_runs(track))]
        return "\n\n".join(lines)

    def disk_settings(self, run):
        """What a guests run set on its guests' disks that differs from Proxmox's default (aio,
        format), read from its own Proxmox log, for the row's label."""
        try:
            with open(os.path.join(os.path.dirname(self.results), run["raw"], "pve.log"), errors="replace") as f:
                txt = f.read()
        except OSError:
            return ()
        out = []
        aio = set(re.findall(r"\baio=(\w+)", txt))
        if aio:
            out.append("aio=" + "/".join(sorted(aio)))
        if re.search(r"\bfmt=raw\b", txt):
            out.append("raw disks")
        return tuple(out)

    @staticmethod
    def table(rows, columns, grid, labels):
        """One Markdown table: rows down, columns across, the best of each column bold."""
        def num(s):
            try:
                return float(s.replace(",", ""))
            except ValueError:      # empty, DNF, failed
                return None
        best = {}
        for i, (_, _, hib) in enumerate(columns):
            have = {k: num(grid[k][i]) for k in rows if num(grid[k][i]) is not None}
            if len(have) > 1 and len(set(have.values())) > 1:
                top = max(have.values()) if hib else min(have.values())
                best[i] = {k for k, v in have.items() if v == top}
        out = ["| Filesystem | " + " | ".join(h for _, h, _ in columns) + " |",
               "| --- |" + " ---: |" * len(columns)]
        for k in rows:
            cells = ["**%s**" % v if num(v) is not None and k in best.get(i, ()) else v for i, v in enumerate(grid[k])]
            out.append("| %s | %s |" % (labels[k], " | ".join(cells)))
        return out

    def guests(self, track):
        runs, missing = self.chosen(track, guests=True)
        cells, labels = {}, {}
        for r in runs:
            g = int(r["workload"][len("guests-"):])
            key = (r["row"], r["nodes"])
            for metric, m in r["metrics"].items():
                cells.setdefault((g, ) + key, {}).setdefault(metric, []).append(m["agg"])
            extra = self.disk_settings(r)
            labels[key] = PAIR_LABELS.get(r["row"], r["row"]) + (" (%s)" % ", ".join(extra) if extra else "")
        marks = {}          # (G, row, n) -> DNF | failed
        for (row, n, wl), why in missing.items():
            marks[(int(wl[len("guests-"):]), row, n)] = why
            labels.setdefault((row, n), PAIR_LABELS.get(row, row))
        if not cells and not marks:
            return "No runs on this track yet."
        keys = set(cells) | set(marks)
        order = [(row, n) for row in report.ROWS for n in sorted({k[2] for k in keys if k[1] == row})]
        cols = [(h, None, hib) for _, h, hib in GUEST_COLUMNS]
        out = []
        for g in sorted({k[0] for k in keys}):
            rows = [k for k in order if (g, ) + k in keys]
            grid = {k: ([shown(statistics.median(cells[(g, ) + k][m]), hib) if m in cells[(g, ) + k] else ""
                         for m, _, hib in GUEST_COLUMNS] if (g, ) + k in cells
                        else [marks[(g, ) + k]] * len(GUEST_COLUMNS)) for k in rows}
            out += ["#### %d guests" % g, ""] + self.table(rows, [(None, h, hib) for h, _, hib in cols], grid, labels) + [""]
        note = self.excluded_note(track)
        return "\n".join(out + ([note] if note else [])).rstrip("\n")

    def speed(self, track):
        runs, missing = self.chosen(track, guests=False)
        vals = {}           # (row, n, wl, metric) -> [values]
        for r in runs:
            for metric, m in r["metrics"].items():
                vals.setdefault((r["row"], r["nodes"], r["workload"], metric), []).append(m["agg"])
        if not vals and not missing:
            return "No runs on this track yet."
        present = {k[:3] for k in vals} | set(missing)      # (row, n, wl) that ran
        out = []
        counts = sorted({k[1] for k in present})
        # XFS's 1-node row is the reference inside every larger node count's tables, so it gets no
        # section of its own unless nothing else ran
        for n in [c for c in counts if c > 1] or counts:
            out += ["### %d node%s" % (n, "" if n == 1 else "s"), ""]
            for title, columns in SPEED_TABLES:
                # XFS has one node: it is the 1-node reference beside every node count's table
                rows = [(row, rn) for row in report.ROWS for rn in sorted({k[1] for k in present if k[0] == row})
                        if (rn == n or (row == "xfs" and rn == 1 and n > 1))
                        and any((row, rn, wl) in present for wl, _, _, _ in columns)]
                if not rows:
                    continue
                grid = {k: [shown(report.summary(wl, vals[k + (wl, m)]), hib) if k + (wl, m) in vals
                            else missing.get(k + (wl, ), "") for wl, m, _, hib in columns] for k in rows}
                labels = {k: LABELS.get(k[0], k[0]) + (" (1 node)" if k[1] == 1 and n > 1 else "") for k in rows}
                out += ["#### %s" % title, ""] + self.table(rows, [(None, h, hib) for _, _, h, hib in columns],
                                                            grid, labels) + [""]
        note = self.excluded_note(track)
        return "\n".join(out + ([note] if note else [])).rstrip("\n")

    def runs_line(self, track):
        """When the track's runs on the page ran, and the kernel and MeshXFS package they ran."""
        runs = [r for r in self.used if r["track"] == track]
        if not runs:
            return ""
        dates = sorted(run_date(r["invocation"]) for r in runs)
        kernels, packages = set(), set()
        names = {"mxfs": "MeshXFS", "cetrafs-dkms": "CetraFS"}     # one name per product
        for inv in sorted({os.path.join(os.path.dirname(self.results), os.path.dirname(os.path.dirname(r["raw"])))
                           for r in runs}):
            try:
                with open(os.path.join(inv, "config.txt"), errors="replace") as f:
                    for ln in f:
                        if ln.startswith("KERNEL "):
                            kernels.add(ln.split()[1])
                        elif ln.startswith("PACKAGE "):
                            for w in ln.split()[1:]:
                                p, _, v = w.partition("=")
                                if p in names and v:
                                    packages.add("%s %s" % (names[p], v))
            except OSError:
                pass
        span = dates[0].isoformat() if dates[0] == dates[-1] else "%s to %s" % (dates[0], dates[-1])
        parts = ["Runs: %s" % span]
        if kernels:
            parts.append("kernel " + ", ".join(sorted(kernels)))
        if packages:
            parts.append(", ".join(sorted(packages)))
        return "*" + " · ".join(parts) + "*"

    def render(self):
        with open(TEMPLATE) as f:
            lines = f.read().splitlines()
        out, asof_at = [], []
        # Every section first, the as-of line last: it is the newest run that reached the page.
        for ln in lines:
            m = MARK.match(ln.strip())
            if not m:
                out.append(ln)
            elif m.group(3) == "asof":
                asof_at.append(len(out))
                out.append("")
            elif m.group(3) == "boards":
                out.append(bench_report.START + "\n" + board_tables(self.strict) + "\n" + bench_report.END)
            elif m.group(1) == "tables":
                out.append(self.guests(m.group(2)))
            elif m.group(1) == "speed":
                out.append(self.speed(m.group(2)))
            else:
                out.append(ln.strip())      # a runs marker, filled once every section is in
        # runs lines need self.used, which the sections above filled
        final = []
        for ln in out:
            m = MARK.match(ln.strip()) if ln.startswith("<!-- results: runs") else None
            final.append(self.runs_line(m.group(2)) if m else ln)
        newest = max((run_date(r["invocation"]) for r in self.used), default=None)
        for i in asof_at:
            final[i] = ("*Results as of %s. Generated from the raw runs and the release boards by "
                        "`bench/cmpbench/report_page.py`; edit `bench/cmpbench/results_template.md`, "
                        "not this file.*" % (newest.isoformat() if newest else "no runs"))
        return "\n".join(final).rstrip("\n") + "\n"


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--results", default=os.path.join(BENCH_STATE, "results"))
    ap.add_argument("--write", action="store_true", help="write bench/RESULTS.md")
    ap.add_argument("--check", action="store_true",
                    help="write bench/RESULTS.md and exit 1 if that changed it")
    a = ap.parse_args()
    if not os.path.isdir(a.results):
        print("report_page.py: no benchmark results at %s" % a.results, file=sys.stderr)
        return 2
    try:
        text = Page(a.results, strict=a.check).render()
    except SystemExit:
        print("report_page.py: the release boards are not publishable (above); nothing written", file=sys.stderr)
        return 1
    if not (a.write or a.check):
        sys.stdout.write(text)
        return 0
    try:
        with open(OUT) as f:
            old = f.read()
    except OSError:
        old = None
    if old != text:
        with open(OUT, "w") as f:
            f.write(text)
    if a.check and old != text:
        print("report_page.py: %s was %s; it is rewritten now" % (OUT, "missing" if old is None else "stale"),
              file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
