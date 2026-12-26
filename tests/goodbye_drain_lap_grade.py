#!/usr/bin/env python3
"""goodbye_drain_lap_grade.py -- grade a GOODBYE-drain unmount-wall lap queue by its READ.

D-2TCP-SURVIVOR-RX-THREAD-HELD-IN-GOODBYE-DRAIN-UNMOUNT-OVER-30S, hypothesis H-GB3: the
survivor's over-30 s unmount is the sum of SERIAL single-commit ledger latencies on its own
teardown path, so with every store commit delayed D ms (dbg_tauth_store_delay_ms) its
unmount grows by about D x its teardown's store commits, and the receive thread's GOODBYE
hold (P-RX-DISPATCH-STATS type=11) by about D x the hand-offs in flight (hrx_busy).

Reads, per arm, the volume check /mxfs/evidence/*_volcheck_<label><arm> (umount_<node>.txt,
kmsg_<node>.txt, chk.txt, census.txt) and the arm file /mxfs/evidence/<label><arm>_arm.txt.

The teardown's commit count comes from P-TAUTH-TEARDOWN-STATS (store_commits= and
ms_total= since 'DLM shutting down').  P-TAUTH-STORE-STATS why=close commits= is the
mount's LIFETIME count, so it cannot stand for the teardown's; a lap without the
teardown line is graded INCOMPLETE on that clause, never estimated.

Usage: tests/goodbye_drain_lap_grade.py <label> <arm>:<delay_ms> [...]
  e.g. tests/goodbye_drain_lap_grade.py gbd2w4 q1:0 s2a:2000 s5a:5000 s5b:5000 s2b:2000 q2:0
Exit 0 when graded (whatever the verdict), 2 on missing evidence for every arm.
"""
import glob
import os
import re
import sys

EV = "/mxfs/evidence"
STALL_S = 30.0
TOL = 0.30
BAD = re.compile(r"BUG:|Oops|blocked for more than|Corruption|MX-DOUBLEGRANT|"
                 r"P-TAUTH-FROZEN-NOT-CONSUMED|P-TAUTH-RELEASE-STUCK|P-TAUTH-FAILSTOP")
TS = re.compile(r"^\[\s*(\d+\.\d+)\]")
KV = re.compile(r"([A-Za-z_][A-Za-z0-9_/]*)=([^\s]+)")


def kv(line):
    return dict(KV.findall(line))


def last(lines, tag):
    """the last line carrying tag, with its kernel timestamp (or None)"""
    for ln in reversed(lines):
        if tag in ln:
            m = TS.match(ln)
            return ln, (float(m.group(1)) if m else None)
    return None, None


def num(d, k, default=None):
    v = d.get(k) if d else None
    if v is None:
        return default
    try:
        return int(v)
    except ValueError:
        try:
            return float(v)
        except ValueError:
            return default


def read_lines(path):
    try:
        with open(path, errors="replace") as f:
            return f.read().splitlines()
    except OSError:
        return []


