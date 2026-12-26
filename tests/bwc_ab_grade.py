#!/usr/bin/env python3
"""Grade a dl_hb_beat_thread control-vs-fix lap queue (lapq_bwc1 and its successors)
by the READ frozen in its queue header.

Usage: tests/bwc_ab_grade.py [--default=F|C] /mxfs/evidence/lapq_bwc1.log
  --default=F grades a lap whose command names no dl_hb_beat_thread as F (the
  build's default is the split); without it such a lap is arm D, counted only.

For each net_partition_minority lap in the queue log it finds the lap's evidence
directory (the label= in the RESULT line), takes the arm from the lap's
MXFS_EXTRA_MODARGS (dl_hb_beat_thread=0 -> C, 1 -> F), and counts per survivor
(test2..test4) from win_final_<node>.txt (win_end_ when win_final is absent):

  beat_thread   P-HB-BEAT-THREAD lines (win_final, then kmsg_follow_<node>.txt)
  exposed       P-DL-CTXLOCK-LONG lines whose taken= is not disklock_hb_fn
  lockwait      P-HB-SLOW lines with lockwait_ms >= 1000
  closures      P290-AUTH-CLOSED lines, each classified:
                  LOCK-STARVED  AUTHORITY_LEASE_EXPIRED with a lockwait >= 1000 beat in the 15 s before
                  LATENCY       AUTHORITY_LEASE_EXPIRED without one
                  FENCED/other  any other reason (reported with the reason)
  suspends      P290-AUTH-SUSPENDED lines
  gap_max       largest P-HB-ISSUE-GAP gap_ms
  falsifier     F only: a beat_thread=1 lockwait >= 1000 overlapping a P-DL-CTXLOCK-LONG hold on that node
  integrity     BUG:/Oops/hung task lines

Lap-level: the summary's stalls= and verify= fields.  Every count is printed with
the evidence file it came from so the grade can be re-checked by hand.
"""
import glob
import gzip
import os
import re
import sys

EVROOT = "/mxfs/evidence/net_partition_minority"
SURVIVORS = ("test2", "test3", "test4")
TS = re.compile(r"^\[\s*(\d+\.\d+)\]")


def ts_of(line):
    m = TS.match(line)
    return float(m.group(1)) if m else None


TAG = re.compile(r"^\[\s*\d+\.\d+\]\s+mxfs:\s+([A-Za-z0-9-]+)")


def tag(line):
    """The line's own event tag: the token after 'mxfs: '.  Events are matched on
    this, never on a substring of the whole line, because one line's prose names
    other tags: P-HB-MONSLOW ends '... its progress bound (P-HB-MON-STUCK)', and a
    substring test graded that as a monitor stall (lapq_bwc4 lap 5, all three F
    holds failed on it)."""
    m = TAG.match(line)
    return m.group(1) if m else None


def field(line, name):
    m = re.search(r"\b" + re.escape(name) + r"=(\[[^\]]*\]|\S+)", line)
    return m.group(1) if m else None


def read_lines(path):
    """path's lines, or its .gz's once tests/lib/queue_compress.sh (QUEUE DONE) or tools/compress_evidence.py
    replaced it; None when neither exists"""
    try:
        if not os.path.exists(path) and os.path.exists(path + ".gz"):
            with gzip.open(path + ".gz", "rt", errors="replace") as fh:
                return fh.read().splitlines()
        with open(path, errors="replace") as fh:
            return fh.read().splitlines()
    except OSError:
        return None


