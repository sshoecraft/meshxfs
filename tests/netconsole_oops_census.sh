#!/bin/bash
# tests/netconsole_oops_census.sh [--all] -- every kernel oops the lab's netconsole caught, grouped by signature and
# accounted against the defect queue, the CHANGELOG, or a verification control that expected it.
#
# WHY.  The mxfs_agifc_audit NULL dereference fixed on 2026-11-09 had sat in /mxfs/evidence/netconsole.log since
# 2026-10-05..08 with no record: after an oops a node's harness kmsg capture comes back empty, so the only copy of the
# crash is the host-side netconsole log, and nothing read it.  This reads it.
#
# WHAT.  Each event starts at a 'BUG:', 'Oops:', 'general protection fault' or 'kernel BUG at' line in
# /mxfs/evidence/netconsole.log (and netconsole.log.N / .gz copies beside it).  The lines are the nodes' raw kernel log
# with boot-relative stamps and no node name, so each event carries: its line number; the wall time of the nearest
# preceding wall-clock line (the listener's '-- listener started <iso> --' or a socat line) as 'after <time>'; the
# Comm and PID; the RIP (symbol+offset, or the raw address when the code is gone: an instruction fetch from a module
# that was unloaded); and the call trace's first [mxfs] frame and top frames.  SIGNATURE = the RIP symbol (or
# 'raw:<fault kind>' when the RIP has no symbol) + the first [mxfs] frame (or 'nomxfs' for a host-kernel oops).
#
# ACCOUNTING, per signature, from tests/netconsole_oops_census.map (one line each: <signature> <kind> <ref> [note]):
#   record <D-ID>         an OPEN record in data/defects.json names it (checked: the id is in the queue)
#   changelog <version>   a CHANGELOG.md entry disposed it FIXED AND VERIFIED (checked: the version heading exists and
#                         the entry names the symbol)
#   control <lapq-label>  a verification control that expected the oops (checked: /mxfs/evidence/lapq_<label>.log exists
#                         and carries a REPRODUCED line)
# A signature with no valid map line is UNACCOUNTED; the script also prints the records and CHANGELOG versions whose
# text names the signature's symbols, as candidates (never as an accounting by themselves).
# Exit 0 when every signature is accounted, 1 while any is UNACCOUNTED, any event RECURRED-AFTER-FIX, or any event is
# AMBIGUOUS (its window straddles its fix's verification and no evidence places it), 2 when the log cannot be read.
# Bounds: reads files only; ~30 MB of log in a few seconds.
set -u
REPO=$(cd "$(dirname "$0")/.." && pwd)
LOG=${NETCONSOLE_LOG:-/mxfs/evidence/netconsole.log}
MAP=${CENSUS_MAP:-$REPO/tests/netconsole_oops_census.map}
[ -r "$LOG" ] || { echo "census: cannot read $LOG"; exit 2; }
exec python3 -I - "$LOG" "$MAP" "$REPO" "${1:-}" <<'PY'
import glob, gzip, json, os, re, sys

log, mapf, repo, mode = sys.argv[1], sys.argv[2], sys.argv[3], sys.argv[4]
# the rotated copies, the texts recovered from listeners that had been writing to deleted files
# (netconsole_recovered_*.log beside the log: 2026-10-17..11-06 reached no live file), then the log
base = os.path.splitext(log)[0]
files = sorted(glob.glob(log + ".*"), reverse=True) + sorted(glob.glob(base + "_recovered_*.log")) + [log]

START = re.compile(r'\] (BUG: .*|Oops: .*|general protection fault.*|kernel BUG at .*)$')
WALL1 = re.compile(r'-- listener started (\S+) --')
WALL2 = re.compile(r'^(\d{4}/\d\d/\d\d \d\d:\d\d:\d\d) socat')
RIP = re.compile(r'RIP: \d+:(\S+)')
COMM = re.compile(r'CPU: \d+ (?:UID: \d+ )?PID: (\d+) Comm: (\S+)')
FRAME = re.compile(r'\]\s+(\?\s+)?([A-Za-z_.][\w.]*\+0x[0-9a-f]+/0x[0-9a-f]+)(\s+\[(\w+)\])?')
# the kernel's own per-boot oops count: 'Oops: 0003 [#1]', 'invalid opcode: 0000 [#1]', 'stack guard page: 0000 [#7]'
OOPSN = re.compile(r': [0-9a-f]{4} \[#(\d+)\]')

