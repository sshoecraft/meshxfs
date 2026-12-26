#!/usr/bin/env python3
"""Grade a slot-churn queue under dl_hb_beat_thread (lapq_bwk5) by the READ frozen
in its queue header, from the node streams tests/node_kmsg_keep.sh kept.

Usage: tests/bwk_churn_grade.py <keep-dir> <arm>[,<arm>...]
  e.g. tests/bwk_churn_grade.py /mxfs/evidence/bwk5f2_keep F,C,F

A node's /root/dmesg.stream holds every kernel line since its boot, so the keep
taken after the LAST run of a queue holds all of the queue's runs.  Each prep
reloads the module, and the module prints P-HOSTID-LOAD once per load, so the
stream is cut there: load N to load N+1 is run N, whose arm is the Nth one named.
A run's segment therefore ends with the unmount the NEXT prep made (the unmount
tail prints P-HB-BEAT-THREAD again in F, in that run's own segment).

Every event is matched on its tag (the token after 'mxfs: ', 'mxfs: disklock: ' or
'mxfs (dev): MXFS: '), never on a substring of the line: one line's prose names
other tags (P-HB-MONSLOW ends '... (P-HB-MON-STUCK)').

Per run it prints VALID, the FIX FAIL classes (F), the LOST-CAW lines (each with
whether the node's own late beat or a peer's write explains it, as far as the
node's own lines show), INTEGRITY lines and the COUNTED lines of the READ.
"""
import glob
import gzip
import os
import re
import sys

TS = re.compile(r"^\[\s*(\d+\.\d+)\]")
TAG = re.compile(r"^\[\s*\d+\.\d+\]\s+mxfs(?: \([^)]*\))?: (?:MXFS: )?(?:disklock: |lease: |scsipr: )?"
                 r"(P[0-9]*-[A-Za-z0-9-]+)")
LOST_CAW = ("P236-RELEASE-RACE", "P99-GUARD-LOST", "P99-UNGUARD-RACED", "P130-CLAIM-RACE",
            "P305-RETIRE-OWN-CAS-LOST", "P304-RETIRE-EXPIRE-WRITEFAIL", "P304-RETIRE-COMPLETE-WRITEFAIL",
            "P236-RELINQ-FAIL", "P236-HB-CAS-RESYNC", "P303-RESTAMP-REFUSED")
RC11 = ("P304-RETIRE-COMPLETED-SELF", "P303-RETIRE-PENDING-RESTAMPED")
LEASE_LOST = ("P290-AUTH-SUSPENDED", "P290-AUTH-CLOSED", "P131-SELF-FENCE")


def ts_of(line):
    m = TS.match(line)
    return float(m.group(1)) if m else None


def tag(line):
    m = TAG.match(line)
    return m.group(1) if m else None


def field(line, name):
    m = re.search(r"\b" + re.escape(name) + r"=(\[[^\]]*\]|\S+)", line)
    return m.group(1) if m else None


def node_key(name):
    m = re.search(r"(\d+)$", name)
    return int(m.group(1)) if m else 0


def segments(path):
    """The stream cut at each module load: [lines of load 1, lines of load 2, ...]."""
    with gzip.open(path, "rt", errors="replace") as fh:
        lines = fh.read().splitlines()
    segs = []
    cur = None
    for l in lines:
        if tag(l) == "P-HOSTID-LOAD":
            cur = []
            segs.append(cur)
        if cur is not None:
            cur.append(l)
    return segs


