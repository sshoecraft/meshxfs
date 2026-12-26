#!/usr/bin/env python3
"""umount_serial_commit_lap_grade.py -- grade an unmount serial-commit lap queue by its READ.

D-2TCP-SURVIVOR-RX-THREAD-HELD-IN-GOODBYE-DRAIN-UNMOUNT-OVER-30S, hypothesis H-GB4: a clean
unmount's wall is the sum of SERIAL single ledger-commit latencies along the WHOLE unmount
(put_super's inode re-acquires, the SB summary lock/unlock, one commit per self-mastered AG in
the PHASE 2 publish loop, the release-all page commits, the GOODBYE drain's hand-offs), and fix
part A (umount_ag_publish_parallel=1) publishes the AG releases concurrently.

Per arm it reads the volume check /mxfs/evidence/*_volcheck_<label><arm> through
goodbye_drain_lap_grade.grade_arm (umount walls, GOODBYE drain, teardown line, chk, census, fault
lines), plus, per node, P-TAUTH-UNMOUNT-STATS (ledger commits from put_super's entry, and the part
before 'DLM shutting down') and P-UMOUNT-AGPUB (the publish phase's mode, wall and slowest single
AG unlock).  The arm file must read the arm's delay and switch on every node.

Clauses (the queue header's READ is the authority; this applies it):
  VALID      one build; arm delay/switch read back on every node; P-UMOUNT-AGPUB mode= matches
             the switch and P-TAUTH-UNMOUNT-STATS printed on every node.
  H-GB4      on every node of every delayed CONTROL arm (switch 0), the unmount's summed commit
             wall (UNMOUNT-STATS ms_total) is within 30% of its unmount wall: SUPPORTED if all
             are, FALSIFIED if any is not (the wall then holds time that is not commit latency).
  FIX-A      on every delayed FIX arm node that published 2+ AGs, the publish wall is at most
             1.3 x its slowest unlock + 0.5 s (concurrent); on CONTROL arms the publish wall is
             reported against the sum it should approach.  The mean unmount wall drop F vs C is
             reported beside the mean (publish wall - slowest unlock) of the C arms it predicts.
  VERIFIED   every node of every delayed FIX arm unmounts in < 30 s, at least one delayed CONTROL
             unmount is >= 30 s, and every arm is clean (chk 0 errors, no fault line, no unclean
             departure).  Anything else is NOT VERIFIED and says which part failed.

Usage: tests/umount_serial_commit_lap_grade.py <label> <arm>:<delay_ms>:<switch> [...]
  e.g. tests/umount_serial_commit_lap_grade.py gbd3w4 q1:0:1 c1:5000:0 f1:5000:1 f2:5000:1 c2:5000:0 q2:0:0
Exit 0 when graded (whatever the verdict), 2 on missing evidence for every arm.
"""
import os
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import goodbye_drain_lap_grade as g  # noqa: E402

STALL_S = 30.0
TOL = 0.30
SWITCH = "umount_ag_publish_parallel"


def grade(label, arm, delay, switch):
    r = g.grade_arm(label, arm, delay)
    r["switch"] = switch
    # the GOODBYE drain is not required here: an unclean departure has none, and that is
    # graded by the integrity clause instead
    r["problems"] = [p for p in r["problems"] if not p.startswith("P-GOODBYE-DRAIN on")]
    if "dir" not in r:
        return r
    for x in g.read_lines(f"{g.EV}/{label}{arm}_arm.txt"):
        if " rc=" not in x:
            continue
        k = g.kv(x)
        if g.num(k, SWITCH) != switch:
            r["problems"].append(f"arm reads {SWITCH}={k.get(SWITCH)} on {x.split()[0]}")
    for n, i in r["nodes"].items():
        lines = g.read_lines(f"{r['dir']}/kmsg_{n}.txt")
        ln, _ = g.last(lines, "P-TAUTH-UNMOUNT-STATS")
        i["um"] = g.kv(ln) if ln else None
        ln, _ = g.last(lines, "P-UMOUNT-AGPUB")
        i["agpub"] = g.kv(ln) if ln else None
        if not i["um"]:
            r["problems"].append(f"no P-TAUTH-UNMOUNT-STATS on {n}")
        if not i["agpub"]:
            r["problems"].append(f"no P-UMOUNT-AGPUB on {n}")
        elif i["agpub"].get("mode") != ("parallel" if switch else "serial"):
            r["problems"].append(f"P-UMOUNT-AGPUB mode={i['agpub'].get('mode')} on {n}, switch {switch}")
    return r