def lines_of(p):
    op = gzip.open if p.endswith(".gz") else open
    with op(p, "rt", errors="replace") as f:
        for i, l in enumerate(f, 1):
            yield p, i, l.rstrip("\n")

import datetime

def iso2ep(s):
    try:
        return datetime.datetime.strptime(s.replace("Z", ""), "%Y-%m-%dT%H:%M:%S").replace(
            tzinfo=datetime.timezone.utc).timestamp()
    except Exception:
        try:
            return datetime.datetime.strptime(s, "%Y/%m/%d %H:%M:%S").replace(
                tzinfo=datetime.timezone.utc).timestamp()
        except Exception:
            return None

EPOCH = re.compile(r'\brealns=(\d{19})|\brealms=(\d{13})\b')
STAMP = re.compile(r'(?:NCREACH|PF-MARK|MARK)[\w-]*?-(\d{8}T\d{6}Z)')
BOOT = re.compile(r'^\[\s*(\d+\.\d+)\]')
import calendar, time as _time

def stamp_ep(s):
    return calendar.timegm(_time.strptime(s, "%Y%m%dT%H%M%SZ"))

# ANCHORS: lines that carry both the node's boot seconds and a wall time (an mxfs line's realns=/realms=, a
# harness marker with a UTC stamp such as NCREACH-/PF-MARK-...-YYYYMMDDTHHMMSSZ).  An event's wall time is the
# nearest earlier anchor's wall time plus the boot-seconds difference, when that difference is under two hours
# and not negative (a negative one is another node's boot or a reboot).
anchors = []

def anchor_time(i, boot_s):
    for (ai, ab, ae) in reversed(anchors):
        if i - ai > 20000:
            break
        d = boot_s - ab
        if 0 <= d < 7200:
            return ae + d
    return None
events, wall, cur, anchors, last_path, pending = [], "?", None, [], None, []
def close_pending(bound):
    """each event's upper time bound: the next wall line after it in its file, else the file's mtime"""
    for e in pending:
        e["before"] = bound
    del pending[:]
def file_end(p):
    """a file's last possible event time: its mtime, or for a recovered text named
    netconsole_recovered_<start>_<end>.log the end of its <end> day if that is earlier (its listener lost the port
    to the next one then)"""
    t = os.path.getmtime(p)
    m = re.search(r'_recovered_\d{8}_(\d{8})\.log$', p)
    if m:
        t = min(t, calendar.timegm(_time.strptime(m.group(1), "%Y%m%d")) + 86399)
    return t
for p, i, l in (x for f in files for x in lines_of(f)):
    if p != last_path:
        if last_path:
            close_pending(file_end(last_path))
        last_path, anchors, wall = p, [], "?"
    m = WALL1.search(l) or WALL2.search(l)
    if m:
        wall = m.group(1)
        close_pending(iso2ep(wall))
    b = BOOT.search(l)
    boot_s = float(b.group(1)) if b else None
    if b:
        m = EPOCH.search(l)
        ep = (int(m.group(1)) / 1e9 if m.group(1) else int(m.group(2)) / 1e3) if m else None
        if ep is None:
            m = STAMP.search(l)
            ep = stamp_ep(m.group(1)) if m else None
        if ep:
            anchors.append((i, boot_s, ep))
            if len(anchors) > 400:
                del anchors[:200]
    m = START.search(l)
    if m and not (cur and i - cur["line"] <= 6 and cur["path"] == p):
        # 'BUG: unable to handle ...' and its 'Oops:' a few lines later are ONE event
        # the event's time from the nearest earlier anchor (see ANCHORS), else unknown (its 'after' wall
        # line is then a lower bound only)
        t = anchor_time(i, boot_s) if boot_s is not None else None
        aft = iso2ep(wall) if wall != "?" else None
        if t and aft and t < aft - 60:
            t = None            # an anchor from another node or boot: earlier than the event can be
        cur = {"path": p, "file": os.path.basename(p), "line": i, "after": wall, "head": m.group(1)[:90],
               "t": t, "before": None, "oopsn": 0, "primary": None,
               "rip": "", "comm": "", "pid": "", "frames": [], "mxfs": "", "intrace": False}
        m = OOPSN.search(l)
        if m:
            cur["oopsn"] = int(m.group(1))
        events.append(cur)
        pending.append(cur)
        continue
    if not cur or i - cur["line"] > 80:
        continue
    if not cur["oopsn"] and i - cur["line"] <= 6:
        m = OOPSN.search(l)
        if m:
            cur["oopsn"] = int(m.group(1))
    if not cur["rip"]:
        m = RIP.search(l)
        if m:
            cur["rip"] = m.group(1)
    if not cur["comm"]:
        m = COMM.search(l)
        if m:
            cur["pid"], cur["comm"] = m.group(1), m.group(2)
    if "Call Trace:" in l:
        cur["intrace"] = True
        continue
    if cur["intrace"]:
        if "</TASK>" in l or "---[ end trace" in l:
            cur["intrace"] = False
            continue
        m = FRAME.search(l)
        if m and not m.group(1):
            fr = m.group(2).split("+")[0]
            if len(cur["frames"]) < 6:
                cur["frames"].append(fr + ("[mxfs]" if m.group(4) == "mxfs" else ""))
            if m.group(4) == "mxfs" and not cur["mxfs"]:
                cur["mxfs"] = fr

