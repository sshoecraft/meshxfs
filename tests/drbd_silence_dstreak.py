#!/usr/bin/env python3
"""drbd_silence_dstreak.py <dfs_evidence_dir> [node ...]

Reads a tests/drbd_fio_silence_lap.sh evidence directory (kmsg_<node>.txt carrying
tests/drbd_silence_probe.sh's DFS-TICK / DFS-D records, fio-N.out per row) and prints,
per fio_perf row and per node:
  - the row's verdict and wall (from fio-N.out);
  - the row's phases in the node's uptime clock.  tests/suite/fio_perf.sh runs each of its
    four workloads (seq_write_1m, seq_read_1m, rand_write_4k, rand_read_4k) in its own
    subshell, FIO_PASSES + 1 times, each pass preceded by `sync; echo 3 > drop_caches`,
    and the kernel logs every drop_caches as 'bash (<pid>): drop_caches: 3'.  So one pid
    is one workload, the gaps between its lines are its passes (sync + fio), and a row is
    a run of drop_caches lines with no gap over ROW_GAP_S (60) -- rows are ~60 s apart
    (run.sh's setup between rows).  The print is ratelimited, so a pass can be missing;
  - the longest time each task stayed in D state across consecutive probe ticks (the
    probe's loop period is ~1-3 s, so a streak is "first tick seen in D" to "last tick
    seen in D" plus one period: the lower bound of one stalled operation it can see),
    the top few with the stack at the start of the run, flagged when it reaches the
    release stall limit (data/release_policy.json stall_limit_s, or D_STALL_S);
  - D samples per row by blocking site (the first recognisable wait in the stack), so
    where failing rows spent blocked time can be set against passing rows;
  - from the probe's DFS-DR / DFS-DS records (drbd_threads below): each DRBD thread's
    longest non-S run, run-delay rate and total per row (the asender answers PingAck),
    the cpu-steal jump, pe/ua/ap and TCP memory, and the backing disk's read and write
    await per row from its /sys/block stat counters.
"""
import collections
import glob
import json
import os
import re
import sys

ROW_GAP_S = 60.0
TOP = 3
WORKLOADS = ["seqW", "seqR", "randW", "randR"]
SITES = [
    ("drbd_al_md_sync", "_drbd_md_sync_page_io"),
    ("drbd_wait_ee", "_drbd_wait_ee_list_empty"),
    ("wbt_wait", "wbt_wait"),
    ("tauth_page_read", "tauth_page_re"),
    ("drbd_cas_serve", "mxfs_drbd_cas_serve"),
    ("drbd_unit_write", "mxfs_drbd_unit_write"),
    ("ioq_admit", "mxfs_ioq_admit_one"),
    ("dlm_open_protect", "mxfs_dlm_open_protect"),
    ("xfs_log_force", "xlog_wait"),
    ("xfs_ilock", "xfs_ilock"),
    ("balance_dirty", "balance_dirty_pages"),
    ("iomap_dio", "iomap_dio_rw"),
    ("blkdev_issue_flush", "blkdev_issue_flush"),
    ("sync_inodes", "sync_inodes_sb"),
    ("drop_caches", "drop_pagecache_sb"),
    ("folio_wait", "folio_wait"),
    ("submit_bio_wait", "submit_bio_wait"),
    ("io_schedule", "io_schedule"),
]


def site_of(stack):
    for name, pat in SITES:
        if pat in stack:
            return name
    return "other:" + stack.split("<", 1)[0]


def stamp(line):
    m = re.match(r"\[\s*(\d+\.\d+)\]", line)
    return float(m.group(1)) if m else None


