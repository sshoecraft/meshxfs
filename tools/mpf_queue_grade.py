#!/usr/bin/env python3
"""mpf_queue_grade.py — per-lap evidence of an abandoned-write-fence lap queue.

Usage: tools/mpf_queue_grade.py <queue-label> [--rounds] [--laps=N,M,...]

For every tests/dir_reuse_path_flap.sh lap of /mxfs/evidence/lapq_<label>.log
this prints what a fence queue's READ clause is graded on, each count scoped
to the lap's own time window (the kernel logs a lap keeps are the node's
whole boot ring, so an unscoped count carries every earlier lap's lines):

  - the lap's RESULT word and the fields of its console the READ names
    (iotrace abandoned / hazards / late_execs, the zombie counter, platter
    and content checks, the board row's verdict);
  - per node: each cut (iotrace_late.txt CUT lines: when, which device was
    muted, late executions), the fence rounds inside the window by verdict,
    the first COLLAPSED or FAILED round at or after each cut with its fields,
    'Failing path' / 'Reinstating path' devices, the path-fill messages, and
    any line that says a node crashed, hung, shut down or fenced itself;
  - the volume check that follows the lap in the queue (its RESULT fields).

It grades nothing: the verdict is the reader's, against the queue's own
frozen READ.  A lap whose evidence it cannot find is printed as such.
--rounds also prints every round line of the window, one per line.

Kernel-log stamps are dmesg -T's, to the second, so a window edge is good to
about a second; the window is widened by 2 s on each side and a line outside
it is not counted.
"""
import calendar
import gzip
import os
import re
import sys
import time

EV = "/mxfs/evidence"
KSTAMP = re.compile(r"^\[(\w{3}) (\w{3}) +(\d+) (\d\d):(\d\d):(\d\d) (\d{4})\]")
MONTHS = {m: i + 1 for i, m in enumerate(
    "Jan Feb Mar Apr May Jun Jul Aug Sep Oct Nov Dec".split())}
# 'Call Trace:' alone is not in this list: the module's own diagnostics print
# a stack (P123-DIRFENCE-SKIP, the bast worker's reports) a hundred times a
# lap in every arm; they are counted apart, as stacks=.
# The match is case-insensitive, so 'Oops' needs its word boundaries: without
# them it matched the 'oops' in every 'loops=1' of the informational
# P-IGET-CREATE-RETRIED line (1063 "bad" lines in lapq_mzl10's three default
# laps).  A verifier's 'CRC error' and 'Structure needs cleaning' are faults
# the list did not carry: lapq_mzl10's control lap 12 had 47,340 such lines
# and printed no BAD line.  'no corruption' is an informational line's own
# wording (the allocator's back-off) and is skipped.  'metadata I/O error' is
# the buffer cache's alert for an I/O error that reached the filesystem: a
# multipath map with a path left must never pass one up, and lapq_pfd1's READ
# counts it, which the list did not carry until then.
BAD = re.compile(
    r"BUG:|\bOops\b|general protection|hung task|blocked for more than|"
    r"WARNING: CPU|Corruption|corruption detected|CRC error|"
    r"Structure needs cleaning|metadata I/O error|"
    r"Shutting down filesystem|shutdown|SELF-FENCE|self-fence|WITHDRAW|"
    r"withdrawn|Kernel panic", re.I)
BAD_SKIP = re.compile(r"fork audit|P265-|mxfs-DRCph|no corruption")
FILL = re.compile(r"P-PR-PATH-([A-Z-]+)")
MPF_OTHER = re.compile(r"P-MPF-(PATH-OFFLINE|NOMEM|[A-Z-]+)")


def iso_to_epoch(s):
    return calendar.timegm(time.strptime(s, "%Y-%m-%dT%H:%M:%SZ"))


def kstamp_epoch(line):
    m = KSTAMP.match(line)
    if not m:
        return None
    return calendar.timegm((int(m.group(7)), MONTHS[m.group(2)], int(m.group(3)),
                            int(m.group(4)), int(m.group(5)), int(m.group(6))))


