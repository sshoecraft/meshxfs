#!/usr/bin/env python3
"""umount_carry_stall_lap_grade.py -- grade a clean-unmount lap queue for fix parts B and C by its READ.

D-2TCP-SURVIVOR-RX-THREAD-HELD-IN-GOODBYE-DRAIN-UNMOUNT-OVER-30S under a slow store
(dbg_tauth_store_delay_ms).  lapq_gbd3w4 left two causes of an over-30 s clean unmount once the AG
publish ran concurrently (fix part A, umount_ag_publish_parallel=1):
  B  the release-all acknowledgement barrier ends on 3 s of silence while the master is still
     committing (each acknowledgement is one ledger commit there), re-sends every pending release,
     and with dl_relall_barrier_expiry_unclean the departure goes UNCLEAN, so the surviving node
     fences and replays a node that was leaving cleanly, inside its own unmount
     (dl_relall_stall_measured=1 derives the bound from measured apply/commit latency);
  C  a runtime log cover holds the SB summary lock as the unmount starts, releases it, and
     put_super's final sync acquires it again: two more serial commits at the key's master
     (sb_cover_carry_unmount=1 keeps the cover's grant for the final sync).

Per arm it reads the volume check /mxfs/evidence/*_volcheck_<label><arm> through
goodbye_drain_lap_grade.grade_arm (umount walls, GOODBYE drain, chk, census, fault and unclean lines),
and per node: P-TAUTH-UNMOUNT-STATS, P-UMOUNT-AGPUB, every P-RELALL-ACK-BARRIER (stall=, stall_ms=,
est_ms=), P-SB-COVER-CARRY / -LOST / -DROP, put_super's P-SB-SUMMARY-LOCK (carried=) and the time
from 'Unmounting Filesystem' to it.  The arm file must read the arm's delay and the three switches
on every node.

Clauses (the queue header's READ is the authority; this applies it):
  VALID      one build; arm delay and switches read back on every node; P-TAUTH-UNMOUNT-STATS and
             P-UMOUNT-AGPUB (mode matching A) on every node; every P-RELALL-ACK-BARRIER carries
             stall_ms= (the build has fix B's instrument); on an arm with B=1, every barrier whose
             est_ms > 1000 has stall_ms > 3000 (the switch took).
  REPRO      at least one node of a delayed CONTROL arm (B=0 and C=0) unmounts in >= 30 s.
  VERIFIED   REPRO, and on every delayed FIX arm (B=1 and C=1) every node unmounts in < 30 s and no
             node departs unclean; every arm's chk is clean and no arm has a fault line.  Arms with
             only one of B and C are attribution, reported, never gating.
  ATTRIBUTION per arm: unclean departures, barriers ended by stall, covers carried, put_super
             summary-lock wait.

Fix parts D and E (lapq_gbd5w4) are optional fourth and fifth switches:
  D  dl_relall_preensure: the second unmounter's multi-page release commit was refused stale and
     replayed one store commit per page; VALID needs P-RELALL-PREREL to carry preensure= equal to D
     wherever a node printed one.
  E  dl_relall_pre_defer: the release-all's separate wait before its wired releases is folded into the
     wait after them; VALID needs no node of an E=1 arm to print both a phase=pre and a phase=post
     barrier in its unmount.
  With D and E given, CONTROL means every one of B..E is 0 and FIX every one is 1.
Fix parts F and G (lapq_gbd6w4) are optional sixth and seventh fields:
  F  dl_relall_threads_scale (0/1): the page batch runs ceil(pages / 32) threads (at most 32 in gbd6w4, 64 from
     gbd8w4, 128 from gbd11w4).
  G  lock_rx_shards (a count: 4 = as before, the control; more = the fix): request workers per
     mount; VALID needs P-RRQ-TEARDOWN-STATS shards= equal to G wherever a node printed one.
  G counts as on when it is above 4.
Fix part H (lapq_gbd7w4) is an optional eighth switch:
  H  sb_final_unlock_async (0/1): put_super's summary-key release runs beside the AG publish; VALID
     needs a node of an H=1 arm that printed P-SB-SUMMARY-UNLOCK-QUEUED to print P-SB-UNLOCK-JOIN.

Fix part L (lapq_gbd8w4) is an optional ninth switch, a count:
  L  lock_rx_depart_gather_ms (0 = as before; > 0 = the fix): the master's workers gather a departing
     peer's release burst before committing; on when above 0.  P-RRQ-RELBATCH-STATS gathers= reported.
With L given, a control arm's chk rc=8 (a journal slice left after the control's own unclean departure,
the case B fixes) is reported and does not gate; every q and f arm must still be chk clean.

Fix part M (lapq_gbd9w4) is an optional tenth switch:
  M  dl_takeover_self_direct (0/1): a departed authority's page taken over to this node is made
     ACTIVE(self) in one ledger commit instead of PREPARE then ACTIVATE.  VALID needs no node of an
     M=0 arm to print a 'P-TAUTH-ACTIVATE ... from=*-DIRECT' line.  Reported per node: the direct
     activations and the PREPAREs inside the unmount, and its slowest P-ACQ-ATTEMPT-SLOW att_ms
     (comm=umount).

Fix parts N and P (lapq_gbd12w4 on) are the eleventh and twelfth fields, counts: lock_rx_release_run_max
(on above 64) and lock_rx_depart_gather_quiet_ms (on above 5).

Fix parts Q and T (lapq_gbd17) are optional thirteenth and fourteenth switches:
  Q  tauth_depart_budget_fit (0/1): a clean departure starts handing a ledger page only while its
     budget still holds one commit at the unmount's slowest measured commit.  VALID needs a node that
     printed P-TAUTH-DEPART with fit_est_ms= to print 0 there on a Q=0 arm and above 0 on a Q=1 arm.
  T  dl_umount_takeover_stop (0/1): from put_super's entry a bulk takeover of a departed authority's
     pages starts no further page while no peer is staying.  VALID needs no node of a T=0 arm to
     print P-TAUTH-TAKEOVER-UMOUNT-STOP.  Reported per node (TRANSFER): those lines in the unmount,
     the pass's P-TAUTH-TAKEOVER-INTERRUPTED why=, P-DEPART-WORK takeover_ms, P-SHUTDOWN-JOINS
     handoff=, retire=, depart= and join= (each join's end, ms after 'DLM shutting down'),
     late_pass_pages (pages the bulk pass retired after 'DLM shutting down': a commit the teardown's
     joins waited out), the departure's handoff_ms and pages handed,
     and dl_umount_takeover_stop_n where the arm's disarm file read it.  T is EXPOSED on a node whose
     unmount overlapped a bulk pass: a T=1 node printed the stop line, a T=0 node printed
     P-TAUTH-TAKEOVER-INTERRUPTED why=unmount.  An arm where no node is exposed says nothing about T.

Usage: tests/umount_carry_stall_lap_grade.py <label> <arm>:<delay_ms>:<A>:<B>:<C>[:<D>:<E>[:<F>:<G>[:<H>[:<L>[:<M>[:<N>:<P>[:<Q>:<T>]]]]]]] [...]
  e.g. tests/umount_carry_stall_lap_grade.py gbd4w4 q1:0:1:1:1 c1:5000:1:0:0 f1:5000:1:1:1
Exit 0 when graded (whatever the verdict), 2 on missing evidence for every arm.
"""
import os
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import goodbye_drain_lap_grade as g  # noqa: E402

