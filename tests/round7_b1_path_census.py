#!/usr/bin/env python3
"""round7_b1_path_census.py -- natural storage-path failures in the kept kernel logs of every 16- and 32-node multipath
dir_reuse_coherency row on record (D-32CAWMPATH-DIR-REUSE-ROUND7-RANK9-FAILED-WITH-READDIR-AND-LOOKUPS-WHOLE, item
round7-late-write-shape-and-natural-reach, part B1: does a path fail on these rows WITHOUT any injection, and at what
host load).

WHY THE SHAPE.  Class 3 (a write abandoned on a failing path that the target executes after its retry) needs a path
to fail.  The rows that injected cuts (tests/dir_reuse_path_flap.sh) make their own failures; this census counts the
initiator's path-failure lines OUTSIDE every injected cut window, per row, beside the row's host load
(data/criteria.runs.jsonl 'hostload=').  The kept rings are 12 GB of gzip at 32 nodes, and a read of the evidence tree
saturates sda and voids every lap beside it (D-RIG-SESSION-RECURSIVE-READ-OF-THE-EVIDENCE-TREE-SATURATES-SDA-UNDER-LAPS),
so 'walk' reads one slice of the rows per invocation and is meant to run under tests/lib/host_load_lock.sh exclusive at
idle I/O priority (ionice -c3), with zgrep doing the reading (only matching lines reach Python).

Rows: every data/criteria.runs.jsonl record with row=dir_reuse_coherency, config <16|32>/.../mpath and an evidence
directory that still exists (no recursive glob).  Window: the row's stamp (run_id, UTC) to its record time ('iso') + 5 s.
The guests' rings are 'dmesg -T' (UTC, 1 s resolution); a line without a parseable stamp is counted as unparsed.
Injected rows: a record whose variant names MXFS_INJECT_PATH_FLAP.  Their cut windows come from the flap evidence dir
whose run.log names the row's evidence dir (cuts.txt: '<iso> node=<n> ... act=down|up|zombie-on|zombie-off|delay-on|
delay-off'); a line on node n inside [cut - 2 s, restore + 60 s] of one of n's cuts is 'in_cut', anything else
'natural'.  An injected row whose flap dir is not found is 'injected-unmapped' and none of its lines count as natural.

Usage:
    tests/round7_b1_path_census.py rows                       list the rows the walk covers (count, by config)
    tests/round7_b1_path_census.py walk --slice K/N --out F   append one TSV line per row of slice K of N to F
    tests/round7_b1_path_census.py summary F [--journal]      totals; natural events with their host load; with
                                                              --journal, the host's SCST session/abort lines within
                                                              10 s of each natural event (journalctl -k, bounded)
"""
import datetime as dt
import glob
import json
import os
import re
import subprocess
import sys

EVID = "/mxfs/evidence"
RUNS = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "data", "criteria.runs.jsonl")
# The initiator's own path-failure lines (guest kernel ring).  'remaining active paths' is multipathd's (userspace) and
# normally absent from a dmesg ring; it is matched in case a guest forwards it.
PATTERNS = [
    ("conn_error", r"detected conn error"),
    ("ping_timeout", r"ping timeout of [0-9]+ secs expired"),
    ("recovery_timeout", r"session recovery timed out"),
    ("failing_path", r"multipath: [0-9]+:[0-9]+: Failing path"),
    ("remaining_paths", r"remaining active paths"),
    ("transport_disrupted", r"DID_TRANSPORT_DISRUPTED|DID_TRANSPORT_FAILFAST|DID_NO_CONNECT"),
    ("offline_reject", r"rejecting I/O to offline device"),
    ("scsi_abort", r"[Aa]bort(ing)? (command|cmd)|eh_abort|task abort"),
    ("write_ioerr", r"I/O error, dev sd[a-z]+, sector [0-9]+ op 0x1:\(WRITE\)"),
    ("read_ioerr", r"I/O error, dev sd[a-z]+, sector [0-9]+ op 0x0:\(READ\)"),
]
ZGREP = "|".join(p for _, p in PATTERNS)
TS = re.compile(r"^\[(\w{3} \w{3} +\d+ \d\d:\d\d:\d\d \d{4})\]")
STAMP = re.compile(r"(\d{8}T\d{6}Z)")


