#!/usr/bin/env python3
"""Grade a lun_inflight_gate control/fix lap queue (lapq_lig*) row by row.

Reads the queue file to find each sustained_io line (arm F when the line loads
lun_inflight_gate=1, else C), its read-back file (the fleet_set_params line before
it) and its post read-back file (the one after it), the lap console for the row
line and the kept run directory, then every node's kept kernlog.

Windows, as lapq_lig3's READ (amended) defines them:
  incarnation  from the node's last module-load banner ('MXFS with security
               attributes') before the row marker, to the row marker
  row          from the node's last MXFS_SUSTAINED_IO_ marker to the end of the
               kept ring (the ring is pulled right after the row)

Prints raw per-node numbers and a per-row summary; it does not write anything.
usage: tests/lig_lap_grade.py /mxfs/evidence/lapq_lig3.queue [--nodes]
"""
import gzip
import os
import re
import sys

EVD = "/mxfs/evidence"

RX_LOAD = re.compile(r"MXFS with security attributes")
RX_MARK = re.compile(r"MXFS_SUSTAINED_IO_\d+_\d+")
RX_SLOW = re.compile(r"P-HB-SLOW slot=\d+ write_ms=(\d+) lockwait_ms=(\d+) rc=(-?\d+)")
RX_GAP = re.compile(r"P-HB-ISSUE-GAP slot=\d+ gap_ms=(\d+) lease_ms=(\d+) anchored=\d+ max_ms=(\d+)")
RX_SUSP = re.compile(r"P290-AUTH-SUSPENDED")
RX_P290 = re.compile(r"P290-AUTH-(SUSPENDED|WITHDRAW\b|CLOSED|HB-STOP)")
RX_HBFAIL = re.compile(r"heartbeat write failed: -110")
RX_ARMED = re.compile(r"P-LUN-IOQ-ARMED minor=\d+ inflight_kib=(\d+) inflight_reqs=\d+ max_kib=(\d+) target_ms=(\d+)")
RX_REFUSED = re.compile(r"P-(LUN|DRBD)-IOQ-REFUSED")
RX_DONE = re.compile(r"P-(?:LUN|DRBD)-IOQ-DONE.*")
RX_LEASE = re.compile(r"disklock: authority lease (\d+) ms")
RX_BLOCKED = re.compile(r"blocked for more than")
RX_TP = re.compile(r"(write|read)=(\d+)MiB/s\(rc=(-?\d+),clat_max=(\d+)ms\)")
RX_ROW = re.compile(r"^\s*(PASS|FAIL)\s+sustained_io\s+\(nodes_pass=(\d+)/(\d+).*?wms_max=([\d.]+).*?\[(\d+)s/(\d+)s\]")


def parse_queue(path):
    label = os.path.basename(path)[len("lapq_"):-len(".queue")]
    lines = []
    for raw in open(path):
        s = raw.strip()
        if not s or s.startswith("#"):
            continue
        lines.append(s)
    rows = []
    counts = {"C": 0, "F": 0}
    for i, s in enumerate(lines):
        if "--pool sustained_io" not in s:
            continue
        # the fix arm is any line that switches a fix on; C runs the defaults
        arm = "F" if any(sw in s for sw in FIX_SWITCHES) else "C"
        counts[arm] += 1
        pre = lines[i - 1] if i > 0 else ""
        post = lines[i + 1] if i + 1 < len(lines) else ""
        rb = pre.split()[-3] if "fleet_set_params" in pre else None
        pf = post.split()[-3] if "fleet_set_params" in post else None
        x = re.search(r'MXFS_EXTRA_MODARGS="([^"]*)"', s)
        mod = dict(t.split("=", 1) for t in (x.group(1).split() if x else []) if "=" in t)
        rows.append({"lap": i + 1, "arm": arm, "n": counts[arm], "readback": rb, "post": pf,
                     "modargs": mod})
    # what each read-back must show: the line's own modargs, and the default
    # (0) for a switch another arm sets and this one does not
    switched = {k for r in rows for k in r["modargs"] if k in SWITCH_DEFAULTS}
    for r in rows:
        want = dict(r["modargs"])
        for k in switched:
            want.setdefault(k, SWITCH_DEFAULTS[k])
        r["want"] = want
    return label, rows


FIX_SWITCHES = ("lun_inflight_gate=1", "pr_poll_spread=1", "dl_sweep_slot_reads=1",
                "dl_hb_nap_deadline_clamp=1")