def hms(ep):
    return time.strftime("%H:%M:%S", time.gmtime(ep))


def field(text, name, default="?"):
    m = re.search(r"(?<![A-Za-z_])%s=([^\s\]]+)" % re.escape(name), text)
    return m.group(1) if m else default


def parse_queue(label):
    laps = {}
    order = []
    with open("%s/lapq_%s.log" % (EV, label), errors="replace") as f:
        for line in f:
            m = re.match(r"QUEUE lap=(\d+) starting .*cmd=\[(.*)\] (\S+Z)\s*$", line)
            if m:
                n = int(m.group(1))
                laps[n] = {"n": n, "cmd": m.group(2), "start": iso_to_epoch(m.group(3))}
                order.append(n)
                continue
            m = re.match(r"QUEUE lap=(\d+) rc=(\S+) wall=(\d+)s waited=(\d+)s (.*)$", line)
            if m and int(m.group(1)) in laps:
                lap = laps[int(m.group(1))]
                lap["rc"] = m.group(2)
                lap["wall"] = int(m.group(3))
                lap["waited"] = int(m.group(4))
                lap["tail"] = m.group(5)
                cm = re.search(r"console=(\S+)", m.group(5))
                lap["console"] = cm.group(1) if cm else None
    return [laps[n] for n in order]


def console_lines(path):
    """The console's lines that matter, each clipped: a lap console repeats the
    fork counters four times in lines of tens of kilobytes."""
    out = {"iotrace": "", "zombie": "", "result": "", "warn": []}
    if not path or not os.path.exists(path):
        return out
    with open(path, errors="replace") as f:
        for line in f:
            if " iotrace: IOTRACE" in line:
                out["iotrace"] = line.strip()
            elif " zombie: ZOMBIE" in line:
                out["zombie"] = line.strip()
            elif line.startswith("RESULT:"):
                out["result"] = line.strip()
            elif "WARNING" in line[:60] or "ABORT" in line[:60] or "flapping stops" in line[:200]:
                out["warn"].append(line.strip()[:200])
    return out


def cuts_of(evdir):
    cuts = {}
    hazards = 0
    summary = ""
    # a lap regraded against the target's log (tools/iotrace_regrade.sh) is read
    # from that file: its late_execs leaves out what the session's close aborted
    path = os.path.join(evdir, "iotrace_late_hostlog.txt")
    if not os.path.exists(path):
        path = os.path.join(evdir, "iotrace_late.txt")
    if not os.path.exists(path):
        return None, 0, ""
    with open(path, errors="replace") as f:
        for line in f:
            if line.startswith("IOTRACE "):
                summary = "%s: %s" % (os.path.basename(path), line.strip())
            if line.startswith("CUT "):
                node = field(line, "node")
                cuts.setdefault(node, []).append({
                    "t0": float(field(line, "t0", "0")),
                    "t_off": float(field(line, "t_off", "0") or 0),
                    "muted": field(line, "muted_dev"),
                    "late": field(line, "late_execs"),
                    "first_late": field(line, "first_late", "-"),
                    "last_late": field(line, "last_late", "-"),
                    "aborted": field(line, "late_aborted", None),
                    "rejected": field(line, "late_rejected", None),
                    "abandoned": 0,
                })
            elif line.startswith("ABANDONED "):
                node = field(line, "node")
                if cuts.get(node):
                    cuts[node][-1]["abandoned"] += 1
                if line.rstrip().endswith(" HAZARD"):
                    hazards += 1
    return cuts, hazards, summary