def laps_from_log(logpath, default_arm="D"):
    """Yield (lap, arm, label, resultword) for each rrc/npm lap in the queue log.
    A lap whose command names no dl_hb_beat_thread ran the build's default: it is
    graded as default_arm ('F' once the default is 1; 'D' reports it ungraded)."""
    starts = {}
    out = []
    with open(logpath, errors="replace") as fh:
        for line in fh:
            m = re.match(r"QUEUE lap=(\d+) starting .*cmd=\[(.*)\]", line)
            if m:
                starts[int(m.group(1))] = m.group(2)
                continue
            m = re.match(r"QUEUE lap=(\d+) rc=(\d+) .*RESULT: (\S+)(.*)", line)
            if not m:
                continue
            lap = int(m.group(1))
            cmd = starts.get(lap, "")
            lab = re.search(r"label=npm-(\S+)", m.group(4))
            if not lab:
                continue
            arm = None
            a = re.search(r"dl_hb_beat_thread=(\d)", cmd)
            if a:
                arm = "F" if a.group(1) == "1" else "C"
            else:
                arm = default_arm  # the switch is not named: the build's default
            out.append((lap, arm, lab.group(1), m.group(3), int(m.group(2)), field(m.group(4), "x")))
    return out


def grade_node(evdir, node, arm):
    src = os.path.join(evdir, "win_final_%s.txt" % node)
    lines = read_lines(src)
    if lines is None:
        src = os.path.join(evdir, "win_end_%s.txt" % node)
        lines = read_lines(src)
    r = {"src": src if lines is not None else None}
    if lines is None:
        return r
    follow = read_lines(os.path.join(evdir, "kmsg_follow_%s.txt" % node)) or []
    # The arm witness.  P-HB-BEAT-THREAD prints once at mount, before the lap's
    # windows open, so it is usually absent from both files; every beat line the
    # beat thread prints carries beat_thread=1 and the heartbeat thread's never
    # does, so those lines witness the arm from inside the window.
    r["beat_thread_win"] = sum("P-HB-BEAT-THREAD" in l or "beat_thread=1" in l for l in lines)
    r["beat_thread_follow"] = sum("P-HB-BEAT-THREAD" in l or "beat_thread=1" in l for l in follow)
    holds = []
    exposed = []
    lockwaits = []
    closures = []
    suspends = 0
    gap_max = 0
    integrity = []
    shutdown = None  # (ts, line) of the first filesystem shutdown in the window
    for l in lines:
        if shutdown is None and re.search(r"EVICT-WEDGE|Please unmount|P-WITHDRAW --|shut down due to", l):
            shutdown = (ts_of(l), l[:220])
        tg = tag(l)
        if tg == "P-DL-CTXLOCK-LONG":
            t = ts_of(l)
            held = int(field(l, "held_ms") or 0)
            taken = field(l, "taken") or "?"
            holds.append((t, held, taken))
            if not taken.startswith("disklock_hb_fn"):
                exposed.append((t, held, taken, field(l, "released") or "?"))
        elif tg == "P-HB-SLOW":
            lw = int(field(l, "lockwait_ms") or 0)
            if lw >= 1000:
                lockwaits.append((ts_of(l), lw, field(l, "beat_thread") or "0",
                                  field(l, "write_ms"), field(l, "rc")))
        elif tg == "P290-AUTH-CLOSED":
            closures.append((ts_of(l), field(l, "reason") or "?"))
        elif tg == "P290-AUTH-SUSPENDED":
            suspends += 1
        elif tg == "P-HB-ISSUE-GAP":
            gap_max = max(gap_max, int(field(l, "gap_ms") or 0))
        if re.search(r"BUG:|Oops|blocked for more than|hung_task", l):
            integrity.append(l[:200])
    classed = []
    for t, reason in closures:
        if shutdown and shutdown[0] is not None and t is not None and shutdown[0] < t:
            # the filesystem had already shut down and withdrawn, which stops
            # the beat: the closure is that shutdown's consequence, not a lease
            # cause, and the shutdown is graded on its own
            classed.append((t, "POST-SHUTDOWN", reason))
        elif reason == "AUTHORITY_LEASE_EXPIRED":
            near = [w for w in lockwaits if w[0] is not None and t is not None and t - 15.0 <= w[0] <= t]
            classed.append((t, "LOCK-STARVED" if near else "LATENCY", reason))
        else:
            classed.append((t, "FENCED" if "FENCED" in reason else "OTHER", reason))
    falsifier = []
    if arm == "F":
        for wt, lw, bt, _, _ in lockwaits:
            if bt != "1" or wt is None:
                continue
            for ht, held, taken in holds:
                if ht is None:
                    continue
                if (wt - lw / 1000.0) < ht and (ht - held / 1000.0) < wt:
                    falsifier.append((wt, lw, ht, held, taken))
    # Forced holds (dl_inject_ctxlock_hold_ms): pair each start with its end and
    # judge the hold.  C: the beat must have waited behind it (renewed_during=0
    # and a P-HB-SLOW lockwait_ms >= half the hold printed within 4 s after the
    # release).  F: a beat must have landed during it (renewed_during=1), with
    # no P-HB-MON-STUCK and no P290-AUTH-SUSPENDED from its start to 8 s (one
    # lease) after its release.
    holds_forced = []
    start = None
    for l in lines:
        if tag(l) != "P-DL-INJECT-CTXLOCK-HOLD":
            continue
        if "phase=start" in l:
            start = (ts_of(l), int(field(l, "ms") or 0))
        elif "phase=end" in l and start:
            te = ts_of(l)
            ren = field(l, "renewed_during")
            hms = int(field(l, "held_ms") or 0)
            after = [x for x in lines if ts_of(x) is not None and te <= ts_of(x) <= te + 4.0
                     and tag(x) == "P-HB-SLOW" and int(field(x, "lockwait_ms") or 0) >= hms // 2]
            bad = [x[:160] for x in lines if ts_of(x) is not None and start[0] <= ts_of(x) <= te + 8.0
                   and tag(x) in ("P-HB-MON-STUCK", "P290-AUTH-SUSPENDED")]
            if arm == "C":
                ok = ren == "0" and bool(after)
            elif arm == "F":
                ok = ren == "1" and not bad
            else:
                ok = None
            holds_forced.append({"t": start[0], "held_ms": hms, "renewed_during": ren,
                                 "beat_waited": bool(after), "bad": bad, "ok": ok})
            start = None
    for x in lines:
        if tag(x) == "P-DL-INJECT-CTXLOCK-SKIP":
            holds_forced.append({"t": ts_of(x), "held_ms": 0, "renewed_during": "skip",
                                 "beat_waited": False, "bad": [x[:160]], "ok": None})
    r["forced"] = holds_forced
    r.update(shutdown=shutdown, exposed=exposed, lockwaits=lockwaits, closures=classed, suspends=suspends,
             gap_max=gap_max, falsifier=falsifier, integrity=integrity)
    return r


LOST_CAW = ("P236-RELEASE-RACE", "P99-GUARD-LOST", "P99-UNGUARD-RACED", "P130-CLAIM-RACE",
            "P305-RETIRE-OWN-CAS-LOST", "P304-RETIRE-EXPIRE-WRITEFAIL", "P304-RETIRE-COMPLETE-WRITEFAIL",
            "P236-RELINQ-FAIL", "P236-HB-CAS-RESYNC", "P236-RESTAMP-REFUSED", "P303-RESTAMP-REFUSED")
SELF_CLOSE = ("P290-AUTH-CLOSED", "P236-SELF-FENCE", "P131-SELF-FENCE")


def natural_counts(path, arm):
    """The counts lapq_bwc2's amended READ names beyond the A/B ones above (monitor
    progress, false trips, suspensions with their 15 s cause, lost compare-and-writes,
    late beats nothing printed), from one node's kernel lines.  Tag-anchored.  Returns
    the lines to print, or None when the file is absent."""
    lines = read_lines(path)
    if lines is None:
        return None
    ev = [(ts_of(l), tag(l), l) for l in lines]
    n = {}
    stuck_why = {}
    monslow_max = monpass_max = nolock_max = 0
    past_bound = 0
    for t, tg, l in ev:
        if tg is None:
            continue
        n[tg] = n.get(tg, 0) + 1
        if tg == "P-HB-MON-STUCK":
            w = field(l, "why") or "?"
            stuck_why[w] = stuck_why.get(w, 0) + 1
        elif tg == "P-HB-MONSLOW":
            monslow_max = max(monslow_max, int(field(l, "monitor_ms") or 0))
        elif tg == "P-HB-MONPASS-OVER":
            monpass_max = max(monpass_max, int(field(l, "monitor_ms") or 0))
            past_bound += field(l, "renewed_past_bound") == "1"
        elif tg == "P-DL-NOLOCK-READ-LONG":
            nolock_max = max(nolock_max, int(field(l, "read_ms") or 0))
    out = ["    NATURAL %s mon_stuck=%d%s mon_resumed=%d monpass_over=%d(max_ms=%d renewed_past_bound=%d) "
           "monslow=%d(max_ms=%d) nolock_read_long=%d(max_ms=%d) mon_auth_stop=%d retire_auth_stop=%d "
           "beat_thread_refused_or_failed=%d self_close=%d"
           % (os.path.basename(path), n.get("P-HB-MON-STUCK", 0),
              "[" + " ".join("%s=%d" % kv for kv in sorted(stuck_why.items())) + "]" if stuck_why else "",
              n.get("P-HB-MON-RESUMED", 0), n.get("P-HB-MONPASS-OVER", 0), monpass_max, past_bound,
              n.get("P-HB-MONSLOW", 0), monslow_max, n.get("P-DL-NOLOCK-READ-LONG", 0), nolock_max,
              n.get("P-HB-MON-AUTH-STOP", 0), n.get("P-HB-RETIRE-AUTH-STOP", 0),
              n.get("P-HB-BEAT-THREAD-REFUSED", 0) + n.get("P-HB-BEAT-THREAD-FAILED", 0),
              sum(n.get(k, 0) for k in SELF_CLOSE))]
    lost = ["%s=%d" % (k, n[k]) for k in LOST_CAW if n.get(k)]
    if lost:
        out.append("    LOST-CAW %s" % " ".join(lost))
        for t, tg, l in ev:
            if tg in LOST_CAW:
                out.append("      " + l[:260])
    # every suspension with what the 15 s before it show on this node
    for t, tg, l in ev:
        if tg != "P290-AUTH-SUSPENDED" or t is None:
            continue
        prior = [(pt, ptg, pl) for pt, ptg, pl in ev if pt is not None and t - 15.0 <= pt <= t]
        stuck = [pl for pt, ptg, pl in prior if ptg == "P-HB-MON-STUCK"]
        wfail = sum("heartbeat write failed" in pl for pt, ptg, pl in prior)
        slow = [pl for pt, ptg, pl in prior if ptg == "P-HB-SLOW"]
        wmax = max([int(field(pl, "write_ms") or 0) for pl in slow] or [0])
        lmax = max([int(field(pl, "lockwait_ms") or 0) for pl in slow] or [0])
        if stuck:
            cls = "MON-STUCK(" + ",".join(sorted({field(pl, "why") or "?" for pl in stuck})) + ")"
        elif wfail:
            cls = "BEAT-COULD-NOT-LAND"
        elif lmax >= 1000:
            cls = "LOCKWAIT"
        else:
            cls = "UNEXPLAINED"
        out.append("    SUSPENDED t=%.3f cause=%s prior15s: write_failed=%d slow_write_max_ms=%d lockwait_max_ms=%d "
                   "mon_stuck=%d" % (t, cls, wfail, wmax, lmax, len(stuck)))
    # a beat-thread issue gap nothing printed a cause for
    if arm == "F":
        for t, tg, l in ev:
            if tg != "P-HB-ISSUE-GAP" or t is None or field(l, "beat_thread") != "1":
                continue
            gap = int(field(l, "gap_ms") or 0) / 1000.0
            cause = [pl for pt, ptg, pl in ev if pt is not None and t - gap - 0.5 <= pt <= t
                     and (ptg == "P-HB-MON-STUCK" or (ptg == "P-HB-SLOW" and field(pl, "beat_thread") == "1"))]
            if not cause:
                out.append("    ISSUE-GAP-UNACCOUNTED t=%.3f %s" % (t, l[:200]))
    return out


def summary_fields(evdir):
    lines = read_lines(os.path.join(evdir, "summary.txt")) or []
    for l in lines:
        if " NPM config=" in l and "verdict=" in l:
            return {k: field(l, k) for k in ("verdict", "stalls", "verify", "unverified", "survivor_lost", "x")}
    return {}


def main():
    args = [a for a in sys.argv[1:] if not a.startswith("--default=")]
    default_arm = ([a.split("=", 1)[1] for a in sys.argv[1:] if a.startswith("--default=")] or ["D"])[-1]
    if not args:
        print(__doc__)
        return 2
    laps = laps_from_log(args[0], default_arm)
    tot = {}
    for lap, arm, label, word, rc, xq in laps:
        found = sorted(glob.glob(os.path.join(EVROOT, "%s_*_pool" % label)))
        evdir = found[0] if found else os.path.join(EVROOT, "%s_unknown_pool" % label)
        s = summary_fields(evdir)
        print("LAP %d arm=%s label=%s result=%s rc=%d stalls=%s verify=%s unverified=%s survivor_lost=%s"
              % (lap, arm, label, word, rc, s.get("stalls"), s.get("verify"), s.get("unverified"),
                 s.get("survivor_lost")))
        t = tot.setdefault(arm, {"laps": 0, "exposed_sl": 0, "lockwait_sl": 0, "lock_starved": 0,
                                 "latency": 0, "fenced": 0, "suspends": 0, "gap_max": 0,
                                 "own_lock_long": 0, "falsifier": 0, "invalid": 0, "integrity": 0,
                                 "outage_laps": 0, "forced": 0, "forced_ok": 0})
        t["laps"] += 1
        closed_nodes = 0
        # The pool hands a queue whatever four VMs are free, so the survivors are
        # read from the windows the lap kept and X from its summary, not assumed
        # to be test2..test4 and test1 (lapq_bwv2 ran on test3..test6).
        kept = sorted({re.sub(r"^win_(?:final|end)_(.+)\.txt(?:\.gz)?$", r"\1", os.path.basename(p))
                       for p in glob.glob(os.path.join(evdir, "win_final_*.txt"))
                       + glob.glob(os.path.join(evdir, "win_end_*.txt"))
                       + glob.glob(os.path.join(evdir, "win_final_*.txt.gz"))
                       + glob.glob(os.path.join(evdir, "win_end_*.txt.gz"))},
                      key=lambda n: int(re.sub(r"\D", "", n) or 0))
        xnode = xq or s.get("x") or "test1"
        survivors = [n for n in kept if n != xnode] or list(SURVIVORS)
        for node in survivors:
            r = grade_node(evdir, node, arm)
            if r["src"] is None:
                print("  %s NO WINDOW" % node)
                t["invalid"] += 1
                continue
            bt = r["beat_thread_win"] + r["beat_thread_follow"]
            valid = (bt > 0) if arm == "F" else (bt == 0) if arm == "C" else True
            if not valid:
                t["invalid"] += 1
            print("  %s src=%s beat_thread=%d/%d valid=%s exposed=%d lockwait>=1000=%d suspends=%d gap_max=%d"
                  % (node, os.path.basename(r["src"]), r["beat_thread_win"], r["beat_thread_follow"],
                     valid, len(r["exposed"]), len(r["lockwaits"]), r["suspends"], r["gap_max"]))
            for e in r["exposed"]:
                print("    EXPOSED t=%.3f held_ms=%d taken=%s released=%s" % e)
            for w in r["lockwaits"]:
                print("    LOCKWAIT t=%.3f lockwait_ms=%d beat_thread=%s write_ms=%s rc=%s" % w)
            for h in r["forced"]:
                print("    FORCED-HOLD t=%s held_ms=%d renewed_during=%s beat_waited=%s ok=%s%s"
                      % (h["t"], h["held_ms"], h["renewed_during"], h["beat_waited"], h["ok"],
                         "".join("\n      " + b for b in h["bad"])))
                t["forced"] += 1
                t["forced_ok"] += h["ok"] is True
            if r["shutdown"]:
                print("    SHUTDOWN-FIRST t=%s %s" % r["shutdown"])
            for c in r["closures"]:
                print("    CLOSED t=%.3f class=%s reason=%s" % c)
            for f in r["falsifier"]:
                print("    FALSIFIER beat t=%.3f lockwait_ms=%d overlaps hold t=%.3f held_ms=%d taken=%s" % f)
            for i in r["integrity"]:
                print("    INTEGRITY %s" % i)
            for o in natural_counts(r["src"], arm) or []:
                print(o)
            t["exposed_sl"] += bool(r["exposed"])
            t["lockwait_sl"] += bool(r["exposed"]) and bool(r["lockwaits"])
            t["lock_starved"] += sum(c[1] == "LOCK-STARVED" for c in r["closures"])
            t["latency"] += sum(c[1] == "LATENCY" for c in r["closures"])
            t["fenced"] += sum(c[1] in ("FENCED", "OTHER", "POST-SHUTDOWN") for c in r["closures"])
            t["suspends"] += r["suspends"]
            t["gap_max"] = max(t["gap_max"], r["gap_max"])
            t["own_lock_long"] += sum(w[2] == "1" for w in r["lockwaits"]) if arm == "F" else 0
            t["falsifier"] += len(r["falsifier"])
            t["integrity"] += len(r["integrity"])
            closed_nodes += bool(r["closures"])
        t["outage_laps"] += closed_nodes == len(survivors)
        # X is live until its destroy: its followed log is graded for the same lines
        xo = natural_counts(os.path.join(evdir, "kmsg_follow_%s.txt" % xnode), arm)
        print("  %s (X, followed until its destroy)%s" % (xnode, "" if xo is not None else " NO FOLLOWED LOG"))
        for o in xo or []:
            print(o)
    print()
    for arm in sorted(tot):
        t = tot[arm]
        print("ARM %s laps=%d exposed_survivor_laps=%d exposed_with_lockwait=%d lock_starved=%d latency=%d "
              "fenced_or_postshutdown=%d suspends=%d gap_max_ms=%d own_lock_long=%d falsifier=%d invalid=%d "
              "integrity_lines=%d total_outage_laps=%d"
              % (arm, t["laps"], t["exposed_sl"], t["lockwait_sl"], t["lock_starved"], t["latency"],
                 t["fenced"], t["suspends"], t["gap_max"], t["own_lock_long"], t["falsifier"], t["invalid"],
                 t["integrity"], t["outage_laps"]))
    f = tot.get("F")
    c = tot.get("C")
    if f and c and (f["forced"] or c["forced"]):
        print("FORCED C holds=%d meeting_the_mechanism=%d | F holds=%d renewed_through=%d"
              % (c["forced"], c["forced_ok"], f["forced"], f["forced_ok"]))
        fg = (c["forced"] >= 4 and c["forced_ok"] == c["forced"]
              and f["forced"] >= 4 and f["forced_ok"] == f["forced"])
        print("FORCED-GATE %s (each arm >= 4 holds, every C hold made the beat wait and every F hold was renewed "
              "through with no monitor-stuck or suspension within a lease of it)" % ("HOLDS" if fg else "DOES NOT HOLD"))
    elif f and f["forced"]:
        print("FORCED F holds=%d renewed_through=%d (no C lap in this log)" % (f["forced"], f["forced_ok"]))
    if f and c:
        gate = (f["exposed_sl"] >= 6 and f["lock_starved"] == 0 and f["own_lock_long"] == 0
                and f["falsifier"] == 0 and c["lockwait_sl"] >= 1 and f["invalid"] == 0 and c["invalid"] == 0)
        print("GATE %s (F exposed>=6: %s; F lock_starved=0: %s; F own_lock_long=0: %s; F falsifier=0: %s; "
              "C exposed with lockwait>=1: %s; no invalid: %s)"
              % ("HOLDS" if gate else "DOES NOT HOLD", f["exposed_sl"] >= 6, f["lock_starved"] == 0,
                 f["own_lock_long"] == 0, f["falsifier"] == 0, c["lockwait_sl"] >= 1,
                 f["invalid"] == 0 and c["invalid"] == 0))
    return 0


if __name__ == "__main__":
    sys.exit(main())