def parse_iso(s):
    return dt.datetime.fromisoformat(s.rstrip("Z")).replace(tzinfo=None)


def load_rows():
    rows = {}
    with open(RUNS, errors="replace") as f:
        for line in f:
            if '"dir_reuse_coherency"' not in line:
                continue
            try:
                r = json.loads(line)
            except ValueError:
                continue
            cfg = r.get("config", "")
            if r.get("row") != "dir_reuse_coherency" or not re.match(r"^(16|32)/.*mpath", cfg):
                continue
            ev = r.get("evidence", "")
            if not ev or not os.path.isdir(ev):
                continue
            m = STAMP.search(r.get("run_id", "")) or STAMP.search(ev)
            if not m:
                continue
            hl = re.search(r"hostload=([0-9.]+)", r.get("measured", "") or "")
            rows[ev] = {
                "ev": ev, "config": cfg, "start": dt.datetime.strptime(m.group(1), "%Y%m%dT%H%M%SZ"),
                "end": parse_iso(r["iso"]) + dt.timedelta(seconds=5) if r.get("iso") else None,
                "hostload": hl.group(1) if hl else "unread", "variant": r.get("variant", "") or "",
                "outcome": r.get("outcome", r.get("status", "?")), "build": r.get("build", "?"),
            }
    return [rows[k] for k in sorted(rows)]


def flap_windows(ev):
    """-> {node: [(t0, t1)]} from the flap dir whose run.log names ev, or None if none does"""
    for rl in sorted(glob.glob(os.path.join(EVID, "*_drcflap_*", "run.log"))):
        try:
            with open(rl, errors="replace") as f:
                if ev not in f.read():
                    continue
        except OSError:
            continue
        d = os.path.dirname(rl)
        wins, open_at = {}, {}
        try:
            with open(os.path.join(d, "cuts.txt"), errors="replace") as f:
                for line in f:
                    kv = dict(re.findall(r"(\w+)=(\S+)", line))
                    n, act = kv.get("node"), kv.get("act", "")
                    if not n:
                        continue
                    try:
                        t = parse_iso(line.split()[0])
                    except ValueError:
                        continue
                    if act in ("down",) or act.endswith("-on"):
                        open_at[n] = t
                    elif act in ("up",) or act.endswith("-off"):
                        t0 = open_at.pop(n, t - dt.timedelta(seconds=40))
                        wins.setdefault(n, []).append((t0 - dt.timedelta(seconds=2), t + dt.timedelta(seconds=60)))
        except OSError:
            pass
        for n, t0 in open_at.items():          # a cut with no restore line: open to the row's end
            wins.setdefault(n, []).append((t0 - dt.timedelta(seconds=2), dt.datetime.max))
        return wins, d
    return None, None


