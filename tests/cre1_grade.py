#!/usr/bin/env python3
"""tests/cre1_grade.py -- the numbers lapq_cre1's READ grades by, per lap.

    tests/cre1_grade.py [label]        default label cre1 (/mxfs/evidence/lapq_<label>.log)

For each tests/noino_reclaim_lap.sh lap of the queue: its arm as the lap itself
read it back (NCL_CTR bast_stale_recheck / dbg_p142_window_ms / dbg_p142_spin_us,
both nodes, and the spin counters p142_spin_met_n -- spins that ended with the
work holding the last reference on a cached inode, the race met --,
p142_spin_timeout_n and p142_spin_entry1_n, read after the soak), the
module it ran, and from its kept kernel logs (kmsg_A.txt, kmsg_B.txt, from the
lap's mark) and follow_*/umount_* files:

  stale        P142-BWORK-STALE + P142-DWORK-STALE lines (the probe prints the
               first 60 a module load, so this is a floor): works that fired on
               an inode not yet in the cache -- the exposure
  lastref      P142-*-LASTREF lines, split by now_current=1 (the kept reference
               is on the cache's own inode: an orphan) and now_current=0
  recheck      P142-*-RECHECK lines (the fix met the race and ran the ordinary
               release), and P126-DEMOTE-RACE / P72-STALE-REQUEUE lines on a
               rechecked inode within 1 s after its RECHECK (a second release)
  spin_met     P142-*-SPIN-MET lines (the TEST spin saw the race; kernel log, so
               the same window as the LASTREF/RECHECK counts)
  unretired    P34H-POISON-UNRETIRED lines, and how many name the same (ip, ino)
               as an EARLIER LASTREF now_current=1 or RECHECK line of the same
               node's log (slab addresses are reused, so ip alone is not identity)
  stability    BUG, Oops, WARNING, hung task, xfs shutdown, Busy inodes,
               P202 leaked>0, MX-DOUBLEGRANT lines, including postumount_*.txt
               (UNLOAD_CHECK=1: the unmount and module unload, after the END mark)

It prints numbers and the lines behind the orphan and stability counts; the
verdict is the READ's, applied by whoever grades.
"""
import os
import re
import sys

EV = "/mxfs/evidence"
STAB = re.compile(r"BUG:|Oops|WARNING:|blocked for more than|hung_task|"
                  r"Filesystem has been shut down|xfs_do_force_shutdown|"
                  r"Busy inodes|MX-DOUBLEGRANT|P202-LEAKED-INODE-TOTAL leaked=[1-9]")
LASTREF = re.compile(r"P142-(BWORK|DWORK)-LASTREF ip=(\S+) ino=(\d+) now_current=(\d)")
RECHECK = re.compile(r"P142-(BWORK|DWORK)-RECHECK ip=(\S+) ino=(\d+)")
SECOND = re.compile(r"(P126-DEMOTE-RACE|P72-STALE-REQUEUE) ino=(\d+)")
TS = re.compile(r"^\d+,\d+,(\d+),")      # /dev/kmsg record: level,seq,usec,-;
UNRET = re.compile(r"P34H-POISON-UNRETIRED ip=(\S+) ino=(\d+)")
SPINMET = re.compile(r"P142-(BWORK|DWORK)-SPIN-MET ip=(\S+) ino=(\d+)")
SPINTO = re.compile(r"P142-(?:BWORK|DWORK)-SPIN-TIMEOUT .*? now_current=(\d) .*? inew=(\d)")


def read(path):
    try:
        with open(path, errors="replace") as f:
            return f.read().splitlines()
    except OSError:
        return None


def lap_files(evdir):
    out = {}
    for name in sorted(os.listdir(evdir)):
        if name.startswith(("kmsg_", "follow_", "umount_", "postumount_")) and name.endswith(".txt"):
            out[name] = read(os.path.join(evdir, name)) or []
    return out