if last_path:
    close_pending(file_end(last_path))

MODTEXT = re.compile(r'unable to handle page fault for address: ffffffffc')

def sig(e):
    r = e["rip"].split("+")[0] if e["rip"] else ""
    if not r or r.startswith("0x"):
        # a fault at a module-space address with no symbol to name it: code of a module that is no
        # longer loaded (instruction fetch, PTE 0), whatever the line split gave the event
        if MODTEXT.search(e["head"]) or e["rip"].startswith("0xffffffffc") or e["comm"] == "mxfs-worker":
            r = "raw:module-text-fault"
        else:
            r = "raw:norip"
    return r + "|" + (e["mxfs"] or "nomxfs")

# CASCADES.  After an oops the task keeps running on a broken kernel (a runaway write has corrupted memory, a lock
# is held forever) and oopses again: the kernel numbers them [#2], [#3]... in the same boot.  Such an event is a
# consequence of the chain's first oops, not a crash of its own, so it is grouped under the primary's signature and
# never judged a recurrence of some other fix.  Linked only on the kernel's own evidence: the same file, the same
# PID, a strictly larger oops count than the chain's previous event, within 50000 lines (one boot's burst).
last_by_pid = {}
for e in events:
    k = (e["path"], e["pid"])
    prev = last_by_pid.get(k) if e["pid"] else None
    if (prev and e["oopsn"] > 1 and prev["oopsn"] and prev["oopsn"] < e["oopsn"]
            and e["line"] - prev["line"] < 50000):
        e["primary"] = prev["primary"] or prev
    if e["pid"]:
        last_by_pid[k] = e

groups = {}
for e in events:
    groups.setdefault(sig(e["primary"] or e), []).append(e)

# the map, the queue, the CHANGELOG
mp = {}
if os.path.exists(mapf):
    for l in open(mapf):
        l = l.strip()
        if not l or l.startswith("#"):
            continue
        w = l.split(None, 3)
        if len(w) >= 3:
            mp.setdefault(w[0], []).append((w[1], w[2], w[3] if len(w) > 3 else ""))
sys.path.insert(0, os.path.join(repo, "tools"))
try:
    import defects as dq
    recs = {r["id"]: json.dumps(r) for r in dq.load()["defects"]}
except Exception as ex:
    print("census: cannot read the defect queue: %s" % ex)
    sys.exit(2)
cl = open(os.path.join(repo, "CHANGELOG.md"), errors="replace").read()
heads = [(m.start(), m.group(0)) for m in re.finditer(r'(?m)^## .*$', cl)]

def cl_entry(ver):
    for k, (pos, h) in enumerate(heads):
        if re.search(r'\b' + re.escape(ver) + r'\b', h):
            end = heads[k + 1][0] if k + 1 < len(heads) else len(cl)
            return cl[pos:end]
    return None