def walk_row(r):
    inj = "MXFS_INJECT_PATH_FLAP" in r["variant"]
    wins, fdir = flap_windows(r["ev"]) if inj else ({}, None)
    kind = "natural" if not inj else ("injected" if wins is not None else "injected-unmapped")
    logs = sorted(f for f in os.listdir(r["ev"]) if re.fullmatch(r"kernlog_test\d+\.gz", f))
    nat = {k: 0 for k, _ in PATTERNS}
    cut = {k: 0 for k, _ in PATTERNS}
    unparsed = 0
    events = []
    for f in logs:
        node = f[len("kernlog_"):-len(".gz")]
        try:
            out = subprocess.run(["zgrep", "-a", "-E", ZGREP, os.path.join(r["ev"], f)], capture_output=True,
                                 text=True, errors="replace", timeout=120).stdout
        except subprocess.TimeoutExpired:
            out = ""
            unparsed += 1000000              # a log the bound stopped: never a clean zero
        for line in out.splitlines():
            m = TS.match(line)
            if not m:
                unparsed += 1
                continue
            when = dt.datetime.strptime(" ".join(m.group(1).split()), "%a %b %d %H:%M:%S %Y")
            if when < r["start"] or (r["end"] is not None and when > r["end"]):
                continue
            incut = any(a <= when <= b for a, b in (wins or {}).get(node, []))
            for key, pat in PATTERNS:
                if re.search(pat, line):
                    if incut:
                        cut[key] += 1
                    else:
                        nat[key] += 1
                        if kind == "natural" or kind == "injected":
                            events.append("%s|%s|%s|%s" % (when.strftime("%Y-%m-%dT%H:%M:%SZ"), node, key,
                                                           line.rstrip()[:200].replace("\t", " ")))
    return [os.path.basename(r["ev"]), r["config"], str(len(logs)), r["hostload"], kind, r["outcome"], r["build"],
            r["start"].strftime("%Y-%m-%dT%H:%M:%SZ"), r["end"].strftime("%Y-%m-%dT%H:%M:%SZ") if r["end"] else "-",
            str(sum(len(v) for v in (wins or {}).values())), os.path.basename(fdir) if fdir else "-", str(unparsed),
            " ".join("%s=%d" % (k, nat[k]) for k, _ in PATTERNS), " ".join("%s=%d" % (k, cut[k]) for k, _ in PATTERNS),
            " ## ".join(events[:40]) + (" ## (%d more)" % (len(events) - 40) if len(events) > 40 else "")]


def cmd_rows():
    rows = load_rows()
    by = {}
    for r in rows:
        k = (r["config"], "injected" if "MXFS_INJECT_PATH_FLAP" in r["variant"] else "natural")
        by[k] = by.get(k, 0) + 1
    print("rows=%d" % len(rows))
    for k in sorted(by):
        print("  %s %s %d" % (k[0], k[1], by[k]))


def cmd_walk(argv):
    sl = argv[argv.index("--slice") + 1]
    out = argv[argv.index("--out") + 1]
    k, n = (int(x) for x in sl.split("/"))
    rows = load_rows()
    mine = [r for i, r in enumerate(rows) if i % n == k - 1]
    t0 = dt.datetime.now()
    with open(out, "a") as f:
        for r in mine:
            f.write("\t".join(walk_row(r)) + "\n")
            f.flush()
        f.write("# slice %s rows=%d wall_s=%d\n" % (sl, len(mine), (dt.datetime.now() - t0).total_seconds()))