def node_window(kpath, lo, hi):
    rounds, failing, reinst, fills, others, bad = [], [], [], {}, {}, []
    seen = stacks = 0
    with gzip.open(kpath, "rt", errors="replace") as f:
        for line in f:
            ep = kstamp_epoch(line)
            if ep is None or ep < lo or ep > hi:
                continue
            seen += 1
            if "P-MPF-ROUND" in line:
                rounds.append((ep, line.strip()))
            elif "Failing path" in line:
                m = re.search(r"Failing path (\S+?)\.?\s*$", line)
                failing.append((ep, m.group(1) if m else "?"))
            elif "Reinstating path" in line:
                m = re.search(r"Reinstating path (\S+?)\.?\s*$", line)
                reinst.append((ep, m.group(1) if m else "?"))
            elif "P-PR-PATH" in line:
                m = FILL.search(line)
                fills[m.group(1)] = fills.get(m.group(1), 0) + 1
            elif "P-MPF-" in line:
                m = MPF_OTHER.search(line)
                others[m.group(1)] = others.get(m.group(1), 0) + 1
            if "Call Trace:" in line:
                stacks += 1
            if BAD.search(line) and not BAD_SKIP.search(line):
                bad.append(line.strip()[:170])
    return {"rounds": rounds, "failing": failing, "reinst": reinst,
            "fills": fills, "others": others, "bad": bad, "lines": seen,
            "stacks": stacks}


def round_fields(text):
    keys = ("paths", "proving", "skipped", "preempt_rc", "held", "attempts", "ms",
            "verdict", "abort", "offlined", "noresv", "keys")
    return " ".join("%s=%s" % (k, field(text, k)) for k in keys if field(text, k, None) is not None)


