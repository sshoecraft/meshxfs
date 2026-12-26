#!/usr/bin/env python3
"""Read a path_fabric batch's rows for the heartbeat and lease evidence its readings name.

    python3 tests/path_fabric_grade.py <board dir>... [--window 20]

Each board dir is /mxfs/evidence/board_<label>_path_fabric (row.log and kmsg_<host>_fromnode.gz).
For each row this prints the RESULT line and every STALL line of row.log, then per host, from the
host's kernel log cut at the row's own PF-MARK line (the followed log holds every line since boot):

  - the row's 'Failing path' lines, and for each of the last two (one per network the row took
    down) the window of --window seconds before it: the largest P-HB-IO-LATE held_ms in it, the
    count of P-HB-IO-ABANDON by op and by path_passed_over, P-FUA-READ-BOUND lines, P278-HB-STALL
    lines with their stage, P-DL-CTXLOCK-LONG lines with held_ms and taken= site;
  - in the same window, the path instrument's lines (/mxfs/evidence/lapq_pvb5.queue): the disk the
    'Failing path M:m' line names (the window's dead disk), every P-MPATH-SIBLING move, every
    P-PATH-UNANSWERED with the disk and midlayer state it passed over, and every P-MPATH-BY-CONTENT
    with its why=, ident_ms= and found=, and whether the stack dumped after it (within 80 lines)
    holds hb_io_worker_fn; every P-MPATH-MOVE-HOLD with its ms=, entry= (empty or kept) and pid=,
    and every P-MPATH-KEEP-MEET with its mover=, pid= and whether the stack dumped right after it
    holds hb_io_worker_fn (/mxfs/evidence/lapq_pvb6.queue); the window also counts lines that print
    up to 1 s after its Failing path line, where a by-content read that waited on the dead path
    returns;
  - over the whole row: P290-AUTH-SUSPENDED / -CLOSED / -WITHDRAW, P131-SELF-FENCE, 'Shutting down
    filesystem', BUG/Oops/hung task lines, every P-MPATH-SIBLING line (the path moves), and the
    first P-HB-IO-LATE / P-HB-IO-ABANDON / P-DL-CTXLOCK-LONG lines verbatim (up to --show each).

It grades no rule: it prints the lines and numbers a queue header's readings are written against
(/mxfs/evidence/lapq_pvb4.queue), for the reader to grade.  A host whose log has no PF-MARK for the
row is reported as such, and nothing is counted from it.
"""
import gzip
import os
import re
import sys

TS = re.compile(r"^\[\s*(\d+\.\d+)\]")
HELD = re.compile(r"\bheld_ms=(\d+)")
OP = re.compile(r"\bop=(\w+)")
PASSED = re.compile(r"\bpath_passed_over=(\d)")
STAGE = re.compile(r"\bstage=(\w+)")
TAKEN = re.compile(r"\btaken=(\S+)")
FAILING = re.compile(r"Failing path (\d+):(\d+)")
UNANSWERED = re.compile(r"passes over its cached path (\S+) \((\S+)\) state=(\S+) outstanding=(\d+)")
WHY = re.compile(r"\bwhy=(\S+)")
IDENT_MS = re.compile(r"\bident_ms=(-?\d+)")
FOUND = re.compile(r"\bfound=(\S+)")
SIBLING_MOVE = re.compile(r"moves from (\S+) \(passed over\) to (\S+)")
PID = re.compile(r"\bpid=(\d+)")
HOLD_MS = re.compile(r"\bms=(\d+)")
ENTRY = re.compile(r"\bentry=(\w+)")
MOVER = re.compile(r"\bmover=(\d+)")
WHOLE_ROW = [
    "P290-AUTH-SUSPENDED", "P290-AUTH-CLOSED", "P290-AUTH-WITHDRAW", "P131-SELF-FENCE",
    "Shutting down filesystem", "BUG:", "Oops", "blocked for more than",
]


def ts(line):
    m = TS.match(line)
    return float(m.group(1)) if m else None


def host_lines(path, label):
    with gzip.open(path, "rt", errors="replace") as f:
        lines = f.read().splitlines()
    mark = f"PF-MARK-path_fabric-{label}"
    idx = None
    for i, line in enumerate(lines):
        if mark in line:
            idx = i
    if idx is None:
        return None
    return lines[idx:]