def grade_segment(node, lines, arm, stay):
    ev = [(ts_of(l), tag(l), l) for l in lines]
    n = {}
    r = {"mounts": 0, "unmounts": 0, "fixfail": [], "lostcaw": [], "integrity": [], "stuck_why": {},
         "monslow_max": 0, "ctxlock_max": 0, "ctxlock_sites": {}, "nolock_max": 0, "invalid": [],
         "claimrace": []}
    for t, tg, l in ev:
        if "Mounting V5 Filesystem" in l:
            r["mounts"] += 1
        elif "Unmounting Filesystem" in l:
            r["unmounts"] += 1
        if re.search(r"BUG:|Oops|blocked for more than|hung_task", l):
            r["integrity"].append("%s %s" % (node, l[:220]))
        if tg is None:
            continue
        n[tg] = n.get(tg, 0) + 1
        if tg == "P-HB-MON-STUCK":
            w = field(l, "why") or "?"
            r["stuck_why"][w] = r["stuck_why"].get(w, 0) + 1
        elif tg == "P-HB-MONSLOW":
            r["monslow_max"] = max(r["monslow_max"], int(field(l, "monitor_ms") or 0))
        elif tg == "P-DL-CTXLOCK-LONG":
            r["ctxlock_max"] = max(r["ctxlock_max"], int(field(l, "held_ms") or 0))
            site = (field(l, "taken") or "?").split(":")[0]
            r["ctxlock_sites"][site] = r["ctxlock_sites"].get(site, 0) + 1
        elif tg == "P-DL-NOLOCK-READ-LONG":
            r["nolock_max"] = max(r["nolock_max"], int(field(l, "read_ms") or 0))
        if tg == "P130-CLAIM-RACE":
            # A claim race is a peer's claim of the same slot only if this node had no
            # writer of its own then: it must fall inside a claim, i.e. after the last
            # 'heartbeat stopped' (or the load) with no 'DLM initialized' in between,
            # and the claim must then end on another slot.
            idx = lines.index(l)
            before = None
            for pl in reversed(lines[:idx]):
                if "disklock: heartbeat stopped" in pl or "DLM initialized (" in pl:
                    before = pl
                    break
            got = next((field(pl.replace("(CAW, ", "("), "slot") for pl in lines[idx:] if "DLM initialized (" in pl), None)
            raced = (re.search(r"CLAIM-RACE slot (\d+)", l) or [None, "?"])[1]
            inside = before is None or "heartbeat stopped" in before
            r["claimrace"].append((node, raced, (got or "?").rstrip(","), inside, l[:200]))
        elif tg in LOST_CAW or (tg in RC11 and field(l, "rc") == "-11"):
            why = ""
            if tg == "P236-HB-CAS-RESYNC" and t is not None:
                late = [pt for pt, ptg, pl in ev if ptg == "P-HB-IO-LATE" and "op=beat" in pl
                        and pt is not None and t - 0.1 <= pt <= t]
                why = " [LATE ABANDONED BEAT: own P-HB-IO-LATE op=beat %.1f ms before]" % ((t - late[-1]) * 1000) \
                    if late else " [no own late beat within 100 ms before]"
            r["lostcaw"].append("%s %s%s" % (node, l[:230], why))
    r["n"] = n
    bt = n.get("P-HB-BEAT-THREAD", 0)
    bad_bt = n.get("P-HB-BEAT-THREAD-REFUSED", 0) + n.get("P-HB-BEAT-THREAD-FAILED", 0)
    need = 1 if stay else 4
    if arm == "F":
        if bt < need or bt < r["mounts"]:
            r["invalid"].append("%s F: P-HB-BEAT-THREAD=%d for %d mounts (needs >= %d)" % (node, bt, r["mounts"], need))
        if bad_bt:
            r["invalid"].append("%s F: P-HB-BEAT-THREAD-REFUSED/-FAILED=%d" % (node, bad_bt))
    elif bt:
        r["invalid"].append("%s C: P-HB-BEAT-THREAD=%d" % (node, bt))
    if r["mounts"] < 1:
        r["invalid"].append("%s: no mount in the segment" % node)
    # the lease-lost and monitor classes are printed in both arms; they are FIX FAILs in F
    for t, tg, l in ev:
        if tg in LEASE_LOST:
            r["fixfail"].append("%s LEASE %s" % (node, l[:230]))
        elif tg == "P-HB-MON-STUCK":
            resumed = any(ptg == "P-HB-MON-RESUMED" and pt is not None and t is not None and pt >= t
                          for pt, ptg, pl in ev)
            r["fixfail"].append("%s %s %s" % (node, "FALSE-TRIP" if resumed else "MON-STUCK-NO-RESUME", l[:230]))
        elif tg == "P-HB-MONPASS-OVER" and field(l, "renewed_past_bound") == "1":
            r["fixfail"].append("%s MONPASS-PAST-BOUND %s" % (node, l[:230]))
        elif tg == "P-HB-SLOW" and field(l, "beat_thread") == "1" and int(field(l, "lockwait_ms") or 0) >= 1000:
            r["fixfail"].append("%s OWN-LOCK %s" % (node, l[:230]))
        elif tg == "P-HB-ISSUE-GAP" and field(l, "beat_thread") == "1" and t is not None:
            gap = int(field(l, "gap_ms") or 0) / 1000.0
            cause = [1 for pt, ptg, pl in ev if pt is not None and t - gap - 0.5 <= pt <= t
                     and (ptg == "P-HB-MON-STUCK" or (ptg == "P-HB-SLOW" and field(pl, "beat_thread") == "1"))]
            if not cause:
                r["fixfail"].append("%s ISSUE-GAP-UNACCOUNTED %s" % (node, l[:230]))
    return r


def show(title, items, cap=40):
    print("  %s: %d" % (title, len(items)))
    for i in items[:cap]:
        print("    " + i)
    if len(items) > cap:
        print("    ... %d more not printed" % (len(items) - cap))