def rows_of(ev):
    rows = []
    files = glob.glob(os.path.join(ev, "fio-*.out"))
    for f in sorted(files, key=lambda p: int(re.search(r"fio-(\d+)\.out$", p).group(1))):
        n = int(re.search(r"fio-(\d+)\.out$", f).group(1))
        verdict, wall = "none", ""
        for line in open(f, errors="replace"):
            m = re.match(r"\s+(PASS|FAIL|FLAKY|SKIP)\s+fio_perf\s.*\[(\d+s/\d+s)\]\s*$", line)
            if m:
                verdict, wall = m.group(1), m.group(2)
        rows.append((n, verdict, wall))
    return rows


def analyse(ev, node, rows, stall_s):
    path = os.path.join(ev, "kmsg_%s.txt" % node)
    ticks, dsamp, drops = [], [], []
    for line in open(path, errors="replace"):
        if "DFS-TICK" in line:
            t = stamp(line)
            if t is not None:
                ticks.append(t)
        elif " DFS-D " in line:
            m = re.search(r"DFS-D \S+ \S+ (\d+) (\S+) (.*)$", line)
            if m and ticks:
                dsamp.append((len(ticks) - 1, int(m.group(1)), m.group(2), m.group(3).strip()))
        elif "drop_caches:" in line:
            m = re.search(r"\((\d+)\): drop_caches:", line)
            t = stamp(line)
            if m and t is not None:
                drops.append((t, int(m.group(1))))
    # rows: runs of drop_caches lines with no gap over ROW_GAP_S
    segs = []
    for t, pid in drops:
        if not segs or t - segs[-1][-1][0] > ROW_GAP_S:
            segs.append([])
        segs[-1].append((t, pid))
    period = (ticks[-1] - ticks[0]) / (len(ticks) - 1) if len(ticks) > 1 else 1.0
    print("== %s: %d ticks (mean period %.2fs), %d D samples, %d drop_caches lines, %d rows found"
          " (fio-N.out rows: %d)" % (node, len(ticks), period, len(dsamp), len(drops), len(segs),
                                      len(rows)))
    if len(segs) != len(rows):
        print("   row count mismatch: rows are matched in order; read with care")
    # row of each tick: from a row's first drop_caches to the next row's first
    bounds = [s[0][0] for s in segs]

    def row_at(t):
        r = -1
        for i, b in enumerate(bounds):
            if t >= b - 5:
                r = i
        return r
    tick_row = [row_at(t) for t in ticks]
    per_row_sites = collections.defaultdict(collections.Counter)
    by_pid = collections.defaultdict(list)
    for ti, pid, comm, stk in dsamp:
        per_row_sites[tick_row[ti]][site_of(stk)] += 1
        by_pid[pid].append((ti, comm, stk))
    streaks = collections.defaultdict(list)
    worst = None
    for pid, smp in by_pid.items():
        smp.sort()
        run = [smp[0]]
        for s in smp[1:] + [None]:
            if s is not None and s[0] == run[-1][0] + 1:
                run.append(s)
                continue
            secs = ticks[run[-1][0]] - ticks[run[0][0]] + period
            rec = (secs, len(run), pid, run[0][1], ticks[run[0][0]], run[0][2])
            streaks[tick_row[run[0][0]]].append(rec)
            if worst is None or rec[0] > worst[0]:
                worst = rec + (tick_row[run[0][0]],)
            if s is not None:
                run = [s]
    for idx, seg in enumerate(segs):
        n, verdict, wall = rows[idx] if idx < len(rows) else (idx + 1, "?", "")
        pids = []
        for t, pid in seg:
            if pid not in pids:
                pids.append(pid)
        phases = []
        for k, pid in enumerate(pids):
            ts = [t for t, p in seg if p == pid]
            nxt = [t for t, p in seg if p == pids[k + 1]][0] if k + 1 < len(pids) else None
            passes = ["%.1f" % (b - a) for a, b in zip(ts, ts[1:])]
            tail = ("+%.1f" % (nxt - ts[-1])) if nxt is not None else "+?"
            name = WORKLOADS[k] if k < len(WORKLOADS) else "w%d" % k
            phases.append("%s[%d]=%s%s" % (name, len(ts), "/".join(passes), tail))
        top = sorted(streaks[idx], reverse=True)[:TOP]
        nd = sum(per_row_sites[idx].values())
        print("  fio-%-2d %-4s %-9s up=%.0f first->last drop %.0fs D_samples=%d longest_D=%.1fs"
              % (n, verdict, wall, seg[0][0], seg[-1][0] - seg[0][0], nd, top[0][0] if top else 0))
        print("         phases (s between drop_caches; +tail to next workload): %s" % " ".join(phases))
        print("         sites: %s" % ", ".join("%s=%d" % kv for kv in per_row_sites[idx].most_common(8)))
        for secs, cnt, pid, comm, ts, stk in top:
            flag = "  <== reaches the %ds stall limit" % stall_s if secs >= stall_s else ""
            print("         %5.1fs (%d ticks) pid=%d %s at up=%.0f: %s%s"
                  % (secs, cnt, pid, comm, ts, stk[:200], flag))
    if worst:
        secs, cnt, pid, comm, ts, stk, r = worst
        print("  worst D streak on %s: %.1fs (%d ticks) pid=%d %s at up=%.0f (row index %d): %s"
              % (node, secs, cnt, pid, comm, ts, r, stk[:400]))
    drbd_threads(path, node, bounds)