def cmd_summary(argv):
    path = argv[0]
    journal = "--journal" in argv
    rows, slices = [], []
    with open(path, errors="replace") as f:
        for line in f:
            if line.startswith("# slice"):
                slices.append(line.split()[2])
                continue
            p = line.rstrip("\n").split("\t")
            if len(p) >= 15:
                rows.append(p)
    print("slices=%s rows=%d" % (",".join(sorted(set(slices))), len(rows)))
    keys = [k for k, _ in PATTERNS]
    for kind in ("natural", "injected", "injected-unmapped"):
        sel = [p for p in rows if p[4] == kind]
        if not sel:
            continue
        tot = {k: 0 for k in keys}
        with_ev = 0
        for p in sel:
            nat = dict(kv.split("=") for kv in p[12].split())
            if any(int(nat.get(k, 0)) for k in ("conn_error", "ping_timeout", "recovery_timeout", "failing_path")):
                with_ev += 1
            for k in keys:
                tot[k] += int(nat.get(k, 0))
        hls = [float(p[3]) for p in sel if p[3] != "unread"]
        print("%s rows=%d hostload=%s..%s rows_with_path_failure_outside_cuts=%d unparsed_total=%d" %
              (kind, len(sel), "%.2f" % min(hls) if hls else "-", "%.2f" % max(hls) if hls else "-", with_ev,
               sum(int(p[11]) for p in sel)))
        print("  outside-cut totals: " + " ".join("%s=%d" % (k, tot[k]) for k in keys))
        if kind == "injected":
            ct = {k: 0 for k in keys}
            for p in sel:
                for kv in p[13].split():
                    a, b = kv.split("=")
                    ct[a] += int(b)
            print("  inside-cut totals:  " + " ".join("%s=%d" % (k, ct[k]) for k in keys))
    print("ROWS WITH A PATH-FAILURE LINE OUTSIDE ANY CUT (row config nodes hostload kind outcome):")
    for p in rows:
        nat = dict(kv.split("=") for kv in p[12].split())
        if not any(int(nat.get(k, 0)) for k in ("conn_error", "ping_timeout", "recovery_timeout", "failing_path")):
            continue
        print("ROW %s %s n=%s hostload=%s %s %s | %s" % (p[0], p[1], p[2], p[3], p[4], p[5], p[12]))
        for e in p[14].split(" ## ")[:12]:
            print("   EV " + e)
            if journal and "|" in e:
                t = e.split("|")[0]
                try:
                    jt = dt.datetime.strptime(t, "%Y-%m-%dT%H:%M:%SZ")
                except ValueError:
                    continue
                cmd = ["journalctl", "-k", "--no-pager", "-o", "short-iso",
                       "--since", (jt - dt.timedelta(seconds=10)).strftime("%Y-%m-%d %H:%M:%S UTC"),
                       "--until", (jt + dt.timedelta(seconds=10)).strftime("%Y-%m-%d %H:%M:%S UTC")]
                try:
                    jo = subprocess.run(cmd, capture_output=True, text=True, errors="replace", timeout=60).stdout
                except subprocess.TimeoutExpired:
                    print("      HOST journal: bound (60 s) reached")
                    continue
                hl = [x for x in jo.splitlines() if re.search(r"Aborted cmd|TM fn|Freeing session|close_conn|"
                                                               r"[Cc]onnection.*clos|nop.?in|timeout", x)]
                print("      HOST scst lines +-10s: %d" % len(hl))
                for x in hl[:6]:
                    print("      HOST " + x[:200])


def cmd_coverage():
    """does every node's kept ring reach back to its row's start?  A ring that wrapped after the row began cannot
    show the row's early lines, so a zero from it is not a zero.  Reads only the first stamped line of each ring."""
    rows = load_rows()
    full = part = 0
    late = []
    for r in rows:
        logs = sorted(f for f in os.listdir(r["ev"]) if re.fullmatch(r"kernlog_test\d+\.gz", f))
        bad = []
        for f in logs:
            first = None
            try:
                import gzip
                with gzip.open(os.path.join(r["ev"], f), "rt", errors="replace") as fh:
                    for i, line in enumerate(fh):
                        m = TS.match(line)
                        if m:
                            first = dt.datetime.strptime(" ".join(m.group(1).split()), "%a %b %d %H:%M:%S %Y")
                            break
                        if i > 2000:
                            break
            except OSError:
                pass
            if first is None or first > r["start"]:
                bad.append("%s:%s" % (f[len("kernlog_"):-len(".gz")], first.strftime("%H:%M:%S") if first else "none"))
        if bad:
            part += 1
            late.append("%s start=%s late_rings=%d [%s]" % (os.path.basename(r["ev"]), r["start"].strftime("%H:%M:%S"),
                                                          len(bad), " ".join(bad[:8])))
        else:
            full += 1
    print("COVERAGE rows=%d every_ring_reaches_row_start=%d rows_with_a_late_ring=%d" % (len(rows), full, part))
    for x in late:
        print("  LATE " + x)