def main():
    if len(sys.argv) != 3:
        print(__doc__)
        return 2
    keep = sys.argv[1]
    arms = sys.argv[2].split(",")
    files = sorted(glob.glob(os.path.join(keep, "stream_*.txt.gz")), key=lambda p: node_key(p.split(".")[0]))
    if not files:
        print("no stream_*.txt.gz in %s" % keep)
        return 2
    per_node = {}
    for p in files:
        node = os.path.basename(p)[len("stream_"):-len(".txt.gz")]
        rcp = os.path.join(keep, "stream_%s.rc" % node)
        rc = open(rcp).read().strip() if os.path.exists(rcp) else "?"
        segs = segments(p)
        if rc != "0" or len(segs) != len(arms):
            print("STREAM %s rc=%s module_loads=%d (the queue's runs are the last %d)" % (node, rc, len(segs), len(arms)))
        # a VM another lane left running carries that lane's loads first: the
        # queue's runs are the stream's LAST loads
        per_node[node] = segs[-len(arms):] if len(segs) >= len(arms) else segs
    nodes = sorted(per_node, key=node_key)
    stayers = set(nodes[-4:]) if len(nodes) > 4 else set()
    print("nodes=%d stay_mounted=%s keep=%s" % (len(nodes), ",".join(sorted(stayers, key=node_key)), keep))
    for i, arm in enumerate(arms):
        tot = {}
        invalid, fixfail, lostcaw, integrity = [], [], [], []
        stuck = {}
        sites = {}
        monslow_max = ctx_max = nolock_max = 0
        mounts = unmounts = 0
        graded = 0
        claimrace = []
        mdist = {}
        for node in nodes:
            segs = per_node[node]
            if i >= len(segs):
                invalid.append("%s: no module load %d in its stream" % (node, i + 1))
                continue
            r = grade_segment(node, segs[i], arm, node in stayers)
            graded += 1
            claimrace += r["claimrace"]
            k = "%dm/%du/%dbt" % (r["mounts"], r["unmounts"], r["n"].get("P-HB-BEAT-THREAD", 0))
            mdist[k] = mdist.get(k, 0) + 1
            for k, v in r["n"].items():
                tot[k] = tot.get(k, 0) + v
            for k, v in r["stuck_why"].items():
                stuck[k] = stuck.get(k, 0) + v
            for k, v in r["ctxlock_sites"].items():
                sites[k] = sites.get(k, 0) + v
            monslow_max = max(monslow_max, r["monslow_max"])
            ctx_max = max(ctx_max, r["ctxlock_max"])
            nolock_max = max(nolock_max, r["nolock_max"])
            mounts += r["mounts"]
            unmounts += r["unmounts"]
            invalid += r["invalid"]
            fixfail += r["fixfail"]
            lostcaw += r["lostcaw"]
            integrity += r["integrity"]
        print("RUN %d arm=%s nodes_graded=%d mounts=%d unmounts=%d P-HB-BEAT-THREAD=%d"
              % (i + 1, arm, graded, mounts, unmounts, tot.get("P-HB-BEAT-THREAD", 0)))
        show("INVALID", invalid)
        show("LEASE/MONITOR/OWN-LOCK lines (FIX FAIL in F)" if arm == "F" else "LEASE/MONITOR lines (C, counted)", fixfail)
        print("  per node mounts/unmounts/P-HB-BEAT-THREAD: %s"
              % " ".join("%s x%d" % kv for kv in sorted(mdist.items())))
        inside = [c for c in claimrace if c[3] and c[2] not in ("?", c[1])]
        print("  P130-CLAIM-RACE: %d, of which inside a claim (no heartbeat of this mount yet) that ended on another slot: %d"
              % (len(claimrace), len(inside)))
        for c in claimrace:
            if c not in inside:
                print("    NOT-EXPLAINED %s raced_slot=%s final_slot=%s inside_claim=%s %s" % c)
        show("LOST-CAW lines other than P130-CLAIM-RACE", lostcaw)
        show("INTEGRITY lines", integrity)
        print("  COUNTED: monslow=%d(max_ms=%d) mon_stuck=%d%s mon_resumed=%d monpass_over=%d ctxlock_long=%d(max_ms=%d %s) "
              "nolock_read_long=%d(max_ms=%d) completed_by_peer=%d completed_self=%d clean_depart=%d "
              "hb_io_abandon=%d hb_io_late=%d hb_slow=%d issue_gap=%d"
              % (tot.get("P-HB-MONSLOW", 0), monslow_max, tot.get("P-HB-MON-STUCK", 0),
                 "[" + " ".join("%s=%d" % kv for kv in sorted(stuck.items())) + "]" if stuck else "",
                 tot.get("P-HB-MON-RESUMED", 0), tot.get("P-HB-MONPASS-OVER", 0),
                 tot.get("P-DL-CTXLOCK-LONG", 0), ctx_max,
                 " ".join("%s=%d" % kv for kv in sorted(sites.items())),
                 tot.get("P-DL-NOLOCK-READ-LONG", 0), nolock_max,
                 tot.get("P304-RETIRE-COMPLETED-BY-PEER", 0), tot.get("P304-RETIRE-COMPLETED-SELF", 0),
                 tot.get("P163-CLEAN-DEPART", 0), tot.get("P-HB-IO-ABANDON", 0), tot.get("P-HB-IO-LATE", 0),
                 tot.get("P-HB-SLOW", 0), tot.get("P-HB-ISSUE-GAP", 0)))
    return 0


if __name__ == "__main__":
    sys.exit(main())