STALL_S = 30.0
SW = ("umount_ag_publish_parallel", "dl_relall_stall_measured", "sb_cover_carry_unmount",
      "dl_relall_preensure", "dl_relall_pre_defer", "dl_relall_threads_scale", "lock_rx_shards",
      "sb_final_unlock_async", "lock_rx_depart_gather_ms", "dl_takeover_self_direct",
      "lock_rx_release_run_max", "lock_rx_depart_gather_quiet_ms",
      "tauth_depart_budget_fit", "dl_umount_takeover_stop")
G_BASE = 4      # lock_rx_shards as before
N_BASE = 64     # lock_rx_release_run_max as before
P_BASE = 5      # lock_rx_depart_gather_quiet_ms as before


def sw_on(sw):
    """each switch under test (B onward) as on/off; G, N and P are counts, on above their old values"""
    return [bool(v > G_BASE) if k == 6 else bool(v > N_BASE) if k == 10 else
            bool(v > P_BASE) if k == 11 else bool(v)
            for k, v in enumerate(sw) if k >= 1]


def ts(line):
    m = g.TS.match(line)
    return float(m.group(1)) if m else None


def grade(label, arm, delay, sw):
    r = g.grade_arm(label, arm, delay)
    r["sw"] = sw
    # an unclean departure has no GOODBYE drain; it is graded by the unclean clause instead
    r["problems"] = [p for p in r["problems"] if not p.startswith("P-GOODBYE-DRAIN on")]
    if "dir" not in r:
        return r
    for x in g.read_lines(f"{g.EV}/{label}{arm}_arm.txt"):
        if " rc=" not in x:
            continue
        k = g.kv(x)
        for name, want in zip(SW, sw):
            if g.num(k, name) != want:
                r["problems"].append(f"arm reads {name}={k.get(name)} on {x.split()[0]}, want {want}")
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
        elif i["agpub"].get("mode") != ("parallel" if sw[0] else "serial"):
            r["problems"].append(f"P-UMOUNT-AGPUB mode={i['agpub'].get('mode')} on {n}, A={sw[0]}")
        # the unmount's own lines only: from its 'Unmounting Filesystem' to the next 'DLM shutdown complete'
        start = None
        for idx, x in enumerate(lines):
            if "Unmounting Filesystem" in x:
                start = idx
        seg = []
        if start is not None:
            for x in lines[start:]:
                seg.append(x)
                if "DLM shutdown complete" in x:
                    break
        t0 = ts(seg[0]) if seg else None
        i["barriers"] = [g.kv(x) for x in seg if "P-RELALL-ACK-BARRIER" in x]
        i["carry"] = sum(1 for x in seg if "P-SB-COVER-CARRY " in x)
        i["carry_lost"] = sum(1 for x in seg if "P-SB-COVER-CARRY-LOST" in x)
        i["carry_drop"] = sum(1 for x in seg if "P-SB-COVER-CARRY-DROP" in x)
        i["cover_in_unmount"] = sum(1 for x in seg if "P-SB-RUNTIME-COVER-BEGIN" in x)
        sl = [x for x in seg if "P-SB-SUMMARY-LOCK " in x and "at=put_super" in x]
        i["sumlock"] = g.kv(sl[-1]) if sl else None
        i["sumlock_wait_s"] = (ts(sl[-1]) - t0) if (sl and t0 is not None) else None
        pr = [x for x in seg if "P-RELALL-PREREL" in x]
        i["prerel"] = g.kv(pr[-1]) if pr else None
        if len(sw) > 3 and i["prerel"] is not None and g.num(i["prerel"], "preensure", -1) != sw[3]:
            r["problems"].append(f"P-RELALL-PREREL preensure={i['prerel'].get('preensure')} on {n}, D={sw[3]}")
        rt = [x for x in lines if "P-RRQ-TEARDOWN-STATS" in x]
        if len(sw) > 6 and rt and g.num(g.kv(rt[-1]), "shards", -1) != sw[6]:
            r["problems"].append(f"P-RRQ-TEARDOWN-STATS shards={g.kv(rt[-1]).get('shards')} on {n}, G={sw[6]}")
        if len(sw) > 7 and sw[7] and any("P-SB-SUMMARY-UNLOCK-QUEUED" in x for x in seg) \
                and not any("P-SB-UNLOCK-JOIN" in x for x in seg):
            r["problems"].append(f"H=1 but {n} queued the summary release and never joined it")
        if len(sw) > 7 and not sw[7] and any("P-SB-SUMMARY-UNLOCK-QUEUED" in x for x in seg):
            r["problems"].append(f"H=0 but {n} queued the summary release")
        i["direct"] = sum(1 for x in seg if "P-TAUTH-ACTIVATE" in x and "-DIRECT " in x)
        i["prepared"] = sum(1 for x in seg if "P-TAUTH-PREPARED" in x)
        att = [g.num(g.kv(x), "att_ms", 0) for x in seg
               if "P-ACQ-ATTEMPT-SLOW" in x and "comm=umount" in x]
        i["att_max"] = max(att) if att else 0
        hl = [x for x in seg if "P-RELALL-LEFT " in x]
        i["held"] = g.kv(hl[-1]).get("held") if hl else None
        rs = [x for x in lines if "P-RRQ-RELBATCH-STATS" in x]
        i["max_run"] = g.kv(rs[-1]).get("max_run") if rs else None
        if len(sw) > 10 and i["max_run"] is not None and g.num(g.kv(rs[-1]), "max_run", 0) > max(sw[10], N_BASE):
            r["problems"].append(f"P-RRQ-RELBATCH-STATS max_run={i['max_run']} on {n}, above N={sw[10]}")
        if len(sw) > 9 and not sw[9] and any("P-TAUTH-ACTIVATE" in x and "-DIRECT " in x for x in lines):
            r["problems"].append(f"M=0 but {n} made a direct takeover activation")
        if len(sw) > 13:
            def last_kv(tag):
                hit = [x for x in seg if tag in x]
                return g.kv(hit[-1]) if hit else {}
            i["ustop"] = sum(1 for x in seg if "P-TAUTH-TAKEOVER-UMOUNT-STOP" in x)
            i["intr_why"] = last_kv("P-TAUTH-TAKEOVER-INTERRUPTED").get("why")
            i["dw_takeover_ms"] = last_kv("P-DEPART-WORK ").get("takeover_ms")
            jn = last_kv("P-SHUTDOWN-JOINS")
            i["j_depart"], i["j_all"] = jn.get("depart"), jn.get("join")
            i["j_handoff"], i["j_retire"] = jn.get("handoff"), jn.get("retire")
            # a page the bulk pass still committed after the teardown began
            # the window: the teardown's own line (P-SHUTDOWN-JOINS quotes its text) to the joins' end
            shut = [k for k, x in enumerate(seg) if x.rstrip().endswith("DLM shutting down")]
            jend = [k for k, x in enumerate(seg) if "P-SHUTDOWN-JOINS" in x and shut and k > shut[0]]
            i["late_pass_pages"] = sum(1 for x in seg[shut[0]:jend[0]] if "P-TAUTH-TAKEOVER-RETIRE" in x
                                       and "via=takeover " in x) if (shut and jend) else None
            i["handoff_ms"] = last_kv("P-GOODBYE-SENT").get("handoff_ms")
            td = last_kv("P-TAUTH-DEPART ")
            i["depart_pages"], i["fit_est"] = td.get("pages"), td.get("fit_est_ms")
            i["exposed"] = bool(i["ustop"]) if sw[13] else i["intr_why"] == "unmount"
            if not sw[13] and any("P-TAUTH-TAKEOVER-UMOUNT-STOP" in x for x in lines):
                r["problems"].append(f"T=0 but {n} printed P-TAUTH-TAKEOVER-UMOUNT-STOP")
            if i["fit_est"] is not None and bool(g.num(td, "fit_est_ms", 0) > 0) != bool(sw[12]):
                r["problems"].append(f"P-TAUTH-DEPART fit_est_ms={i['fit_est']} on {n}, Q={sw[12]}")
            i["ustop_n"] = None
            for x in g.read_lines(f"{g.EV}/{label}{arm}_disarm.txt"):
                if x.split()[:1] == [n] and " rc=" in x:
                    i["ustop_n"] = g.kv(x).get("dl_umount_takeover_stop_n")
        phases = [b.get("phase") for b in i["barriers"]]
        if len(sw) > 4 and sw[4] and "pre" in phases and "post" in phases:
            r["problems"].append(f"E=1 but {n} made both a pre and a post wait")
        for b in i["barriers"]:
            if "stall_ms" not in b:
                r["problems"].append(f"P-RELALL-ACK-BARRIER without stall_ms= on {n} (not this build?)")
                break
            if sw[1] and g.num(b, "est_ms", 0) > 1000 and g.num(b, "stall_ms", 0) <= 3000:
                r["problems"].append(f"B=1 but barrier stall_ms={b.get('stall_ms')} with est_ms={b.get('est_ms')} on {n}")
    return r