def sd_name(major, minor):
    """The sd disk name of a SCSI disk's device number (major 8: sda-sdp, 65-71: sdq-sddx)."""
    if major == 8:
        idx = minor // 16
    elif 65 <= major <= 71:
        idx = 16 + (major - 65) * 16 + minor // 16
    else:
        return f"{major}:{minor}"
    name = ""
    idx += 1
    while idx > 0:
        idx, rem = divmod(idx - 1, 26)
        name = chr(ord("a") + rem) + name
    return "sd" + name


def stack_after(lines, i):
    """The stack dump_stack() printed right after line i: 'none' when no 'Call Trace:' starts within
    the next 4 lines, else whether the trace (up to its '</TASK>', at most 80 lines) holds
    hb_io_worker_fn."""
    start = None
    for j in range(i + 1, min(i + 5, len(lines))):
        if "Call Trace:" in lines[j]:
            start = j
            break
    if start is None:
        return "none"
    for line in lines[start + 1:start + 81]:
        if "hb_io_worker_fn" in line:
            return "hb_io_worker_fn"
        if "</TASK>" in line:
            break
    return "no-hb_io_worker_fn"


def path_window(lines, t1, width, failing_line):
    """The path instrument's lines in the window (t1 - width, t1 + 1]."""
    t0 = t1 - width
    out = []
    fm = FAILING.search(failing_line)
    dead = sd_name(int(fm.group(1)), int(fm.group(2))) if fm else "?"
    out.append(f"      path window: dead_disk={dead} (from '{fm.group(0) if fm else failing_line[:60]}')")
    for i, line in enumerate(lines):
        t = ts(line)
        if t is None or t <= t0 or t > t1 + 1.0:
            continue
        if "P-MPATH-MOVE-HOLD" in line:
            pid = (PID.search(line) or [None, "?"])[1]
            hms = (HOLD_MS.search(line) or [None, "?"])[1]
            ent = (ENTRY.search(line) or [None, "?"])[1]
            out.append(f"        {t:.2f} MOVE-HOLD ms={hms} entry={ent} pid={pid}")
        elif "P-MPATH-KEEP-MEET" in line and " site" not in line.split("P-MPATH-KEEP-MEET", 1)[1][:6]:
            pid = (PID.search(line) or [None, "?"])[1]
            mover = (MOVER.search(line) or [None, "?"])[1]
            out.append(f"        {t:.2f} KEEP-MEET mover={mover} pid={pid} stack={stack_after(lines, i)}")
        elif "P-DL-CTXLOCK-LONG" in line:
            pid = (PID.search(line) or [None, "?"])[1]
            h = (HELD.search(line) or [None, "?"])[1]
            tk = (TAKEN.search(line) or [None, "?"])[1]
            out.append(f"        {t:.2f} CTXLOCK-LONG held_ms={h} taken={tk} pid={pid}")
        elif "P278-HB-STALL" in line:
            st = (STAGE.search(line) or [None, "?"])[1]
            out.append(f"        {t:.2f} HB-STALL stage={st}")
        elif "P-MPATH-SIBLING" in line:
            m = SIBLING_MOVE.search(line)
            if m:
                out.append(f"        {t:.2f} SIBLING-MOVE from={m.group(1)} to={m.group(2)}")
            else:
                out.append(f"        {t:.2f} SIBLING {line.strip()[line.find('P-MPATH-SIBLING'):][:200]}")
        elif "P-PATH-UNANSWERED" in line:
            m = UNANSWERED.search(line)
            if m:
                side = "DEAD" if m.group(2) == dead else "OTHER"
                out.append(f"        {t:.2f} UNANSWERED path={m.group(1)} disk={m.group(2)}({side}) "
                           f"state={m.group(3)} outstanding={m.group(4)}")
            else:
                out.append(f"        {t:.2f} UNANSWERED (unparsed) {line.strip()[:200]}")
        elif "P-MPATH-BY-CONTENT" in line and " site" not in line.split("P-MPATH-BY-CONTENT", 1)[1][:6]:
            why = (WHY.search(line) or [None, "?"])[1]
            ims = (IDENT_MS.search(line) or [None, "?"])[1]
            found = (FOUND.search(line) or [None, "?"])[1]
            stack = "n/a"
            if ims != "?" and int(ims) >= 1000:
                tail = lines[i + 1:i + 81]
                stack = "hb_io_worker_fn" if any("hb_io_worker_fn" in l for l in tail) else "no-hb_io_worker_fn"
            when = "at/after-failing-1s" if t >= t1 - 1.0 else "before"
            out.append(f"        {t:.2f} BY-CONTENT why={why} ident_ms={ims} found={found} "
                       f"stack={stack} printed={when}")
    return out