def cmd_hostscst(argv):
    """the target's own task-management lines inside each natural row's window, from the row's own nodes.
    argv[0]: a dump of 'journalctl -k -o short-iso-precise -g "TM fn|..."' (host clock, with its UTC offset).
    scst_rx_mgmt_fn names the function and the initiator: ABORT_TASK/0, ABORT_TASK_SET/1, LUN_RESET/4,
    TARGET_RESET/5 come from an initiator that timed a command out (a slow path); NEXUS_LOSS_SESS/6 is a session
    ending (a failed path, or a logout).  Each is reported with where it falls: before the row's first round mark
    on that node (prep or mount), or inside the rounds."""
    rx = re.compile(r"^(\S+) \S+ kernel: .*scst_rx_mgmt_fn:\d+:TM fn (\w+)/(\d+) .*initiator \S*:(test\d+)-mxfs-node")
    ev = []
    with open(argv[0], errors="replace") as f:
        for line in f:
            m = rx.match(line)
            if not m:
                continue
            t = dt.datetime.fromisoformat(m.group(1)).astimezone(dt.timezone.utc).replace(tzinfo=None)
            ev.append((t, m.group(2), int(m.group(3)), m.group(4)))
    ev.sort()
    # --all: the injected rows too (the positive control: their cuts must show here as session losses)
    rows = [r for r in load_rows() if "--all" in argv or "MXFS_INJECT_PATH_FLAP" not in r["variant"]]
    tot = {}
    print("HOSTSCST tm_lines=%d rows=%d%s" % (len(ev), len(rows), " (natural and injected)" if "--all" in argv else
                                             " (natural)"))
    for r in rows:
        nodes = {f[len("kernlog_"):-len(".gz")] for f in os.listdir(r["ev"]) if re.fullmatch(r"kernlog_test\d+\.gz", f)}
        end = r["end"] or r["start"] + dt.timedelta(minutes=10)
        mine = [e for e in ev if r["start"] <= e[0] <= end and e[3] in nodes]
        if not mine:
            continue
        # the row's first round mark (rank 1's 'PHASE=create-start' r=1) read from test1's ring when it reaches it
        r1 = None
        try:
            out = subprocess.run(["zgrep", "-a", "-m1", "mxfs-DRCph r=1 rank=1 PHASE=create-start",
                                  os.path.join(r["ev"], "kernlog_test1.gz")], capture_output=True, text=True,
                                 errors="replace", timeout=60).stdout
            m = TS.match(out)
            if m:
                r1 = dt.datetime.strptime(" ".join(m.group(1).split()), "%a %b %d %H:%M:%S %Y")
        except subprocess.TimeoutExpired:
            pass
        for e in mine:
            where = "unknown" if r1 is None else ("prep" if e[0] < r1 else "rounds")
            k = (e[1], where)
            tot[k] = tot.get(k, 0) + 1
        kinds = {}
        for e in mine:
            kinds[e[1]] = kinds.get(e[1], 0) + 1
        print("ROW %s hostload=%s round1=%s %s" % (os.path.basename(r["ev"]), r["hostload"],
                                                  r1.strftime("%H:%M:%S") if r1 else "unread",
                                                  " ".join("%s=%d" % kv for kv in sorted(kinds.items()))))
        for e in [x for x in mine if r1 is None or x[0] >= r1][:6]:
            print("   IN-ROUNDS %s %s/%d %s" % (e[0].strftime("%H:%M:%S.%f")[:-3], e[1], e[2], e[3]))
    print("TOTALS " + " ".join("%s@%s=%d" % (k[0], k[1], v) for k, v in sorted(tot.items())))


def main(argv):
    if len(argv) < 2:
        sys.exit(__doc__)
    if argv[1] == "rows":
        cmd_rows()
    elif argv[1] == "coverage":
        cmd_coverage()
    elif argv[1] == "hostscst":
        cmd_hostscst(argv[2:])
    elif argv[1] == "walk":
        cmd_walk(argv[2:])
    elif argv[1] == "summary":
        cmd_summary(argv[2:])
    else:
        sys.exit(__doc__)


if __name__ == "__main__":
    main(sys.argv)