def main():
    if len(sys.argv) < 3:
        print(__doc__)
        return 2
    label = sys.argv[1]
    arms = []
    for a in sys.argv[2:]:
        f = a.split(":")
        if len(f) not in (5, 7, 9, 10, 11, 12, 13, 14, 16):
            print(f"bad arm spec {a}: want name:delay:A:B:C[:D:E[:F:G[:H[:L[:M[:N[:P[:Q:T]]]]]]]]")
            return 2
        arms.append((f[0], int(f[1]), tuple(int(x) for x in f[2:])))
    res = [grade(label, a, dl, sw) for a, dl, sw in arms]
    if all("dir" not in r for r in res):
        print("no evidence for any arm")
        return 2
    vers = set().union(*(r["vers"] for r in res if r.get("vers")))
    print(f"GRADE {label}: builds on the arm files: {sorted(v for v in vers if v)}"
          + ("" if len(vers) == 1 else "  << NOT ONE BUILD"))
    for r in res:
        names = "ABCDEFGHLMNPQT"
        print(f"\n== {label}{r['arm']} delay={r['delay']} ms "
              + " ".join(f"{names[k]}={v}" for k, v in enumerate(r["sw"])) + f"  {r.get('dir', '-')}")
        for p in r["problems"]:
            print(f"   INVALID: {p}")
        for n, i in r.get("nodes", {}).items():
            role = "survivor" if n == r.get("survivor") else "departer/unclean"
            w = i["umount_s"]
            print(f"   {n} ({role}): UMOUNT rc={i['umount_rc']} wall=" + (f"{w:.2f}s" if w is not None else "-"))
            um, ap = i.get("um"), i.get("agpub")
            if um:
                print("      UNMOUNT " + " ".join(f"{k}={um.get(k)}" for k in (
                    "commits", "store_commits", "ms_total", "ms_max", "pre_dlm_commits", "pre_dlm_ms")))
            if ap:
                print(f"      AGPUB mode={ap.get('mode')} released={ap.get('released')} ms={ap.get('ms')}")
            for bb in i.get("barriers", []):
                print(f"      BARRIER phase={bb.get('phase')} unacked_start={bb.get('unacked_start')} "
                      f"unacked_end={bb.get('unacked_end')} ms={bb.get('ms')} stall={bb.get('stall')} "
                      f"ceiling={bb.get('ceiling')} resends={bb.get('resends')} stall_ms={bb.get('stall_ms')} "
                      f"est_ms={bb.get('est_ms')}")
            pp = i.get("prerel")
            if pp:
                print("      PREREL " + " ".join(f"{k}={pp.get(k)}" for k in (
                    "pages", "applied", "refused", "stores", "retried", "preensure", "threads", "ms")))
            sl = i.get("sumlock") or {}
            ws = i.get("sumlock_wait_s")
            print(f"      SUMLOCK put_super rc={sl.get('rc')} carried={sl.get('carried')} "
                  f"wait_from_unmount=" + (f"{ws:.2f}s" if ws is not None else "-")
                  + f" covers_in_unmount={i.get('cover_in_unmount')} carry={i.get('carry')} "
                  f"carry_lost={i.get('carry_lost')} carry_drop={i.get('carry_drop')}")
            if len(r["sw"]) > 9:
                print(f"      TAKEOVER direct={i.get('direct')} prepared={i.get('prepared')} "
                      f"umount_acq_att_max_ms={i.get('att_max')} relall_left_held={i.get('held')} "
                      f"master_max_run={i.get('max_run')}")
            if len(r["sw"]) > 13:
                print(f"      TRANSFER umount_stop_lines={i.get('ustop')} exposed={1 if i.get('exposed') else 0} "
                      f"interrupted_why={i.get('intr_why')} depart_takeover_ms={i.get('dw_takeover_ms')} "
                      f"joins_handoff_ms={i.get('j_handoff')} joins_retire_ms={i.get('j_retire')} "
                      f"joins_depart_ms={i.get('j_depart')} joins_all_ms={i.get('j_all')} "
                      f"late_pass_pages={i.get('late_pass_pages')} "
                      f"handoff_ms={i.get('handoff_ms')} depart_pages={i.get('depart_pages')} "
                      f"fit_est_ms={i.get('fit_est')} dl_umount_takeover_stop_n={i.get('ustop_n')}")
            for x in i["bad"][:5]:
                print(f"      FAULT: {x}")
            for u in i["unclean"][:3]:
                print(f"      UNCLEAN: {u}")
        print(f"   chk: {r.get('chk')}   census HOLDERS records={r.get('holders')}")

    valid = [r for r in res if "dir" in r and not r["problems"]]
    # the switches under test: B, C and (when given) D, E; A is on in every delayed arm
    ctrl = [r for r in valid if r["delay"] and not any(sw_on(r["sw"]))]
    fix = [r for r in valid if r["delay"] and all(sw_on(r["sw"]))]
    part = [r for r in valid if r["delay"] and r not in ctrl and r not in fix]
    print("\nREAD")
    for name, group in (("CONTROL", ctrl), ("PARTIAL", part), ("FIX", fix)):
        for r in group:
            walls = {n: i["umount_s"] for n, i in r["nodes"].items()}
            unc = sum(len(i["unclean"]) for i in r["nodes"].values())
            stalls = sum(1 for i in r["nodes"].values() for bb in i.get("barriers", []) if bb.get("stall") == "1")
            carried = sum(1 for i in r["nodes"].values() if (i.get("sumlock") or {}).get("carried") == "1")
            print(f"  {name} {r['arm']}: walls {', '.join(f'{n}={w:.2f}s' if w is not None else f'{n}=-' for n, w in walls.items())}"
                  f"  unclean={unc} barrier_stalls={stalls} put_super_carried={carried}")
    cw = [i["umount_s"] for r in ctrl for i in r["nodes"].values() if i["umount_s"] is not None]
    fw = [i["umount_s"] for r in fix for i in r["nodes"].values() if i["umount_s"] is not None]
    repro = any(x >= STALL_S for x in cw)
    print(f"  REPRO: {'yes' if repro else 'NO'} (control walls {['%.2f' % x for x in cw]})")
    fix_under = bool(fw) and all(x < STALL_S for x in fw)
    fix_clean = all(not i["unclean"] for r in fix for i in r["nodes"].values())
    # with L given (gbd8w4 on), a control arm's chk is reported, not gated (see the docstring)
    gate_chk = [r for r in res if "dir" in r and not (len(r["sw"]) > 8 and r in ctrl)]
    integ = all(r.get("chk_errors") == 0 for r in gate_chk) and \
        all(not any(i["bad"] for i in r["nodes"].values()) for r in res if "dir" in r)
    why = []
    if not repro:
        why.append(f"no control unmount >= {STALL_S:.0f}s")
    if not fix_under:
        why.append(f"a fix-arm unmount >= {STALL_S:.0f}s or none measured (fix walls {['%.2f' % x for x in fw]})")
    if not fix_clean:
        why.append("a fix-arm departure went unclean")
    if not integ:
        why.append("an arm has chk errors or a fault line")
    if len(res) != len(valid):
        why.append("an arm is INVALID")
    print("  VERIFIED" if not why else "  NOT VERIFIED: " + "; ".join(why))
    for r in valid:
        if len(r["sw"]) > 13 and r["delay"]:
            print(f"  TRANSFER {r['arm']} (Q={r['sw'][12]} T={r['sw'][13]}): " + "; ".join(
                f"{n} exposed={1 if i.get('exposed') else 0} stop_lines={i.get('ustop')} "
                f"joins_all_ms={i.get('j_all')} late_pass_pages={i.get('late_pass_pages')} "
                f"handoff_ms={i.get('handoff_ms')}"
                for n, i in r["nodes"].items()))
    for r in res:
        if "dir" not in r:
            continue
        print(f"  INTEGRITY {r['arm']}: chk_errors={r['chk_errors']} holders={r['holders']} "
              f"fault_lines={sum(len(i['bad']) for i in r['nodes'].values())} "
              f"unclean_lines={sum(len(i['unclean']) for i in r['nodes'].values())}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
