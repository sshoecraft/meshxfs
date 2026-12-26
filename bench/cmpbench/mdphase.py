#!/usr/bin/env python3
"""What every node and the drive did in each mdtest phase of one md-* run.

wl/md.sh has mdtest run node/mdsnap.sh on every rank before each phase, and runs it once more
on every node after mdtest, so each node's mdsnap.<node> file holds one line per phase start
plus an end line; a phase is the difference between consecutive lines.  The phases are the ones
the run's mdtest command line asked for, in mdtest's order (create, stat, read, unlink).  (Runs
recorded with a line after each phase too, tagged post, are paired pre/post.)  For every phase
this prints, per node: the phase's span on that node, its device reads and writes and their
mean latencies (read latency only in runs recorded since mdsnap.sh took read_ms), the node's
CPU time over all its vCPUs (likewise), and on GFS2 the DLM requests it made per lock type;
then, when a
hostdisk.py file is given, what the drive under the LUN did over the phase's window (first
node's start to last node's end).

  bench/cmpbench/mdphase.py <run-dir> [hostdisk-file|-] [kvmstat-file]
                              kvmstat-file: samples from bench/cmpbench/kvmstat.py; each phase
                              then also shows every guest's EPT mappings and exit/halt rates
                              over the phase's window
  bench/cmpbench/mdphase.py series <run-dir> <hostdisk-file> [step_s]
                              the drive's reads, writes and mean latency every step_s
                              (default 4) across the run, offsets from the first phase's start,
                              each phase's start and end marked

<run-dir> is one workload run (.../md-shared/r<k>/).
"""
import glob
import os
import re
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import kvmstat  # noqa: E402

PHASES = ("create", "stat", "unlink")


def phase_names(rdir):
    """The phases the run's mdtest command line asked for, in the order mdtest runs them."""
    try:
        with open(os.path.join(rdir, "mdtest.txt")) as f:
            cmd = next((ln for ln in f if ln.startswith("Command line used")), "")
    except OSError:
        cmd = ""
    flags = set(re.findall(r"'(-[A-Za-z])'", cmd))
    names = [n for flag, n in (("-C", "create"), ("-T", "stat"), ("-E", "read"), ("-r", "unlink"))
             if flag in flags]
    return tuple(names) or PHASES


def parse(path):
    rows = []
    for line in open(path):
        p = line.split()
        if len(p) < 3 or p[0] not in ("pre", "post", "end"):
            continue
        d = {"tag": p[0], "host": p[1], "t": float(p[2])}
        for kv in p[3:]:
            k, _, v = kv.partition("=")
            if k in ("rank_cpus", "rank_cpu"):
                d["at"] = d.get("at", "") + f"{k}={v} "
            elif v.lstrip("-").isdigit():
                d[k] = int(v)
        rows.append(d)
    return rows


def pairs(rows):
    if any(r["tag"] == "post" for r in rows):
        out, pre = [], None
        for r in rows:
            if r["tag"] == "pre":
                pre = r
            elif r["tag"] == "post" and pre is not None:
                out.append((pre, r))
                pre = None
        return out
    return list(zip(rows, rows[1:]))


def host_rows(path):
    rows = []
    for line in open(path):
        p = line.split()
        if len(p) < 2:
            continue
        d = {"t": float(p[0])}
        for kv in p[1:]:
            k, _, v = kv.partition("=")
            d[k] = int(v)
        rows.append(d)
    return rows


def series(rdir, hfile, step):
    marks = []
    names = phase_names(rdir)
    for f in sorted(glob.glob(os.path.join(rdir, "mdsnap.*"))):
        for i, (a, b) in enumerate(pairs(parse(f))):
            name = names[i] if i < len(names) else f"phase{i + 1}"
            marks += [(a["t"], f"{name} start {a['host']}"), (b["t"], f"{name} end {b['host']}")]
    if not marks:
        sys.exit(f"MDPHASE_FAIL: no mdsnap.<node> pre/post lines in {rdir}")
    marks.sort()
    t0, t1 = marks[0][0], marks[-1][0]
    rows = [r for r in host_rows(hfile) if t0 - step <= r["t"] <= t1 + step]
    for t, what in marks:
        print(f"mark +{t - t0:7.1f}s {what}")
    i = 0
    while i < len(rows):
        j = next((k for k in range(i + 1, len(rows)) if rows[k]["t"] >= rows[i]["t"] + step), None)
        if j is None:
            break
        x, y = rows[i], rows[j]
        rd, wr = y["reads"] - x["reads"], y["writes"] - x["writes"]
        rl = (y["read_ms"] - x["read_ms"]) / rd * 1000 if rd else 0
        wl = (y["write_ms"] - x["write_ms"]) / wr * 1000 if wr else 0
        print(f"+{x['t'] - t0:7.1f}s reads={rd:6d} read_lat={rl:5.0f}us writes={wr:6d} "
              f"write_lat={wl:5.0f}us")
        i = j


