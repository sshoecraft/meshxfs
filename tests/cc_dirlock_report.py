#!/usr/bin/env python3
"""
cc_dirlock_report.py <run-dir> [dir-ino]

Offline attribution of crash_consistency's create phases from a kept run
directory (kernlog_test*.gz, as run.sh keeps under MXFS_KEEP_ARTIFACTS=1).
Nothing touches a node; it reads only the named directory's kernlogs.

For each node, the create phases are cut from its own mxfs-CCph marks:
  datawrite = barrier-ready-done .. datawrite-done (50 x dd oflag=sync)
  md5write  = datawrite-done     .. md5write-done  (50 x shell redirect)
A phase whose closing mark is absent ends at the log's last line (the kill).

Inside each phase, on the shared directory's inode only, it accounts:
  P483-DIRTENURE  creates per tenure (K), tenure wall, gap between tenures
  P138-ACQ        acquire elapsed by mode (3 = PR, 5 = EX)
  P138-BAST       release duration and its unlock-CAS term (su)
  P381-UNLK-CONTEND  unlock CAS retries / backoff sleeps
  v5_bast         BAST deliveries by requested mode
  P132-CREATE     per-create split, when create_cost_ms was armed
and prints per-phase fleet distributions plus a per-node table.

The directory inode defaults to the parent named by the most P483-DIRTENURE
lines inside the datawrite phases (the run's .crash_consistency directory).
dmesg -T stamps are 1 s resolution; phase walls are therefore +-1 s.
"""
import sys, os, re, glob, gzip, statistics
from datetime import datetime

TS = re.compile(r"^\[(\w{3} \w{3}\s+\d+ \d\d:\d\d:\d\d \d{4})\]")
CCPH = re.compile(r"mxfs-CCph rank=(\d+) PHASE=(\S+)")
KV = re.compile(r"(\w+)=(-?\d+)")


def ts_of(line):
    m = TS.match(line)
    if not m:
        return None
    return datetime.strptime(m.group(1), "%a %b %d %H:%M:%S %Y").timestamp()


def kv(line):
    return {k: int(v) for k, v in KV.findall(line)}


def pct(vals, p):
    if not vals:
        return None
    s = sorted(vals)
    k = (len(s) - 1) * p / 100.0
    f = int(k)
    c = min(f + 1, len(s) - 1)
    return s[f] + (s[c] - s[f]) * (k - f)


def dist(vals):
    if not vals:
        return "n=0"
    return "n=%d p50=%s p90=%s max=%s sum=%s" % (
        len(vals), round(pct(vals, 50), 1), round(pct(vals, 90), 1),
        max(vals), sum(vals))


def load(path):
    with gzip.open(path, "rt", errors="replace") as f:
        return f.read().splitlines()


def phases_of(lines):
    """Return {phase: (start_idx, end_idx)} for this node's last cc run.
    With WHOLE=1 in the environment the whole log is one phase ("whole"),
    for a row other than crash_consistency (dir-ino must then be given)."""
    if os.environ.get("WHOLE") == "1":
        return {"whole": (0, len(lines) - 1, True)}
    marks = {}
    for i, ln in enumerate(lines):
        m = CCPH.search(ln)
        if m:
            if m.group(2) == "start":
                marks = {}
            marks[m.group(2)] = i
    out = {}
    last = len(lines) - 1
    if "barrier-ready-done" in marks:
        a = marks["barrier-ready-done"]
        b = marks.get("datawrite-done", last)
        out["datawrite"] = (a, b, "datawrite-done" in marks)
        if "datawrite-done" in marks:
            c = marks.get("md5write-done", last)
            out["md5write"] = (b, c, "md5write-done" in marks)
    return out