def main():
    if len(sys.argv) < 3:
        print(__doc__)
        return 2
    label = sys.argv[1]
    arms = []
    for a in sys.argv[2:]:
        name, dl, sw = a.split(":")
        arms.append((name, int(dl), int(sw)))
    res = [grade(label, a, dl, sw) for a, dl, sw in arms]
    if all("dir" not in r for r in res):
        print("no evidence for any arm")
        return 2
    vers = set().union(*(r["vers"] for r in res if r.get("vers")))
    print(f"GRADE {label}: builds on the arm files: {sorted(v for v in vers if v)}"
          + ("" if len(vers) == 1 else "  << NOT ONE BUILD"))
    for r in res:
        print(f"\n== {label}{r['arm']} delay={r['delay']} ms switch={r['switch']}  {r.get('dir', '-')}")
        for p in r["problems"]:
            print(f"   INVALID: {p}")
        for n, i in r.get("nodes", {}).items():
            role = "survivor" if n == r.get("survivor") else "departer/unclean"
            w = i["umount_s"]
            print(f"   {n} ({role}): UMOUNT rc={i['umount_rc']} wall=" + (f"{w:.2f}s" if w is not None else "-"))
            um, ap, gb = i.get("um"), i.get("agpub"), i["goodbye"]
            if um:
                print("      UNMOUNT " + " ".join(f"{k}={um.get(k)}" for k in (
                    "commits", "store_commits", "ms_total", "ms_max", "window_ms", "pre_dlm_commits",
                    "pre_dlm_store_commits", "pre_dlm_ms_total", "pre_dlm_ms")))
            if ap:
                print(f"      AGPUB mode={ap.get('mode')} released={ap.get('released')} ms={ap.get('ms')} "
                      f"slowest_unlock_ms={ap.get('slowest_unlock_ms')}")
            if gb:
                print(f"      GOODBYE hrx_ms={gb.get('hrx_ms')} queued={gb.get('hrx_queued')} "
                      f"processed={gb.get('hrx_processed')} mounted={gb.get('mounted')}")
            for b in i["bad"][:5]:
                print(f"      FAULT: {b}")
            for u in i["unclean"][:3]:
                print(f"      UNCLEAN: {u}")
        print(f"   chk: {r.get('chk')}   census HOLDERS records={r.get('holders')}")

    valid = [r for r in res if "dir" in r and not r["problems"]]
    ctrl = [r for r in valid if r["delay"] and not r["switch"]]
    fix = [r for r in valid if r["delay"] and r["switch"]]
    print("\nREAD")
    # H-GB4
    h, notes = None, []
    for r in ctrl:
        for n, i in r["nodes"].items():
            w, um = i["umount_s"], i.get("um")
            mst = g.num(um, "ms_total", 0) / 1000.0
            ratio = mst / w if w else None
            ok = ratio is not None and abs(ratio - 1) <= TOL
            notes.append(f"{r['arm']} {n}: commit wall {mst:.2f}s / unmount {w:.2f}s = "
                         f"{ratio if ratio is None else round(ratio, 2)} {'ok' if ok else 'OUT'}")
            h = ok if h is None else (h and ok)
    for x in notes:
        print(f"  H-GB4 {x}")
    print("  H-GB4: " + ("INCOMPLETE (no valid delayed control arm)" if h is None else
                         ("SUPPORTED" if h else "FALSIFIED")))
    # FIX-A
    fa = None
    for r in fix:
        for n, i in r["nodes"].items():
            ap = i.get("agpub") or {}
            rel, ms, sl = g.num(ap, "released", 0), g.num(ap, "ms", 0), g.num(ap, "slowest_unlock_ms", 0)
            if rel < 2:
                print(f"  FIX-A {r['arm']} {n}: released={rel}, nothing to overlap")
                continue
            ok = ms <= 1.3 * sl + 500
            fa = ok if fa is None else (fa and ok)
            print(f"  FIX-A {r['arm']} {n}: publish {ms} ms vs slowest {sl} ms -> {'concurrent' if ok else 'NOT concurrent'}")
    for r in ctrl:
        for n, i in r["nodes"].items():
            ap = i.get("agpub") or {}
            print(f"  CONTROL {r['arm']} {n}: publish {ap.get('ms')} ms, released={ap.get('released')}, "
                  f"slowest {ap.get('slowest_unlock_ms')} ms")
    cw = [i["umount_s"] for r in ctrl for i in r["nodes"].values() if i["umount_s"] is not None]
    fw = [i["umount_s"] for r in fix for i in r["nodes"].values() if i["umount_s"] is not None]
    saved = [(g.num(i.get("agpub"), "ms", 0) - g.num(i.get("agpub"), "slowest_unlock_ms", 0)) / 1000.0
             for r in ctrl for i in r["nodes"].values() if i.get("agpub")]
    if cw and fw:
        print(f"  walls: control mean {sum(cw)/len(cw):.2f}s {['%.2f' % x for x in cw]}; "
              f"fix mean {sum(fw)/len(fw):.2f}s {['%.2f' % x for x in fw]}; drop "
              f"{sum(cw)/len(cw) - sum(fw)/len(fw):+.2f}s vs predicted "
              f"{(sum(saved)/len(saved)) if saved else 0:.2f}s")
    print("  FIX-A: " + ("INCOMPLETE (no fix-arm node published 2+ AGs)" if fa is None else
                         ("CONCURRENT" if fa else "NOT CONCURRENT")))
    # VERIFIED
    clean = all(r.get("chk_errors") == 0 and not any(i["bad"] or i["unclean"] for i in r["nodes"].values())
                for r in res if "dir" in r)
    fix_under = bool(fw) and all(x < STALL_S for x in fw)
    ctrl_over = any(x >= STALL_S for x in cw)
    why = []
    if not fix_under:
        why.append(f"a fix-arm unmount >= {STALL_S:.0f}s or none measured")
    if not ctrl_over:
        why.append(f"no control unmount >= {STALL_S:.0f}s")
    if not clean:
        why.append("an arm is not clean (chk errors, fault line or unclean departure)")
    if len(res) != len(valid):
        why.append("an arm is INVALID")
    print("  VERIFIED" if not why else "  NOT VERIFIED: " + "; ".join(why))
    for r in res:
        if "dir" not in r:
            continue
        print(f"  INTEGRITY {r['arm']}: chk_errors={r['chk_errors']} holders={r['holders']} "
              f"fault_lines={sum(len(i['bad']) for i in r['nodes'].values())} "
              f"unclean_lines={sum(len(i['unclean']) for i in r['nodes'].values())}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