def grade_arm(label, arm, delay):
    r = {"arm": arm, "delay": delay, "problems": []}
    dirs = sorted(glob.glob(f"{EV}/*_volcheck_{label}{arm}"))
    if not dirs:
        r["problems"].append("no volume-check directory")
        return r
    d = dirs[-1]
    r["dir"] = d
    nodes = sorted(os.path.basename(p)[len("umount_"):-len(".txt")]
                   for p in glob.glob(f"{d}/umount_*.txt"))
    r["nodes"] = {}
    for n in nodes:
        u = read_lines(f"{d}/umount_{n}.txt")
        ul = [x for x in u if x.startswith("UMOUNT rc=")]
        k = kv(ul[-1]) if ul else {}
        lines = read_lines(f"{d}/kmsg_{n}.txt")
        info = {"umount_rc": k.get("rc"), "umount_s": num(k, "us", 0) / 1e6 if k else None,
                "kmsg_lines": len(lines)}
        shut, t_shut = last(lines, "mxfs: DLM shutting down")
        info["t_shut"] = t_shut
        for tag, key in (("P-GOODBYE-DRAIN", "goodbye"), ("P-TAUTH-TEARDOWN-STATS", "teardown"),
                         ("P-RELALL-PREREL", "prerel"), ("P-SHUTDOWN-JOINS", "joins"),
                         ("P-HRX-STATS", "hrx"), ("P-TAUTH-STORE-STATS why=close", "store")):
            ln, t = last(lines, tag)
            info[key] = kv(ln) if ln else None
            info[key + "_t"] = t
        ln, _ = last(lines, "P-RX-DISPATCH-STATS type=11 ")
        info["type11_ms"] = num(kv(ln), "max_ms") if ln else None
        ln, _ = last(lines, "P278-LATE-RELEASE")
        info["late"] = ln.split("mxfs: ", 1)[-1][:90] if ln else None
        info["bad"] = [x[:200] for x in lines if BAD.search(x)]
        info["unclean"] = [x[:200] for x in lines if "P-DEPART-UNCLEAN" in x]
        r["nodes"][n] = info
    surv = [n for n, i in r["nodes"].items() if i["goodbye"]]
    r["survivor"] = surv[0] if len(surv) == 1 else None
    if len(surv) != 1:
        r["problems"].append(f"P-GOODBYE-DRAIN on {len(surv)} nodes (want exactly the survivor)")
    # arm file: "<node> rc=0 dbg_tauth_store_delay_ms=N handoff_rx_shards=1 ver=... m=1"
    arm_lines = [x for x in read_lines(f"{EV}/{label}{arm}_arm.txt") if " rc=" in x]
    r["vers"] = set()
    if not arm_lines:
        r["problems"].append("no arm file")
    for x in arm_lines:
        k = kv(x)
        r["vers"].add(k.get("ver"))
        if num(k, "dbg_tauth_store_delay_ms") != delay:
            r["problems"].append(f"arm reads delay {k.get('dbg_tauth_store_delay_ms')} on {x.split()[0]}")
        if k.get("handoff_rx_shards") not in (None, "1"):
            r["problems"].append(f"arm reads handoff_rx_shards={k.get('handoff_rx_shards')}")
        if k.get("rc") != "0":
            r["problems"].append(f"arm rc={k.get('rc')} on {x.split()[0]}")
    chk = read_lines(f"{d}/chk.txt")
    cl = [x for x in chk if re.search(r"chk_mxfs: (\d+ error\(s\) found|filesystem clean)", x)]
    rc = [x for x in chk if x.startswith("CHK_RC=")]
    r["chk"] = (cl[-1][:120] if cl else "no chk verdict line") + (f" {rc[-1]}" if rc else "")
    m = re.search(r"chk_mxfs: (\d+) error", r["chk"])
    r["chk_errors"] = 0 if "filesystem clean" in r["chk"] else (int(m.group(1)) if m else None)
    hl = [x for x in read_lines(f"{d}/census.txt") if x.startswith("HOLDERS records=")]
    r["holders"] = num(kv(hl[-1]), "records") if hl else None
    return r