SWITCH_DEFAULTS = {"lun_inflight_gate": "0", "pr_poll_spread": "0", "dl_sweep_slot_reads": "0",
                   "dl_hb_nap_deadline_clamp": "0"}
# --arm-switch NAME=VAL: only that switch decides the arm (F when the line sets
# it, C otherwise), for a queue whose rows all carry an earlier fix switch as
# part of the base (lapq_hnc1: dl_sweep_slot_reads=1 in every row)
for a in sys.argv:
    if a.startswith("--arm-switch="):
        FIX_SWITCHES = (a.split("=", 1)[1],)


def read_kv(path):
    out = {}
    if not path or not os.path.exists(path):
        return out
    for raw in open(path):
        f = raw.split()
        if not f:
            continue
        d = {"rc": None}
        for t in f[1:]:
            if "=" in t:
                k, v = t.split("=", 1)
                d[k] = v
        out[f[0]] = d
    return out


def grade_node(kpath):
    with gzip.open(kpath, "rt", errors="replace") as fh:
        lines = fh.readlines()
    marks = [i for i, l in enumerate(lines) if RX_MARK.search(l)]
    r = {"marker": bool(marks)}
    if not marks:
        return r
    m = marks[-1]
    loads = [i for i in range(m) if RX_LOAD.search(lines[i])]
    inc0 = loads[-1] if loads else 0
    r["loaded"] = bool(loads)
    inc = lines[inc0:m]
    row = lines[m:]
    whole = lines[inc0:]
    r["armed"] = [RX_ARMED.search(l).groups() for l in inc if RX_ARMED.search(l)]
    r["lease"] = sorted({int(x.group(1)) for x in (RX_LEASE.search(l) for l in inc) if x}
                        | {int(x.group(2)) for x in (RX_GAP.search(l) for l in whole) if x})
    r["dbg_live"] = any(RX_SLOW.search(l) for l in whole)
    slows = [tuple(int(v) for v in x.groups()) for x in (RX_SLOW.search(l) for l in row) if x]
    gaps = [tuple(int(v) for v in x.groups()) for x in (RX_GAP.search(l) for l in row) if x]
    r["susp"] = sum(1 for l in row if RX_SUSP.search(l))
    r["p290"] = sum(1 for l in row if RX_P290.search(l))
    r["cap"] = sum(1 for w, lw, rc in slows if w >= 2000 or rc == -110) + \
        sum(1 for l in row if RX_HBFAIL.search(l))
    r["beat_max"] = max((w + lw for w, lw, rc in slows), default=None)
    r["slow_n"] = len(slows)
    r["gap_print_max"] = max((mx for g, ls, mx in gaps), default=None)
    r["refused"] = sum(1 for l in whole if RX_REFUSED.search(l))
    r["blocked"] = sum(1 for l in row if RX_BLOCKED.search(l))
    # DONE lines printed in this ring before the marker belong to the previous
    # incarnation (printed at its unmount, before this prep's module load)
    r["done_prev"] = [RX_DONE.search(l).group(0) for l in lines[:inc0] if RX_DONE.search(l)][-1:]
    # event times (s after the marker): beats over 1900 ms or timed out, and suspensions
    t0 = stamp(lines[m])
    ev = []
    for l in row:
        t = stamp(l)
        if t is None or t0 is None:
            continue
        x = RX_SLOW.search(l)
        if x and (int(x.group(1)) + int(x.group(2)) >= 1900 or int(x.group(3)) == -110):
            ev.append((t - t0, "cap" if int(x.group(3)) == -110 or int(x.group(1)) >= 2000 else "slow"))
        elif RX_SUSP.search(l):
            ev.append((t - t0, "susp"))
        elif RX_TBLSLOW.search(l):
            # a whole heartbeat-table read (32 KiB, the fence-retry sweep's
            # when dl_sweep_slot_reads=0) that took >= 1 s, stamped at its end
            ev.append((t - t0, "tbl"))
    r["events"] = ev
    r["sweep_abandon"] = sum(1 for l in row if "P-SWEEP-IO-ABANDON " in l or "P-SWEEP-IO-BUSY " in l)
    # SCSI PR IN issued by this node in the row (SCST executes PERSISTENT
    # RESERVE IN serialized: it drains the LUN and holds every later command)
    r["prin"] = []
    r["prin_ms"] = []
    r["prin_noms"] = 0
    for l in row:
        x = RX_PRIN.search(l)
        if not x or stamp(l) is None or t0 is None:
            continue
        r["prin"].append(stamp(l) - t0)
        if x.group(1):
            r["prin_ms"].append(int(x.group(1)))
        else:
            r["prin_noms"] += 1
    return r