def drbd_threads(path, node, bounds):
    """DFS-DR / DFS-DS records (tests/drbd_silence_probe.sh): per row, each DRBD thread's
    longest run of consecutive non-S samples, its worst run-delay rate between two
    consecutive samples (schedstat run-delay delta / wall delta: the fraction of that
    interval it was runnable but not on a CPU) and its run-delay total in the row; and from
    DFS-DS the worst cpu-steal jump between consecutive samples, the max pe/ua/ap and the
    max TCP 'mem' pages.  The asender (drbd_a_*) is the thread that answers PingAck."""
    dr = collections.defaultdict(list)   # comm -> [(t, state, rd, stack)]
    ds = []                              # (t, steal, pe, ua, ap, tcpmem)
    for line in open(path, errors="replace"):
        if " DFS-DR " in line:
            m = re.search(r"DFS-DR \S+ \S+ \d+ (\S) (\S+) rd=(\d+) ?(.*)$", line)
            t = stamp(line)
            if m and t is not None:
                dr[m.group(2)].append((t, m.group(1), int(m.group(3)), m.group(4).strip()))
        elif " DFS-DS " in line:
            t = stamp(line)
            st = re.search(r"steal=(\d+)", line)
            if t is None or not st:
                continue
            q = {k: int(v) for k, v in re.findall(r"\b(pe|ua|ap):(\d+)", line)}
            mem = re.search(r"\bmem (\d+)\]", line)
            b = re.search(r"bst=\[([\d ]+)\]", line)
            bst = [int(x) for x in b.group(1).split()] if b else None
            ds.append((t, int(st.group(1)), q.get("pe", 0), q.get("ua", 0), q.get("ap", 0),
                       int(mem.group(1)) if mem else 0, bst))
    if not dr and not ds:
        print("  (no DFS-DR/DFS-DS records on %s)" % node)
        return

    def row_at(t):
        r = -1
        for i, b in enumerate(bounds):
            if t >= b - 5:
                r = i
        return r
    print("  DRBD threads on %s (per row: longest non-S run / worst run-delay rate / run-delay"
          " total; DFS-DS: worst steal jump, max pe/ua/ap, max tcp mem)" % node)
    nrows = len(bounds)
    for comm in sorted(dr):
        smp = dr[comm]
        per = collections.defaultdict(lambda: [0.0, None, 0.0, 0.0])  # run_s, run_stack, rate, rd_total
        run0 = None
        for i, (t, s, rd, stk) in enumerate(smp):
            r = row_at(t)
            if s != "S":
                if run0 is None:
                    run0 = i
                secs = t - smp[run0][0]
                rr = row_at(smp[run0][0])
                if secs > per[rr][0] or per[rr][1] is None:
                    per[rr][0], per[rr][1] = secs, smp[run0][1] + " " + smp[run0][3][:120]
            else:
                run0 = None
            if i:
                pt, _, prd, _ = smp[i - 1]
                if t > pt and rd >= prd:
                    rate = (rd - prd) / 1e9 / (t - pt)
                    per[r][2] = max(per[r][2], rate)
                    per[r][3] += (rd - prd) / 1e9
        line = []
        for r in range(nrows):
            p = per.get(r)
            line.append("fio-%d %.1fs/%.2f/%.2fs" % (r + 1, p[0], p[2], p[3]) if p
                        else "fio-%d -" % (r + 1))
        worst_r = max(per, key=lambda k: per[k][0]) if per else None
        print("    %-14s %s" % (comm, "  ".join(line)))
        if worst_r is not None and per[worst_r][1]:
            print("    %-14s worst non-S run %.1fs (row index %d) starting: %s"
                  % ("", per[worst_r][0], worst_r, per[worst_r][1]))
    if ds:
        per = collections.defaultdict(lambda: [0, 0, 0, 0, 0])
        # backing disk (bst = /sys/block/<dev>/stat): per row, reads/writes completed and their ticks
        # (ms), summed over consecutive samples, so await = ticks / completions; and the worst
        # one-interval write await with at least 8 writes completed in it
        io = collections.defaultdict(lambda: [0, 0, 0, 0, 0.0])  # rd_n, rd_ms, wr_n, wr_ms, worst_w
        for i, (t, stl, pe, ua, ap, mem, bst) in enumerate(ds):
            r = row_at(t)
            p = per[r]
            if i:
                p[0] = max(p[0], stl - ds[i - 1][1])
                prev = ds[i - 1][6]
                if bst and prev and len(bst) >= 8 and len(prev) >= 8 and bst[0] >= prev[0] and bst[4] >= prev[4]:
                    q = io[r]
                    dr, drt, dw, dwt = bst[0] - prev[0], bst[3] - prev[3], bst[4] - prev[4], bst[7] - prev[7]
                    q[0] += dr
                    q[1] += drt
                    q[2] += dw
                    q[3] += dwt
                    if dw >= 8:
                        q[4] = max(q[4], dwt / dw)
            p[1], p[2], p[3], p[4] = max(p[1], pe), max(p[2], ua), max(p[3], ap), max(p[4], mem)
        print("    %-14s %s" % ("DFS-DS", "  ".join(
            "fio-%d steal+%d pe%d ua%d ap%d mem%d" % ((r + 1,) + tuple(per[r]))
            for r in range(nrows) if r in per)))
        if io:
            print("    %-14s %s" % ("backing await", "  ".join(
                "fio-%d r=%.1fms(%d) w=%.1fms(%d) wworst=%.0fms" % (
                    r + 1, io[r][1] / io[r][0] if io[r][0] else 0, io[r][0],
                    io[r][3] / io[r][2] if io[r][2] else 0, io[r][2], io[r][4])
                for r in range(nrows) if r in io)))
        else:
            print("    %-14s no bst= in DFS-DS (probe before the backing-disk counters)" % "backing await")


def main():
    if len(sys.argv) < 2:
        print(__doc__)
        return 2
    ev = sys.argv[1]
    nodes = sys.argv[2:] or sorted(
        re.sub(r"^kmsg_|\.txt$", "", os.path.basename(p))
        for p in glob.glob(os.path.join(ev, "kmsg_*.txt"))
        if not os.path.basename(p).startswith("kmsg_follow_"))
    here = os.path.dirname(os.path.abspath(__file__))
    stall_s = int(os.environ.get("D_STALL_S") or json.load(
        open(os.path.join(here, "..", "data", "release_policy.json")))["stall_limit_s"])
    rows = rows_of(ev)
    for node in nodes:
        analyse(ev, node, rows, stall_s)
    return 0


if __name__ == "__main__":
    sys.exit(main())