def main():
    if len(sys.argv) < 3:
        print(__doc__)
        return 2
    label = sys.argv[1]
    arms = []
    for a in sys.argv[2:]:
        name, _, dl = a.partition(":")
        arms.append((name, int(dl)))
    res = [grade_arm(label, a, dl) for a, dl in arms]
    if all("dir" not in r for r in res):
        print("no evidence for any arm")
        return 2
    vers = set().union(*(r["vers"] for r in res if r.get("vers")))
    print(f"GRADE {label}: builds on the arm files: {sorted(v for v in vers if v)}"
          + ("" if len(vers) == 1 else "  << NOT ONE BUILD"))
    for r in res:
        print(f"\n== {label}{r['arm']} delay={r['delay']} ms  {r.get('dir', '-')}")
        for p in r["problems"]:
            print(f"   INVALID: {p}")
        for n, i in r.get("nodes", {}).items():
            role = "survivor" if n == r.get("survivor") else "departer"
            g, td, pr, j = i["goodbye"], i["teardown"], i["prerel"], i["joins"]
            print(f"   {n} ({role}): UMOUNT rc={i['umount_rc']} wall={i['umount_s']:.2f}s"
                  if i["umount_s"] is not None else f"   {n} ({role}): no UMOUNT line")
            if g:
                print(f"      GOODBYE hrx_ms={g.get('hrx_ms')} hrx_busy={g.get('hrx_busy')} "
                      f"queued={g.get('hrx_queued')} processed={g.get('hrx_processed')} "
                      f"dropped={g.get('hrx_dropped')} mounted={g.get('mounted')} "
                      f"rrq_ms={g.get('rrq_ms')}  type11_ms={i['type11_ms']}")
            if td:
                print(f"      TEARDOWN commits={td.get('commits')} store_commits={td.get('store_commits')} "
                      f"ms_total={td.get('ms_total')} ms_max={td.get('ms_max')} window_ms={td.get('window_ms')}")
            else:
                print("      TEARDOWN: no P-TAUTH-TEARDOWN-STATS line")
            if pr:
                print(f"      PREREL pages={pr.get('pages')} stores={pr.get('stores')} ms={pr.get('ms')} "
                      f"commit_max_ms={pr.get('commit_max_ms')}")
            if j:
                print("      JOINS " + " ".join(f"{k}={j.get(k)}" for k in
                                             ("handoff", "settle", "retire", "depart", "join", "caw")))
            s = i["store"]
            if s:
                print(f"      STORE(lifetime) ticket={s.get('ticket')} publish={s.get('publish')} "
                      f"flush={s.get('flush')} (avg/max ms)")
            if i["late"]:
                print(f"      {i['late']}")
            for b in i["bad"][:5]:
                print(f"      FAULT: {b}")
            for u in i["unclean"][:3]:
                print(f"      UNCLEAN: {u}")
        print(f"   chk: {r.get('chk')}   census HOLDERS records={r.get('holders')}")

    # the READ's clauses
    def swall(r):
        s = r.get("survivor")
        return r["nodes"][s]["umount_s"] if s else None

    valid = [r for r in res if "dir" in r and not r["problems"]]
    q = [swall(r) for r in valid if r["delay"] == 0 and swall(r) is not None]
    qbase = sum(q) / len(q) if q else None
    qh = [r["nodes"][r["survivor"]]["type11_ms"] for r in valid if r["delay"] == 0
          and r["nodes"][r["survivor"]]["type11_ms"] is not None]
    qhold = sum(qh) / len(qh) if qh else None
    print("\nREAD")
    print(f"  Q survivor walls {['%.2f' % x for x in q]} base={qbase if qbase is None else round(qbase, 2)} s")
    verdicts, incomplete = [], []
    for r in valid:
        if r["delay"] == 0:
            continue
        s = r["survivor"]
        i = r["nodes"][s]
        td = i["teardown"]
        w = i["umount_s"]
        if qbase is None or w is None:
            incomplete.append(f"{r['arm']}: no Q base or no survivor wall")
            continue
        growth = w - qbase
        line = f"  {r['arm']} D={r['delay']}: survivor wall {w:.2f}s growth {growth:+.2f}s"
        ok = True
        if not td:
            incomplete.append(f"{r['arm']}: no P-TAUTH-TEARDOWN-STATS on the survivor")
            ok = None
        else:
            n = num(td, "store_commits", 0)
            pred = r["delay"] * n / 1000.0
            ratio = growth / pred if pred else None
            line += f"; D x store_commits({n}) = {pred:.2f}s ratio={ratio if ratio is None else round(ratio, 2)}"
            line += f"; ms_total/window={num(td, 'ms_total', 0)}/{num(td, 'window_ms', 0)}"
            if ratio is None or abs(ratio - 1) > TOL:
                ok = False
        g = i["goodbye"]
        busy = num(g, "hrx_busy", 0)
        t11 = i["type11_ms"]
        if busy and t11 is not None and qhold is not None:
            # the Q arms already hold ~0.7 s (the in-flight item at full speed):
            # what must scale with D is the hold's growth over Q's
            hp = r["delay"] * busy
            hr = (t11 - qhold) / hp
            line += (f"; hold {t11}ms (Q {qhold:.0f}ms) growth vs D x hrx_busy({busy}) = {hp}ms "
                     f"ratio={hr:.2f}")
            if abs(hr - 1) > TOL and ok is not None:
                ok = False
        else:
            line += f"; hold {t11}ms, hrx_busy={busy} (no in-flight hand-off: hold clause not applicable)"
        line += "  -> " + ("scales" if ok else ("INCOMPLETE" if ok is None else "does NOT scale"))
        print(line)
        verdicts.append((r["delay"], ok))
    d2 = [ok for dl, ok in verdicts if dl == 2000]
    d5 = [ok for dl, ok in verdicts if dl == 5000]
    if incomplete or not d2 or not d5 or None in d2 + d5:
        h = "INCOMPLETE (" + "; ".join(incomplete or ["an S2 or S5 arm is missing or invalid"]) + ")"
    elif all(d2 + d5):
        h = "SUPPORTED"
    else:
        h = "FALSIFIED"
    print(f"  H-GB3: {h}")
    rep = [f"{r['arm']} {swall(r):.2f}s" for r in valid if swall(r) is not None and
           (swall(r) >= STALL_S or r["nodes"][r["survivor"]]["umount_rc"] == "stuck")]
    print(f"  REPRODUCED (survivor unmount >= {STALL_S:.0f}s or stuck): {rep or 'no'}")
    for r in res:
        if "dir" not in r:
            continue
        faults = sum(len(i["bad"]) for i in r["nodes"].values())
        unclean = sum(len(i["unclean"]) for i in r["nodes"].values())
        print(f"  INTEGRITY {r['arm']}: chk_errors={r['chk_errors']} holders={r['holders']} "
              f"fault_lines={faults} unclean_lines={unclean}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