def grade_lap(n, qline):
    m = re.search(r"console=(\S+)", qline)
    console = read(m.group(1)) if m else None
    if console is None:
        print(f"lap {n}: no console ({qline[:120]})")
        return
    text = " ".join(console)
    if "NCL_LAP_START" not in text:
        return  # not a soak lap (build, knob gate)
    res = re.search(r"RESULT: (\S+)", text)
    # noino_reclaim_lap.sh and p142_create_lookup_lap.sh keep the same files
    evm = re.search(r"evidence=(/mxfs/evidence/(?:noino_reclaim|p142cl)/\S+)", text)
    mod = re.search(r"module=(\w+)@", qline)
    ctr = {}
    for node in ("A", "B"):
        cm = re.search(r"NCL_COUNTERS %s: (.*?)(?:NCL_COUNTERS|$)" % node, text)
        if cm:
            for k, v in re.findall(r"NCL_CTR (\w+)=(\S+)", cm.group(1)):
                ctr[(node, k)] = v
    # dbg_p142_spin_us and its three counters exist from cre2 on; a lap whose
    # EXTRA_CTRS did not name them prints '?' for them
    arm = " ".join(f"{nd}:{k}={ctr.get((nd, k), '?')}"
                   for nd in ("A", "B")
                   for k in ("bast_stale_recheck", "dbg_p142_window_ms",
                             "dbg_p142_spin_us", "p142_spin_met_n",
                             "p142_spin_timeout_n", "p142_spin_entry1_n",
                             "dbg_lookup_bind_delay_ms",
                             "dbg_lookup_bind_delay_n", "lookup_rebind_n",
                             "p142_spin_timeout_cur_n",
                             "dbg_p142_insert_delay_us", "p142_insert_delay_n",
                             "p142_force_rebind_n", "p142_spin_yield_n",
                             "p142_recheck_n", "p142_orphan_n",
                             "p142_requeue_n", "p142_requeue_slow_n"))
    print(f"lap {n}: RESULT={res.group(1) if res else 'none'} module={mod.group(1) if mod else '?'} {arm}")
    if not evm or not os.path.isdir(evm.group(1)):
        print(f"  no evidence dir ({evm.group(1) if evm else 'none'})")
        return
    files = lap_files(evm.group(1))
    print(f"  evidence={evm.group(1)} kept={','.join(sorted(files))}")
    # tests/p142_create_lookup_lap.sh's reader: its tally and every record it
    # read that was not the record written there (owner = the file it belongs to)
    rd = os.path.join(evm.group(1), "reader_A.txt")
    if os.path.isfile(rd):
        with open(rd, errors="replace") as f:
            rlines = f.read().splitlines()
        tally = [l for l in rlines if l.startswith("P142CL READER")]
        bad = [l for l in rlines if l.startswith("PROBLEM badrec")]
        part = [l for l in rlines if l.startswith("PROBLEM partialrec")]
        inos = sorted({m.group(1) for m in (re.search(r" ino=(\d+)", l) for l in bad) if m})
        print(f"  reader: {tally[-1] if tally else 'NO TALLY'} badrec_lines={len(bad)} partialrec_lines={len(part)} bad_inos={','.join(inos)}")
    for name in ("kmsg_A.txt", "kmsg_B.txt"):
        lines = files.get(name)
        if lines is None:
            print(f"  {name}: MISSING")
            continue
        stale = sum(1 for l in lines if re.search(r"P142-(BWORK|DWORK)-STALE", l))
        lr = [LASTREF.search(l) for l in lines]
        lr = [x for x in lr if x]
        rk = []
        second_after = 0
        for i, l in enumerate(lines):
            m = RECHECK.search(l)
            if m:
                t = TS.match(l)
                rk.append((m, int(t.group(1)) if t else None))
        rk_ino = {}
        for m, t in rk:
            if t is not None:
                rk_ino.setdefault(m.group(3), []).append(t)
        for l in lines:
            m = SECOND.search(l)
            t = TS.match(l)
            if m and t and m.group(2) in rk_ino:
                tt = int(t.group(1))
                if any(0 <= tt - t0 <= 1000000 for t0 in rk_ino[m.group(2)]):
                    second_after += 1
        # identity is (ip, ino): a slab address is reused over a 600 s lap; a
        # P34H counts against a LASTREF/RECHECK only if it comes after it
        orphan_first = {}
        recheck_first = {}
        un = []
        spin_met = 0
        spin_to = {}  # (now_current, inew) -> P142-*-SPIN-TIMEOUT lines (first 60)
        for i, l in enumerate(lines):
            m = LASTREF.search(l)
            if m and m.group(4) == "1":
                orphan_first.setdefault((m.group(2), m.group(3)), i)
            m = RECHECK.search(l)
            if m:
                recheck_first.setdefault((m.group(2), m.group(3)), i)
            m = UNRET.search(l)
            if m:
                un.append((i, (m.group(1), m.group(2))))
            if SPINMET.search(l):
                spin_met += 1
            m = SPINTO.search(l)
            if m:
                spin_to[(m.group(1), m.group(2))] = spin_to.get((m.group(1), m.group(2)), 0) + 1
        un_orphan = [(i, k) for i, k in un if k in orphan_first and orphan_first[k] < i]
        un_recheck = [(i, k) for i, k in un if k in recheck_first and recheck_first[k] < i]
        print(f"  {name}: lines={len(lines)} stale={stale} spin_met={spin_met} "
              f"lastref_now1={sum(1 for x in lr if x.group(4) == '1')} "
              f"lastref_now0={sum(1 for x in lr if x.group(4) == '0')} "
              f"recheck={len(rk)} second_release_within_1s={second_after} "
              f"unretired={len(un)} "
              f"unretired_on_orphan={len(un_orphan)} "
              f"unretired_on_recheck={len(un_recheck)} "
              f"spin_timeout_lines[cur,inew]={dict(sorted(spin_to.items()))}")
        for i, l in enumerate(lines):
            if LASTREF.search(l) and "now_current=1" in l:
                print(f"    {name}:{i + 1}: {l[:220]}")
        for i, _ in (un_orphan + un_recheck)[:8]:
            print(f"    {name}:{i + 1}: {lines[i][:220]}")
    for name, lines in sorted(files.items()):
        hits = [(i, l) for i, l in enumerate(lines) if STAB.search(l)]
        print(f"  {name}: stability_lines={len(hits)}")
        for i, l in hits[:8]:
            print(f"    {name}:{i + 1}: {l[:220]}")


def main():
    label = sys.argv[1] if len(sys.argv) > 1 else "cre1"
    log = read(f"{EV}/lapq_{label}.log")
    if log is None:
        print(f"no {EV}/lapq_{label}.log")
        return 2
    for l in log:
        m = re.match(r"QUEUE lap=(\d+) ", l)
        if m and "console=" in l:
            grade_lap(int(m.group(1)), l)
    done = [l for l in log if l.startswith("QUEUE DONE")]
    print(done[-1] if done else "QUEUE not done")
    return 0


if __name__ == "__main__":
    sys.exit(main())