def main():
    if len(sys.argv) < 2:
        print(__doc__, file=sys.stderr)
        sys.exit(2)
    rd = sys.argv[1]
    files = sorted(glob.glob(os.path.join(rd, "kernlog_test*.gz")),
                   key=lambda p: int(re.search(r"test(\d+)", p).group(1)))
    if not files:
        print("no kernlog_test*.gz in %s" % rd, file=sys.stderr)
        sys.exit(2)
    nodes = {}
    for p in files:
        node = re.search(r"(test\d+)", p).group(1)
        lines = load(p)
        nodes[node] = (lines, phases_of(lines))

    ino = sys.argv[2] if len(sys.argv) > 2 else None
    if ino is None:
        cnt = {}
        for node, (lines, ph) in nodes.items():
            if "datawrite" not in ph:
                continue
            a, b, _ = ph["datawrite"]
            for ln in lines[a:b + 1]:
                if "P483-DIRTENURE" in ln:
                    m = re.search(r"parent=(\d+)", ln)
                    if m:
                        cnt[m.group(1)] = cnt.get(m.group(1), 0) + 1
        if not cnt:
            print("no P483-DIRTENURE in any datawrite phase; pass dir-ino",
                  file=sys.stderr)
            sys.exit(2)
        ino = max(cnt, key=cnt.get)
    tag = "ino=%s " % ino
    print("run-dir %s  shared dir ino %s  nodes %d" % (rd, ino, len(nodes)))

    for phase in (("whole",) if os.environ.get("WHOLE") == "1"
                  else ("datawrite", "md5write")):
        F = {k: [] for k in ("K", "twall", "gap", "acq_pr", "acq_ex",
                             "bast_dur", "bast_su", "unlk_retries",
                             "unlk_sleep", "unlk_wall", "p132_tot")}
        bast_modes = {}
        p132_terms = {}
        reload_callers = {}
        refresh_why = {}
        adopt_cnt = {"same": 0, "differs": 0}
        last_src = {}
        dscan_ctr = {}
        rows = []
        for node, (lines, ph) in nodes.items():
            if phase not in ph:
                rows.append((node, None))
                continue
            a, b, closed = ph[phase]
            t0, t1 = ts_of(lines[a]), ts_of(lines[b])
            n = {"K": [], "acq_ex": [], "acq_pr": [], "bast": 0, "su": [],
                 "unlk": 0, "unlk_sleep": 0}
            for ln in lines[a:b + 1]:
                if "P483-DIRTENURE" in ln and ("parent=%s " % ino) in ln:
                    d = kv(ln)
                    n["K"].append(d["creates"])
                    F["K"].append(d["creates"])
                    F["twall"].append(d["wall_ms"])
                    F["gap"].append(d["gap_ms"])
                elif tag not in ln:
                    continue
                elif "P138-ACQ " in ln:
                    d = kv(ln)
                    if d.get("mode") == 5:
                        F["acq_ex"].append(d["elapsed_ms"])
                        n["acq_ex"].append(d["elapsed_ms"])
                    elif d.get("mode") == 3:
                        F["acq_pr"].append(d["elapsed_ms"])
                        n["acq_pr"].append(d["elapsed_ms"])
                elif "P138-BAST " in ln:
                    d = kv(ln)
                    F["bast_dur"].append(d["dur_us"] // 1000)
                    F["bast_su"].append(d.get("su", 0) // 1000)
                    n["bast"] += 1
                    n["su"].append(d.get("su", 0) // 1000)
                elif "P381-UNLK-CONTEND" in ln:
                    d = kv(ln)
                    F["unlk_retries"].append(d["retries"])
                    F["unlk_sleep"].append(d["sleep_ms"])
                    F["unlk_wall"].append(d["wall_ms"])
                    n["unlk"] += 1
                    n["unlk_sleep"] += d["sleep_ms"]
                elif "v5_bast:" in ln:
                    d = kv(ln)
                    bast_modes[d.get("mode")] = bast_modes.get(d.get("mode"), 0) + 1
            for ln in lines[a:b + 1]:
                if "P132-CREATE" in ln and ("parent=%s " % ino) in ln:
                    d = kv(ln)
                    if "total_ms" in d:
                        F["p132_tot"].append(d["total_ms"])
                    # in-tenure = the dir grant was already held (dlk_ms <= 2);
                    # the first create of a tenure carries the rotation wait
                    side = "in" if d.get("dlk_ms", 0) <= 2 else "first"
                    for k, v in d.items():
                        if k.endswith("_ms") or k in ("lkp_rd", "lkp_fua"):
                            p132_terms.setdefault((side, k), []).append(v)
                elif "P-RELOAD-CALLER" in ln and tag in ln:
                    m = re.search(r"caller=(\S+)", ln)
                    c = re.sub(r"\+0x[0-9a-f]+/0x[0-9a-f]+", "", m.group(1)) if m else "?"
                    src = kv(ln).get("src")
                    reload_callers[(c, src)] = reload_callers.get((c, src), 0) + 1
                    last_src[node] = src
                elif "PW-ADOPT" in ln and tag in ln:
                    d = dict(re.findall(r"(\w+)=(-?\d+)", ln))
                    same = (d.get("incore_fmt") == d.get("disk_fmt") and
                            d.get("incore_nx") == d.get("disk_nx") and
                            d.get("incore_size") == d.get("disk_size"))
                    adopt_cnt["same" if same else "differs"] += 1
                    k = "src%s_%s" % (last_src.get(node), "same" if same else "differs")
                    adopt_cnt[k] = adopt_cnt.get(k, 0) + 1
                elif "P-DIRFAST-REFRESH-WHY" in ln and tag in ln:
                    m = re.search(r"why=(\S+)", ln)
                    w = m.group(1) if m else "?"
                    refresh_why[w] = refresh_why.get(w, 0) + 1
                elif "P-DSCAN-HELD-EX-SKIP" in ln and tag in ln:
                    d = kv(ln)
                    dscan_ctr.setdefault(node, []).append((d.get("skips", 0), d.get("scans", 0)))
            rows.append((node, dict(wall=(t1 - t0) if t0 and t1 else None,
                                    closed=closed, **n)))

        print("\n=== phase %s ===" % phase)
        walls = [r["wall"] for _, r in rows if r and r["wall"] is not None]
        print("phase wall s: %s" % dist(walls))
        print("P483 tenures K (creates/tenure): %s" % dist(F["K"]))
        print("P483 tenure wall ms (incl. first create's wait): %s" % dist(F["twall"]))
        print("P483 gap ms between a node's tenures: %s" % dist(F["gap"]))
        print("P138-ACQ EX elapsed ms: %s" % dist(F["acq_ex"]))
        print("P138-ACQ PR elapsed ms: %s" % dist(F["acq_pr"]))
        print("P138-BAST release ms: %s" % dist(F["bast_dur"]))
        print("P138-BAST unlock-CAS su ms: %s" % dist(F["bast_su"]))
        print("P381 unlock contend: retries %s" % dist(F["unlk_retries"]))
        print("P381 unlock contend: sleep ms %s" % dist(F["unlk_sleep"]))
        print("P381 unlock contend: wall ms %s" % dist(F["unlk_wall"]))
        print("v5_bast deliveries by mode: %s" % dict(sorted(
            bast_modes.items(), key=lambda x: (x[0] is None, x[0]))))
        if p132_terms:
            print("P132-CREATE terms (in = dlk_ms <= 2, grant already held; first = carried the rotation wait):")
            for k in sorted(p132_terms):
                print("  %-5s %-11s %s" % (k[0], k[1], dist(p132_terms[k])))
        else:
            print("P132-CREATE: none (create_cost_ms not armed)")
        if reload_callers:
            print("P-RELOAD-CALLER census (caller, stale src): count")
            for (c, s), n in sorted(reload_callers.items(), key=lambda x: -x[1]):
                print("  %6d  %s src=%s" % (n, c, s))
        else:
            print("P-RELOAD-CALLER: none (instrument absent or watch_ino not on this dir)")
        print("PW-ADOPT (watched dir): in-core fmt/nx/size == disk %d, differs %d" % (
            adopt_cnt["same"], adopt_cnt["differs"]))
        by_src = {k: v for k, v in adopt_cnt.items() if k.startswith("src")}
        if by_src:
            print("PW-ADOPT by the stale src of the reload before it (P-RELOAD-CALLER): %s" % dict(sorted(by_src.items())))
        if refresh_why:
            print("P-DIRFAST-REFRESH-WHY census (setter that armed the cached-EX stale refresh): %s" % dict(
                sorted(refresh_why.items(), key=lambda x: -x[1])))
        else:
            print("P-DIRFAST-REFRESH-WHY: none in this phase")
        if dscan_ctr:
            sk = sum(v[-1][0] - v[0][0] for v in dscan_ctr.values())
            sc = sum(v[-1][1] - v[0][1] for v in dscan_ctr.values())
            print("P-DSCAN-HELD-EX-SKIP: %d nodes printed; module-counter deltas between each node's first and last line in this phase: skips=%d held-EX scans=%d (ratelimited lines; the deltas are the counters, not line counts)" % (len(dscan_ctr), sk, sc))
        else:
            print("P-DSCAN-HELD-EX-SKIP: none in this phase")
        print("per node: wall_s closed tenures creates_in_tenures ex_acq ex_acq_sum_ms pr_acq releases unlk_contend unlk_sleep_ms")
        for node, r in rows:
            if r is None:
                print("  %-7s (phase not reached)" % node)
                continue
            print("  %-7s %5s %d %3d %4d %4d %7d %4d %4d %4d %6d" % (
                node, r["wall"], 1 if r["closed"] else 0, len(r["K"]),
                sum(r["K"]), len(r["acq_ex"]), sum(r["acq_ex"]),
                len(r["acq_pr"]), r["bast"], r["unlk"], r["unlk_sleep"]))


if __name__ == "__main__":
    main()