def ep2iso(t):
    return datetime.datetime.fromtimestamp(t, datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ") if t else "-"

def parse_note(note):
    """'[verified:<iso>] [attest:<file>:<line>,...] [oldbuild:<file>:<line>,...] [phrase:<text to the end>]' -> dict

    attest:   the event happened before the fix's verification (its date placed from evidence)
    oldbuild: the event ran a module OLDER than the fix whatever its date (a released old build loaded on purpose,
              identified from evidence such as the trace's symbol sizes against that release's saved module), so it
              is not a recurrence even when it is dated after the fix
    """
    d, rest = {"verified": None, "attest": set(), "oldbuild": set(), "phrase": ""}, note.strip()
    while rest and not rest.startswith("phrase:"):
        tok, _, rest = rest.partition(" ")
        if tok.startswith("verified:"):
            d["verified"] = iso2ep(tok[len("verified:"):])
        elif tok.startswith("attest:"):
            d["attest"] |= set(x for x in tok[len("attest:"):].split(",") if x)
        elif tok.startswith("oldbuild:"):
            d["oldbuild"] |= set(x for x in tok[len("oldbuild:"):].split(",") if x)
        rest = rest.strip()
    if rest.startswith("phrase:"):
        d["phrase"] = rest[len("phrase:"):].strip()
    return d

def split_note(note):
    d = parse_note(note)
    return d["verified"], d["phrase"]

def windows(label):
    """a control queue's [start, end] windows from its log (QUEUE START .. QUEUE DONE)"""
    p, out, st = "/mxfs/evidence/lapq_%s.log" % label, [], None
    if not os.path.exists(p):
        return out
    for l in open(p, errors="replace"):
        m = re.search(r'(\d{4}-\d\d-\d\dT\d\d:\d\d:\d\dZ)\s*$', l.strip())
        if l.startswith("QUEUE START") and m:
            st = iso2ep(m.group(1))
        elif l.startswith("QUEUE DONE") and m and st:
            out.append((st - 60, iso2ep(m.group(1)) + 60))
            st = None
    return out

def check(kind, ref, syms, note=""):
    ver, ph = split_note(note)
    if kind == "record":
        return (ref in recs, "open record %s" % ref if ref in recs else "record %s is NOT in the queue" % ref)
    if kind == "changelog":
        ent = cl_entry(ref)
        if ent is None:
            return (False, "no CHANGELOG heading for %s" % ref)
        if not ver:
            # without the fix's verification point no event can be judged a recurrence: fail closed
            return (False, "CHANGELOG %s line has no verified:<iso> point" % ref)
        vtxt = " (verified %s)" % ep2iso(ver)
        if ph:
            # a signature the entry does not name by symbol (a raw RIP, or a stack whose top frames are
            # the scheduler's): the map line names the entry's own words for it
            return (ph in ent, "CHANGELOG %s says '%s'%s" % (ref, ph[:50], vtxt) if ph in ent else
                    "CHANGELOG %s does not contain '%s'" % (ref, ph[:60]))
        named = [s for s in syms if s and s in ent]
        return (bool(named), "CHANGELOG %s names %s%s" % (ref, ",".join(named), vtxt) if named else
                "CHANGELOG %s does not name %s" % (ref, ",".join(s for s in syms if s)))
    if kind == "control":
        p = "/mxfs/evidence/lapq_%s.log" % ref
        q = "/mxfs/evidence/lapq_%s.queue" % ref
        rep = os.path.exists(p) and "REPRODUCED" in open(p, errors="replace").read()
        rd = bool(ph) and os.path.exists(q) and ph in open(q, errors="replace").read()
        ok = (rep or rd) and bool(windows(ref))
        why = "REPRODUCED in its log" if rep else "its READ says '%s'" % ph[:40]
        return (ok, "control lapq_%s (%s)" % (ref, why) if ok else
                "control lapq_%s: no window, or neither REPRODUCED nor the READ phrase" % ref)
    return (False, "unknown map kind %s" % kind)

unacc = recurred = 0
ambiguous_total = [0]
print("NETCONSOLE OOPS CENSUS: %d events, %d signatures (%s)" % (len(events), len(groups), ", ".join(os.path.basename(f) for f in files)))
for s, ev in sorted(groups.items(), key=lambda kv: -len(kv[1])):
    rip, mx = s.split("|")
    syms = [x for x in (rip if not rip.startswith("raw:") else "", mx if mx != "nomxfs" else "") if x]
    lines = mp.get(s, [])
    verdicts = [check(k, r, syms, note) + (k, r, note) for k, r, note in lines]
    good = [v for v in verdicts if v[0]]
    # per event: inside an accepted control's window; after an accepted fix's verification point (a
    # recurrence: the fix did not hold); before it; or undated (no epoch line before it)
    ctl = [(v[3], windows(v[3])) for v in good if v[2] == "control"]
    notes = [parse_note(v[4]) for v in good if v[2] == "changelog"]
    vers = [n["verified"] for n in notes if n["verified"]]
    attest = set().union(*[n["attest"] for n in notes]) if notes else set()
    oldbuild = set().union(*[n["oldbuild"] for n in notes]) if notes else set()
    fixedat = min(vers) if vers else None
    rec_ev, amb_ev = [], []
    for e in ev:
        aft = iso2ep(e["after"]) if e["after"] != "?" else None
        if e["primary"]:
            # a later oops of the same task in the same boot: it shares its primary's accounting
            e["cls"] = "cascade[#%d] of %s:%d" % (e["oopsn"], e["primary"]["file"], e["primary"]["line"])
            continue
        e["cls"] = "undated"
        if "%s:%d" % (e["file"], e["line"]) in oldbuild:
            # attested on the map, from evidence, to have run a module older than the fix
            e["cls"] = "old-build(attested on the map)"
            continue
        for lab, ws in ctl:
            if e["t"] and any(a <= e["t"] <= b for a, b in ws):
                e["cls"] = "control:" + lab
        if e["cls"] == "undated" and fixedat:
            if e["t"]:
                e["cls"] = "RECURRED-AFTER-FIX" if e["t"] > fixedat else "before-fix"
            elif aft and aft > fixedat:
                e["cls"] = "RECURRED-AFTER-FIX"
            elif e["before"] and e["before"] <= fixedat:
                e["cls"] = "before-fix(window)"
            elif "%s:%d" % (e["file"], e["line"]) in attest:
                e["cls"] = "before-fix(attested on the map)"
            else:
                e["cls"] = "AMBIGUOUS(window %s..%s straddles the fix)" % (ep2iso(aft), ep2iso(e["before"]))
        elif e["cls"] == "undated" and e["t"]:
            e["cls"] = "dated"
        if e["cls"] == "RECURRED-AFTER-FIX":
            rec_ev.append(e)
        elif e["cls"].startswith("AMBIGUOUS"):
            amb_ev.append(e)
    status = ("ACCOUNTED: " + "; ".join(v[1] for v in good)) if good else "UNACCOUNTED"
    if rec_ev:
        status = "RECURRED-AFTER-FIX (%d event(s) after the fix's verification %s) -- %s" % (len(rec_ev), ep2iso(fixedat), status)
    elif amb_ev:
        # a window that cannot be placed on one side of the fix is neither a recurrence nor a pass: printed
        # and counted, for a dating anchor or the map's attestation (from evidence) to place it
        status = "AMBIGUOUS (%d event(s) whose time window straddles the fix's verification %s) -- %s" % (
            len(amb_ev), ep2iso(fixedat), status)
        ambiguous_total[0] += len(amb_ev)
    ncasc = sum(1 for e in ev if e["primary"])
    print("\n== %s  events=%d%s  %s" % (s, len(ev), " (%d cascade)" % ncasc if ncasc else "", status))
    for v in verdicts:
        if not v[0]:
            print("   map line rejected: %s" % v[1])
    lead = rec_ev + [e for e in amb_ev if e not in rec_ev]
    ordered = [e for e in ev if not e["primary"]] + [e for e in ev if e["primary"]]
    shown = ordered if mode == "--all" else (lead + [e for e in ordered if e not in lead])[:max(4, len(lead))]
    for e in shown:
        print("   %s:%d t=%s after %s [%s] comm=%s pid=%s rip=%s | %s | frames %s" % (
            e["file"], e["line"], ep2iso(e["t"]), e["after"], e["cls"], e["comm"], e["pid"], e["rip"] or "-",
            e["head"][:50], " < ".join(e["frames"])))
    if len(ev) > len(shown):
        print("   ... %d more (--all)" % (len(ev) - len(shown)))
    if rec_ev:
        recurred += 1
    if not good:
        unacc += 1
        cands = [i for i, t in recs.items() if any(x in t for x in syms)] if syms else []
        cver = []
        for k, (pos, h) in enumerate(heads):
            end = heads[k + 1][0] if k + 1 < len(heads) else len(cl)
            if syms and any(x in cl[pos:end] for x in syms):
                cver.append(h[3:60])
            if len(cver) >= 3:
                break
        print("   candidates: records %s; changelog %s" % (cands[:5] or "-", cver or "-"))
print("\nCENSUS: %d signatures, %d accounted, %d UNACCOUNTED, %d RECURRED-AFTER-FIX, %d AMBIGUOUS event(s)" % (
    len(groups), len(groups) - unacc, unacc, recurred, ambiguous_total[0]))
# An AMBIGUOUS event (its time window straddles its fix's verification) is neither a pass nor a recurrence: it is not
# accounted until evidence places it on one side (a dating anchor, or an attest: on the map read from that evidence),
# so it fails the census like an UNACCOUNTED signature.
sys.exit(1 if unacc or recurred or ambiguous_total[0] else 0)
PY