def main():
    args = [a for a in sys.argv[1:] if not a.startswith("--")]
    show_rounds = "--rounds" in sys.argv
    only = set()
    for a in sys.argv[1:]:
        if a.startswith("--laps="):
            only = {int(x) for x in a[len("--laps="):].split(",") if x}
    if len(args) != 1:
        sys.stderr.write(__doc__)
        return 2
    label = args[0]
    laps = parse_queue(label)
    done = any("QUEUE DONE" in l for l in open("%s/lapq_%s.log" % (EV, label), errors="replace"))
    print("== %s: %d laps started, %d ended, QUEUE DONE=%s" % (
        label, len(laps), sum(1 for l in laps if "rc" in l), "yes" if done else "NO"))
    for i, lap in enumerate(laps):
        if "dir_reuse_path_flap.sh" not in lap["cmd"]:
            continue
        if only and lap["n"] not in only:
            continue
        m = re.search(r"dir_reuse_path_flap\.sh (\S+)", lap["cmd"])
        arm = m.group(1) if m else "?"
        modargs = re.search(r'MXFS_EXTRA_MODARGS="([^"]*)"', lap["cmd"])
        if "rc" not in lap:
            print("\nLAP %d %s: not ended" % (lap["n"], arm))
            continue
        lo, hi = lap["start"] - 2, lap["start"] + lap["wall"] + 2
        con = console_lines(lap.get("console"))
        res = con["result"]
        print("\nLAP %d %s modargs=[%s] window=%s..%s rc=%s wall=%ds RESULT=%s" % (
            lap["n"], arm, modargs.group(1) if modargs else "", hms(lo + 2), hms(hi - 2),
            lap["rc"], lap["wall"], (res.split()[1] if res else "NONE")))
        io = con["iotrace"]
        print("  iotrace: abandoned=%s hazards=%s late_execs=%s cuts=%s traced=%s | zombie late_writes=%s cuts_with_late=%s" % (
            field(io, "abandoned"), field(io, "hazards"), field(io, "late_execs"),
            field(io, "cuts"), field(io, "traced"),
            field(con["zombie"], "late_writes"), field(con["zombie"], "cuts_with_late")))
        plat = re.search(r"plat=\[([^\]]*)\]", res)
        row = re.search(r"row=\[\s*(\S+)\s+(\S+)", res)
        print("  result: plat=[%s] content_mismatch=%s in_window_platter_bad=%s in_window_content_bad=%s drc_fail=%s flaps=%s settle_fail=%s paths_back=%s row=%s" % (
            plat.group(1) if plat else "?", field(res, "content_mismatch"),
            field(res, "in_window_platter_bad"), field(res, "in_window_content_bad"),
            field(res, "drc_fail"), field(res, "flaps"), field(res, "settle_fail"),
            field(res, "paths_back"), (row.group(1) + ":" + row.group(2)) if row else "?"))
        for w in con["warn"]:
            print("  console: %s" % w)
        evdir = field(res, "evidence", None)
        logs = field(res, "logs", None)
        if not evdir or not logs or not os.path.isdir(evdir) or not os.path.isdir(logs):
            print("  NO EVIDENCE: evidence=%s logs=%s" % (evdir, logs))
            continue
        cuts, hazards, summary = cuts_of(evdir)
        if cuts is None:
            print("  NO iotrace_late.txt in %s" % evdir)
            cuts = {}
        else:
            print("  %s  (HAZARD lines=%d)" % (summary, hazards))
        nodes = sorted(n[len("kernlog_"):-3] for n in os.listdir(logs)
                       if n.startswith("kernlog_") and n.endswith(".gz"))
        for node in nodes:
            w = node_window(os.path.join(logs, "kernlog_%s.gz" % node), lo, hi)
            verd = {}
            for ep, text in w["rounds"]:
                v = field(text, "verdict")
                verd[v] = verd.get(v, 0) + 1
            print("  %s: window_lines=%d stacks=%d rounds=%s failing=%s reinstated=%s fills=%s mpf_other=%s" % (
                node, w["lines"], w["stacks"],
                ",".join("%s=%d" % kv for kv in sorted(verd.items())) or "none",
                ",".join("%s@%s" % (d, hms(ep)) for ep, d in w["failing"]) or "none",
                ",".join("%s@%s" % (d, hms(ep)) for ep, d in w["reinst"]) or "none",
                ",".join("%s=%d" % kv for kv in sorted(w["fills"].items())) or "none",
                ",".join("%s=%d" % kv for kv in sorted(w["others"].items())) or "none"))
            decisive = [(ep, t) for ep, t in w["rounds"] if field(t, "verdict") != "NO-PATH-LOST"]
            node_cuts = cuts.get(node, [])
            for ci, c in enumerate(node_cuts):
                nxt = node_cuts[ci + 1]["t0"] if ci + 1 < len(node_cuts) else hi
                mine = [(ep, t) for ep, t in decisive if c["t0"] - 1 <= ep < nxt]
                late_at = ""
                if c["first_late"] not in ("-", "?"):
                    # when the target's count for the muted session rose, as
                    # seconds after the cut: the delayed burst lands one delay
                    # after it; a later rise is something else
                    late_at = "(+%.1f..+%.1fs)" % (float(c["first_late"]) - c["t0"],
                                                   float(c["last_late"]) - c["t0"])
                if c["aborted"] is not None:
                    late_at += " aborted_at_close=%s refused=%s" % (c["aborted"], c["rejected"])
                print("    cut %d @%s muted=%s abandoned=%d late_execs=%s%s -> %s" % (
                    ci + 1, hms(c["t0"]), c["muted"], c["abandoned"], c["late"], late_at,
                    "; ".join("+%ds %s" % (ep - int(c["t0"]), round_fields(t)) for ep, t in mine)
                    or "NO COLLAPSED/FAILED ROUND before the next cut"))
            if not node_cuts:
                print("    no cut on this node; decisive rounds: %s" % (
                    "; ".join("%s %s" % (hms(ep), round_fields(t)) for ep, t in decisive) or "none"))
            if show_rounds:
                for ep, t in w["rounds"]:
                    print("      %s %s" % (hms(ep), round_fields(t)))
            if w["bad"]:
                print("    BAD lines=%d first: %s" % (len(w["bad"]), " || ".join(w["bad"][:3])))
        if i + 1 < len(laps) and "pool_volume_check.sh" in laps[i + 1]["cmd"]:
            v = laps[i + 1]
            vt = v.get("tail", "not ended")
            print("  volume check (lap %d): rc=%s %s" % (
                v["n"], v.get("rc", "?"),
                " ".join("%s=%s" % (k, field(vt, k)) for k in ("unmounts", "chk", "holders", "remount"))
                + " " + (re.search(r"RESULT: (\S+)", vt).group(0) if "RESULT:" in vt else "no RESULT")))
    return 0


if __name__ == "__main__":
    sys.exit(main())