def host_window(path, t0, t1):
    rows = host_rows(path)
    a = next((r for r in rows if r["t"] >= t0), None)
    b = next((r for r in rows if r["t"] >= t1), rows[-1] if rows else None)
    if a is None or b is None or b["t"] <= a["t"]:
        return "drive: no samples over this window"
    d = {k: b[k] - a[k] for k in ("reads", "writes", "read_ms", "write_ms", "flushes", "io_ms")}
    span = b["t"] - a["t"]
    rl = d["read_ms"] / d["reads"] * 1000 if d["reads"] else 0
    wl = d["write_ms"] / d["writes"] * 1000 if d["writes"] else 0
    return (f"drive {span:6.1f}s reads={d['reads']} writes={d['writes']} read_lat={rl:.0f}us "
            f"write_lat={wl:.0f}us flushes={d['flushes']} busy={d['io_ms'] / span / 10:.0f}%")


def main():
    if sys.argv[1:2] == ["series"] and len(sys.argv) in (4, 5):
        series(sys.argv[2], sys.argv[3], float(sys.argv[4]) if len(sys.argv) == 5 else 4.0)
        return
    if len(sys.argv) not in (2, 3, 4):
        sys.exit(__doc__)
    rdir = sys.argv[1]
    hfile = sys.argv[2] if len(sys.argv) >= 3 and sys.argv[2] != "-" else None
    kfile = sys.argv[3] if len(sys.argv) == 4 else None
    nodes = {}
    for f in sorted(glob.glob(os.path.join(rdir, "mdsnap.*"))):
        ps = pairs(parse(f))
        if ps:
            nodes[f.rsplit(".", 1)[1]] = ps
    if not nodes:
        sys.exit(f"MDPHASE_FAIL: no mdsnap.<node> pre/post lines in {rdir}")
    nphase = max(len(v) for v in nodes.values())
    names = phase_names(rdir)
    for i in range(nphase):
        name = names[i] if i < len(names) else f"phase{i + 1}"
        spans = [v[i] for v in nodes.values() if i < len(v)]
        t0 = min(p[0]["t"] for p in spans)
        t1 = max(p[1]["t"] for p in spans)
        print(f"== {name}  {t1 - t0:.2f}s")
        for n, v in nodes.items():
            if i >= len(v):
                continue
            a, b = v[i]
            keys = [k for k in b if k not in ("tag", "host", "t", "at") and k in a]
            dd = {k: b[k] - a[k] for k in keys}
            wlat = dd.get("write_ms", 0) / dd["writes"] * 1000 if dd.get("writes") else 0
            # read_ms and the cpu_* ticks are in lines recorded since they were added
            rlat = (f"read_lat={dd['read_ms'] / dd['reads'] * 1000:.0f}us "
                    if "read_ms" in dd and dd.get("reads") else "")
            cpu = (f"cpu user={dd['cpu_user'] / 100:.2f}s sys={dd['cpu_sys'] / 100:.2f}s "
                   f"steal={dd['cpu_steal'] / 100:.2f}s " if "cpu_sys" in dd else "")
            dlm = " ".join(f"{k}={dd[k]}" for k in keys
                           if k not in ("reads", "read_ms", "writes", "write_ms", "cpu_user",
                                        "cpu_sys", "cpu_steal") and dd[k])
            print(f"   {n:8s} {b['t'] - a['t']:7.2f}s reads={dd.get('reads', 0)} {rlat}"
                  f"writes={dd.get('writes', 0)} write_lat={wlat:.0f}us {cpu}dlm: {dlm} "
                  f"{a.get('at', '')}")
        if hfile:
            print("   " + host_window(hfile, t0, t1))
        if kfile:
            sys.stdout.flush()
            try:
                kvmstat.window(kfile, t0, t1)
            except SystemExit as e:
                print(f"   {e}")


if __name__ == "__main__":
    main()