RX_PRIN = re.compile(r"scsipr: read_keys on '[^']*': \d+ keys(?: ms=(\d+))?")
RX_TBLSLOW = re.compile(r"P-FUA-READ-SLOW lba=\d+ len=32768 ")
RX_STAMP = re.compile(r"^\[\w{3} (\w{3}) +(\d+) (\d+):(\d+):(\d+) (\d+)\]")


def stamp(line):
    x = RX_STAMP.search(line)
    if not x:
        return None
    return int(x.group(3)) * 3600 + int(x.group(4)) * 60 + int(x.group(5))


def tp(rawpath):
    out = {}
    if os.path.exists(rawpath):
        for x in RX_TP.finditer(open(rawpath, errors="replace").read()):
            out[x.group(1)] = (int(x.group(2)), int(x.group(3)), int(x.group(4)))
    return out


def main():
    qpath = sys.argv[1]
    show_nodes = "--nodes" in sys.argv
    label, rows = parse_queue(qpath)
    results = []
    for row in rows:
        con = f"{EVD}/lapq_{label}_{row['lap']}.console"
        text = open(con, errors="replace").read() if os.path.exists(con) else ""
        rl = None
        for l in text.splitlines():
            x = RX_ROW.search(l)
            if x:
                rl = x.groups()
        rd = re.findall(r"run_sustained_io_[0-9TZ]+-pool16-\d+", text)
        rdir = f"{EVD}/{rd[-1]}" if rd else None
        rb = read_kv(row["readback"])
        po = read_kv(row["post"])
        nodes = sorted(rb.keys() | po.keys(), key=lambda s: int(re.sub(r"\D", "", s) or 0))
        res = {"row": row, "rowline": rl, "rdir": rdir, "nodes": {}}
        for n in nodes:
            kp = f"{rdir}/kernlog_{n}.gz" if rdir else None
            g = grade_node(kp) if kp and os.path.exists(kp) else {"marker": False, "nolog": True}
            g["tp"] = tp(f"{rdir}/{n}.raw") if rdir else {}
            g["rb"] = rb.get(n, {})
            g["po"] = po.get(n, {})
            pg = g["po"].get("dl_hb_issue_gap_max_ms")
            g["post_gap"] = int(pg) if pg is not None and pg.isdigit() and g["po"].get("rc") == "0" else None
            # margin as the amended READ defines it
            unproven = []
            if g["post_gap"] is None:
                unproven.append("post-read")
            gp = g.get("gap_print_max")
            gap = max(x for x in (gp, g["post_gap"]) if x is not None) if (gp or g["post_gap"]) else 4000
            if g.get("beat_max") is not None:
                beat = g["beat_max"]
            elif g.get("dbg_live"):
                beat = 1000
            else:
                beat = 1000
                unproven.append("no-debug-line")
            if g.get("lease") != [8000]:
                unproven.append(f"lease={g.get('lease')}")
            g["margin_sum"] = gap + beat
            g["unproven"] = unproven
            res["nodes"][n] = g
        results.append(res)

    for res in results:
        row = res["row"]
        ns = res["nodes"]
        arm = row["arm"]
        bad_valid = []
        for n, g in ns.items():
            if not g.get("marker"):
                bad_valid.append(f"{n}:no-marker")
            rbv = g["rb"]
            if rbv.get("ver") != g["po"].get("ver") or not rbv.get("ver"):
                bad_valid.append(f"{n}:ver")
            want = row["want"]
            for src, d in (("rb", rbv), ("post", g["po"])):
                bad = [k for k, v in want.items() if d.get(k) != v]
                if bad:
                    bad_valid.append(f"{n}:{src}-knobs:{','.join(bad)}")
            na = len(g.get("armed", []))
            gated = want.get("lun_inflight_gate") == "1"
            if gated and (na != 1 or g["armed"][0] != (want.get("lun_inflight_kb"),
                                                        want.get("lun_inflight_max_kb"),
                                                        want.get("lun_inflight_target_ms"))):
                bad_valid.append(f"{n}:armed={g.get('armed')}")
            if not gated and na != 0:
                bad_valid.append(f"{n}:armed-ungated={na}")
            if g.get("lease") != [8000]:
                bad_valid.append(f"{n}:lease={g.get('lease')}")
        vers = sorted({g["rb"].get("ver") for g in ns.values()})
        wsum = sum(g["tp"].get("write", (0,))[0] for g in ns.values())
        rsum = sum(g["tp"].get("read", (0,))[0] for g in ns.values())
        fio_bad = [n for n, g in ns.items() if any(v[1] != 0 for v in g["tp"].values()) or len(g["tp"]) != 2]
        susp = sum(g.get("susp", 0) for g in ns.values())
        susp_nodes = sum(1 for g in ns.values() if g.get("susp"))
        cap = sum(g.get("cap", 0) for g in ns.values())
        cap_nodes = sorted(n for n, g in ns.items() if g.get("cap"))
        worst = max(ns.items(), key=lambda kv: kv[1]["margin_sum"])
        over = sorted(n for n, g in ns.items() if g["margin_sum"] > 6500)
        unp = sorted(f"{n}:{','.join(g['unproven'])}" for n, g in ns.items() if g["unproven"])
        refused = sum(g.get("refused", 0) for g in ns.values())
        blocked = sum(g.get("blocked", 0) for g in ns.values())
        clat_w = max((g["tp"].get("write", (0, 0, 0))[2] for g in ns.values()), default=0)
        clat_r = max((g["tp"].get("read", (0, 0, 0))[2] for g in ns.values()), default=0)
        beat_max = max((g.get("beat_max") or 0 for g in ns.values()), default=0)
        slow_n = sum(g.get("slow_n", 0) for g in ns.values())
        gp_max = max((g.get("gap_print_max") or 0 for g in ns.values()), default=0)
        post_max = max((g["post_gap"] or 0 for g in ns.values()), default=0)
        rl = res["rowline"]
        print(f"{arm}{row['n']} lap{row['lap']} row={rl[0] if rl else 'NONE'} nodes_pass={rl[1] if rl else '?'}/{rl[2] if rl else '?'} "
              f"wall={rl[4] if rl else '?'}s/{rl[5] if rl else '?'}s sda_wms_max={rl[3] if rl else '?'} ver={','.join(v or '-' for v in vers)}")
        print(f"   valid_problems={len(bad_valid)} {' '.join(bad_valid[:12])}")
        print(f"   susp={susp} on {susp_nodes} nodes; cap_hits={cap} on {cap_nodes}; p_hb_slow_in_row={slow_n} beat_max(lockwait+write)={beat_max}; "
              f"gap_print_max={gp_max} post_gap_max={post_max}")
        print(f"   margin worst={worst[0]} sum={worst[1]['margin_sum']} (<=6500 needed); nodes over 6500: {len(over)} {' '.join(over)}; unproven: {' '.join(unp) or 'none'}")
        print(f"   agg write={wsum} read={rsum} MiB/s; fio_bad={fio_bad}; clat_max w={clat_w} r={clat_r} ms; refused={refused} blocked={blocked}")
        # ARMED-EVIDENCE of a PR IN schedule switch (pr_poll_spread), fail
        # closed: the burst count is only evidence when every node's PR IN is
        # visible in the row.  A node with no 'read_keys ... ms=' line in its
        # row window means the instrument (or the ring) did not capture it, and
        # "no second with >= 4 nodes" would then be vacuous, so the row is
        # VACUOUS, never "spread".  C needs >= 1 second with >= 8 nodes (the
        # control's schedule in force); S needs no second with >= 8 -- the
        # burst signature itself.  A lower S limit would fail a working
        # spread: adjacent slots' self-checks sit 375 ms apart, a fire lands
        # up to one death-worker pass (500 ms + work) late, and the elected
        # maintainer's unphased 5 s audit adds a node, so a second can hold ~5.
        if any(k == "pr_poll_spread" for k in row["want"]):
            prin_by_sec = {}
            for n, g in ns.items():
                for t in g.get("prin", []):
                    prin_by_sec.setdefault(t, set()).add(n)
            no_ms = sorted(n for n, g in ns.items() if not g.get("prin_ms") or g.get("prin_noms"))
            peak = max((len(s) for s in prin_by_sec.values()), default=0)
            spread_on = row["want"].get("pr_poll_spread") == "1"
            if not ns or no_ms:
                av = f"VACUOUS (a read_keys line without ms=, or none, in the row on {len(no_ms)} node(s): {' '.join(no_ms)})"
            elif spread_on:
                av = "ARMED" if peak < 8 else f"INVALID (a second with {peak} nodes reading keys: the spread did not act)"
            else:
                av = "ARMED" if peak >= 8 else f"INVALID (no second with >= 8 nodes reading keys, peak {peak}: no burst to compare)"
            print(f"   armed_evidence={av} prin_peak_nodes_per_second={peak} nodes_with_ms={len(ns) - len(no_ms)}/{len(ns)}")
        # ARMED-EVIDENCE of the sweep switch (dl_sweep_slot_reads), from the post
        # read-back's since-load counters (each arm has its own prep, so its own
        # module load): every node's sweep ran (dl_sweep_table_reads_n > 0), and
        # slot read commands were issued on every F node and on no C node.  A
        # node without both counters in its post read-back makes the row VACUOUS.
        if any(k == "dl_sweep_slot_reads" for k in row["want"]):
            on = row["want"].get("dl_sweep_slot_reads") == "1"
            miss, bad = [], []
            for n, g in ns.items():
                po = g["po"]
                tr, sr = po.get("dl_sweep_table_reads_n"), po.get("dl_sweep_slot_reads_n")
                if po.get("rc") != "0" or not (tr or "").isdigit() or not (sr or "").isdigit():
                    miss.append(n)
                    continue
                if int(tr) == 0 or (on and int(sr) == 0) or (not on and int(sr) != 0):
                    bad.append(f"{n}:table={tr},slot={sr}")
            if not ns or miss:
                av = f"VACUOUS (no sweep counters in the post read-back on {len(miss)} node(s): {' '.join(miss)})"
            elif bad:
                av = f"INVALID ({' '.join(bad[:8])})"
            else:
                av = "ARMED"
            sab = sum(g.get("sweep_abandon", 0) for g in ns.values())
            print(f"   armed_evidence={av} sweep_io_abandon_or_busy_lines={sab}")
        # ARMED-EVIDENCE of the nap clamp (dl_hb_nap_deadline_clamp), from the post
        # read-back's since-load counters, fail closed: every node must report
        # dl_hb_nap_clamped_n; an F row needs a clamped nap on at least one node
        # (the clamp acted), a C row none anywhere (the switch was off).
        if any(k == "dl_hb_nap_deadline_clamp" for k in row["want"]):
            on = row["want"].get("dl_hb_nap_deadline_clamp") == "1"
            miss, per = [], {}
            for n, g in ns.items():
                po = g["po"]
                c, f = po.get("dl_hb_nap_clamped_n"), po.get("dl_hb_nap_clamp_floor_n")
                if po.get("rc") != "0" or not (c or "").isdigit() or not (f or "").isdigit():
                    miss.append(n)
                    continue
                per[n] = (int(c), int(f))
            tot = sum(c for c, f in per.values())
            flo = sum(f for c, f in per.values())
            nodes_on = sum(1 for c, f in per.values() if c)
            if not ns or miss:
                av = f"VACUOUS (no clamp counters in the post read-back on {len(miss)} node(s): {' '.join(miss)})"
            elif on and tot == 0:
                av = "INVALID (switch on, no nap clamped on any node: the clamp never acted)"
            elif not on and tot != 0:
                av = f"INVALID (switch off, {tot} naps clamped)"
            else:
                av = "ARMED"
            print(f"   armed_evidence={av} naps_clamped={tot} on {nodes_on} nodes, at_floor={flo}")
        dones = [g["done_prev"][0] for g in ns.values() if g.get("done_prev")]
        if dones:
            print(f"   prev-incarnation DONE lines in this ring: {len(dones)}; e.g. {dones[0][:220]}")
        if "--timeline" in sys.argv:
            # seconds after the marker -> distinct nodes with an event in that second
            # (prep write ~0-10 s, then seq_write 60 s, then seq_read 60 s, barrier-aligned)
            bins = {}
            for n, g in ns.items():
                for t, kind in g.get("events", []):
                    bins.setdefault(t, {}).setdefault(kind, set()).add(n)
            line = " ".join(f"+{t}s:" + ",".join(f"{k}{len(v)}" for k, v in sorted(kd.items()))
                            for t, kd in sorted(bins.items()))
            print(f"   timeline {line}")
            # fleet PR IN bursts: seconds in which >= 8 nodes logged a PR IN
            pb = {}
            for n, g in ns.items():
                for t in g.get("prin", []):
                    pb.setdefault(t, set()).add(n)
            bursts = sorted(t for t, s in pb.items() if len(s) >= 8)
            print("   prin_bursts " + " ".join(f"+{t}s:{len(pb[t])}" for t in bursts))
            ms = sorted(v for g in ns.values() for v in g.get("prin_ms", []))
            print(f"   prin_max_nodes_in_one_second={max((len(s) for s in pb.values()), default=0)} "
                  f"read_keys_ms n={len(ms)} median={ms[len(ms) // 2] if ms else '-'} max={ms[-1] if ms else '-'}")
            # cap-hit clusters (>= 2 nodes within 2 s) and whether each starts
            # 0-6 s after a burst
            caps = sorted({t for g in ns.values() for t, kind in g.get("events", []) if kind == "cap"})
            clusters = []
            for t in caps:
                nodes = {n for n, g in ns.items() for tt, kind in g.get("events", [])
                         if kind == "cap" and t <= tt <= t + 2}
                if len(nodes) >= 2 and not (clusters and t - clusters[-1][0] <= 2):
                    clusters.append((t, len(nodes)))
            follow = sum(1 for t, k in clusters if any(0 <= t - b <= 6 for b in bursts))
            big = [(t, k) for t, k in clusters if k >= 4]
            big_follow = sum(1 for t, k in big if any(0 <= t - b <= 6 for b in bursts))
            print(f"   cap_clusters={len(clusters)} {' '.join(f'+{t}s:{k}' for t, k in clusters)} "
                  f"following_a_burst={follow}; clusters_of_4plus={len(big)} following_a_burst={big_follow}")
            # lapq_fsr1's MECHANISM: a >= 4-node cluster with slow 32 KiB table
            # reads ('tbl', stamped at their end) on >= 4 nodes within -2..+6 s
            tbl_secs = sorted({t for g in ns.values() for t, kind in g.get("events", []) if kind == "tbl"})
            with_tbl = []
            for t, k in big:
                tn = {n for n, g in ns.items() for tt, kind in g.get("events", [])
                      if kind == "tbl" and t - 2 <= tt <= t + 6}
                with_tbl.append(f"+{t}s:{len(tn)}")
            n_tbl4 = sum(1 for s in with_tbl if int(s.split(":")[1]) >= 4)
            print(f"   tbl_events={sum(1 for g in ns.values() for t, kind in g.get('events', []) if kind == 'tbl')} "
                  f"seconds={' '.join(f'+{t}' for t in tbl_secs)}; clusters_of_4plus_with_tbl_on_4plus_nodes={n_tbl4}/{len(big)} "
                  f"{' '.join(with_tbl)}")
            # each event second: the nearest burst at or before it (lag s), and
            # the number of bursts in the 6 s before it
            evs = sorted(bins)
            lags = []
            for t in evs:
                prior = [b for b in bursts if 0 <= t - b <= 6]
                lags.append(f"+{t}s:" + (f"lag{t - max(prior)}/n{len(prior)}" if prior else "none"))
            print("   event_vs_burst " + " ".join(lags))
        if show_nodes:
            for n, g in ns.items():
                print(f"     {n} susp={g.get('susp')} cap={g.get('cap')} beat_max={g.get('beat_max')} slow_n={g.get('slow_n')} "
                      f"gap_print={g.get('gap_print_max')} post_gap={g['post_gap']} margin={g['margin_sum']} "
                      f"armed={len(g.get('armed', []))} lease={g.get('lease')} dbg={g.get('dbg_live')} tp={g['tp']}")
    for arm in ("C", "F"):
        rs = [r for r in results if r["row"]["arm"] == arm]
        w = [sum(g["tp"].get("write", (0,))[0] for g in r["nodes"].values()) for r in rs]
        rd = [sum(g["tp"].get("read", (0,))[0] for g in r["nodes"].values()) for r in rs]
        if rs:
            print(f"{arm} mean agg write={sum(w)/len(w):.1f} read={sum(rd)/len(rd):.1f} MiB/s over {len(rs)} rows")


if __name__ == "__main__":
    main()