def window_report(lines, t1, width, show):
    t0 = t1 - width
    late = []
    abandon = {}
    passed = {}
    bound = 0
    stalls = []
    ctx = []
    for line in lines:
        t = ts(line)
        if t is None or t < t0 or t > t1:
            continue
        if "P-HB-IO-LATE" in line:
            m = HELD.search(line)
            if m:
                late.append(int(m.group(1)))
        elif "P-HB-IO-ABANDON" in line:
            op = (OP.search(line) or [None, "?"])[1]
            abandon[op] = abandon.get(op, 0) + 1
            p = (PASSED.search(line) or [None, "?"])[1]
            passed[p] = passed.get(p, 0) + 1
        elif "P-FUA-READ-BOUND" in line:
            bound += 1
        elif "P278-HB-STALL" in line:
            stalls.append(line.strip())
        elif "P-DL-CTXLOCK-LONG" in line:
            ctx.append(line.strip())
    out = [f"      window {t0:.1f}-{t1:.1f}: max_late_held_ms={max(late) if late else 0} late_n={len(late)} "
           f"abandon_by_op={abandon or '{}'} abandon_by_passed_over={passed or '{}'} fua_read_bound={bound} "
           f"hb_stall={len(stalls)} ctxlock_long={len(ctx)}"]
    for s in stalls[:show]:
        st = (STAGE.search(s) or [None, "?"])[1]
        out.append(f"        HB-STALL stage={st}: {s[:300]}")
    for c in ctx[:show]:
        h = (HELD.search(c) or [None, "?"])[1]
        tk = (TAKEN.search(c) or [None, "?"])[1]
        out.append(f"        CTXLOCK held_ms={h} taken={tk}: {c[:300]}")
    return out


def main(argv):
    width = 20.0
    show = 6
    dirs = []
    i = 0
    while i < len(argv):
        if argv[i] == "--window" and i + 1 < len(argv):
            width = float(argv[i + 1])
            i += 2
            continue
        if argv[i] == "--show" and i + 1 < len(argv):
            show = int(argv[i + 1])
            i += 2
            continue
        dirs.append(argv[i])
        i += 1
    if not dirs:
        print(__doc__.strip())
        return 2
    for d in dirs:
        base = os.path.basename(os.path.normpath(d))
        m = re.match(r"board_(.+)_path_fabric$", base)
        label = m.group(1) if m else base
        print(f"=== ROW {label} ({d})")
        rowlog = os.path.join(d, "row.log")
        if os.path.exists(rowlog):
            with open(rowlog, errors="replace") as f:
                for line in f.read().splitlines():
                    if line.startswith("RESULT:"):
                        print(f"  {line[:400]}")
                    elif " STALL max_ms=" in line or "FAIL " in line:
                        print(f"  {line.strip()[:300]}")
        else:
            print("  (no row.log)")
        for name in sorted(os.listdir(d)):
            hm = re.match(r"kmsg_(.+)_fromnode\.gz$", name)
            if not hm:
                continue
            host = hm.group(1)
            lines = host_lines(os.path.join(d, name), label)
            if lines is None:
                print(f"  host {host}: NO PF-MARK for {label}: nothing counted")
                continue
            failing = [(ts(l), l.strip()) for l in lines if "Failing path" in l and ts(l) is not None]
            print(f"  host {host}: lines_from_mark={len(lines)} failing_path_lines={len(failing)}")
            for t, l in failing[-2:]:
                print(f"    {l[:200]}")
                for o in window_report(lines, t, width, show):
                    print(o)
                for o in path_window(lines, t, width, l):
                    print(o)
            counts = {k: sum(1 for l in lines if k in l) for k in WHOLE_ROW}
            print("    whole row: " + " ".join(f"{k.strip(':')}={v}" for k, v in counts.items()))
            for tag in ("P-MPATH-SIBLING",):
                for l in [l for l in lines if tag in l][:show]:
                    print(f"    {l.strip()[:240]}")
            for tag in ("P-HB-IO-ABANDON", "P-HB-IO-LATE", "P-DL-CTXLOCK-LONG", "P290-AUTH-CLOSED"):
                hits = [l for l in lines if tag in l]
                for l in hits[:show]:
                    print(f"    {l.strip()[:260]}")
                if len(hits) > show:
                    print(f"    ... {len(hits) - show} more {tag} line(s)")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
