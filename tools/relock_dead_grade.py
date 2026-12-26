#!/usr/bin/env python3
"""relock_dead_grade.py -- the measures of a tests/noino_reclaim_lap.sh lap for
D-2TCP-RENAME-ON-A-DEAD-INCARNATION-AND-A-CREATE-OF-ITS-REUSED-NUMBER-DEADLOCK,
read from its evidence directory, per node.  It prints what the queues' READs
(lapq_rcd1, lapq_rcd2, lapq_prr4) grade on; it gives no verdict.

Usage: tools/relock_dead_grade.py <evidence dir> [<evidence dir> ...]

Per node (kmsg_A.txt / kmsg_B.txt, ctr_A.txt / ctr_B.txt):
  ctr        every NCL_CTR value whose name starts with preacq_relock_,
             rename_setlock_, dbg_preacq_relock_ or dbg_rename_setlock_
  relock     P-PREACQ-RELOCK-DEAD lines: total, by drop, those with later>0,
             those with later>0 and held_ms>0 (an injected hold of the
             deadlock's shape), asked=1; P-PREACQ-RELOCK-INJECT lines
  setlock    the same for P-RENAME-SETLOCK-DEAD / P-RENAME-SETLOCK-INJECT
  waits      each P36-STACK's wait site: the frames after mxfs_dlm_ilock_begin
             (a hand-off relock reads 'xfs_lock_inodes<mxfs_trans_agwait_handoff',
             a create 'xfs_ilock<xfs_iget<xfs_icreate'), with its inode and mode
  retries    per inode its longest wait: a run of P36-RETRY lines whose
             retries_left counts down (first to last, seconds, and its retries),
             longest first, with how many waits that inode had: a wait that never
             ended spans to the lap's end
  agwait     (lapq_cah2) P36-STACK dumps whose frames have mxfs_ag_dlm_lock
             directly under xfs_dialloc: a create's blocking AG wait in the
             allocator; the ctr line also prints create_agwait_* counters
  holders    per inode the holders P-LKTIMEOUT-HOLDER named
  hung       hung-task reports: count, and each task's first report and the
             largest 'more than N seconds'
  faults     shutdown lines ('Filesystem has been shut down', 'Corruption of
             in-memory data'), BUG:/Oops lines
  nlink0     (D-2TCP-NOINO-SOAK-OPS-STALL-OVER-30S-WITH-LOCK-TIMEOUTS-ON-THE-
             SHARED-DIR, H-NLINK0; lapq_nul1 / lapq_nus1) dead lines with
             unlinked=1 (setlock, relock); P-PREACQ-HOLD-RELOCK by outcome and
             those with relock_ms >= 6000; each such slow relock's member (the
             same pid's P-PREACQ-RELOCK-DEAD within 2 s before it, if any) and
             whether that member had a 'P9-NLEDGE from_disk ... new=0' reload
             within 60 s before; PREACQ-EXHAUST lines; the soak's STALL lines
             (soak_<node>.txt)
Per lap: the cold audit (chk_mxfs output in chk.txt, if the lap ran it): its rc
line and the count of orphan lines ('on NO AGI unlinked bucket').
"""
import os
import re
import sys

KMSG_RE = re.compile(r"^(\d+),(\d+),(\d+),[^;]*;(.*)$")
CTR_PREFIXES = ("preacq_relock_", "rename_setlock_", "dbg_preacq_relock_",
                "dbg_rename_setlock_", "setlock_unlinked_", "create_agwait_")


def kmsg_lines(path):
    """Yield (seconds, message) for each record of a /dev/kmsg capture."""
    with open(path, "rb") as f:
        for raw in f:
            line = raw.decode("utf-8", "replace").rstrip("\n")
            m = KMSG_RE.match(line)
            if not m:
                continue
            yield int(m.group(3)) / 1e6, m.group(4)


def field(msg, name):
    m = re.search(r"\b%s=(\S+)" % re.escape(name), msg)
    return m.group(1) if m else None


def dead_lines(msgs, tag):
    total = drop1 = drop0 = later = held = asked = 0
    for _, msg in msgs:
        if tag not in msg:
            continue
        total += 1
        if field(msg, "drop") == "1":
            drop1 += 1
        else:
            drop0 += 1
        lt = int(field(msg, "later") or 0)
        hm = int(field(msg, "held_ms") or 0)
        if lt > 0:
            later += 1
            if hm > 0:
                held += 1
        if field(msg, "asked") == "1":
            asked += 1
    return ("lines=%d drop1=%d drop0=%d later>0=%d later>0_held=%d asked=%d"
            % (total, drop1, drop0, later, held, asked))


def dialloc_waits(msgs):
    """P36-STACK dumps whose call trace, '?' guesses skipped, has
    mxfs_ag_dlm_lock immediately followed by xfs_dialloc (the allocator's
    blocking pass waiting for an AG grant; xfs_dialloc_try_ag is inlined)."""
    n = 0
    for i, (_, msg) in enumerate(msgs):
        if "P36-STACK" not in msg:
            continue
        frames = []
        for _, fm in msgs[i + 1:i + 80]:
            fm = fm.strip()
            if "P36-STACK" in fm:
                break
            m = re.match(r"^(\?\s+)?([A-Za-z_][A-Za-z0-9_.]*)\+0x", fm)
            if not m or m.group(1):
                continue
            frames.append(m.group(2))
            if m.group(2) in ("xfs_create", "do_syscall_64"):
                break
        if any(a == "mxfs_ag_dlm_lock" and b == "xfs_dialloc"
               for a, b in zip(frames, frames[1:])):
            n += 1
    return n


def node_report(evdir, node):
    kpath = os.path.join(evdir, "kmsg_%s.txt" % node)
    cpath = os.path.join(evdir, "ctr_%s.txt" % node)
    print("node %s:" % node)
    if os.path.exists(cpath):
        vals = []
        with open(cpath, "rb") as f:
            for raw in f:
                line = raw.decode("utf-8", "replace").strip()
                m = re.match(r"^NCL_CTR (\S+)=(\S*)$", line)
                if m and m.group(1).startswith(CTR_PREFIXES):
                    vals.append("%s=%s" % (m.group(1), m.group(2)))
        print("  ctr     " + (" ".join(vals) if vals else "(none of these counters)"))
    else:
        print("  ctr     (no ctr_%s.txt)" % node)
    if not os.path.exists(kpath):
        print("  (no kmsg_%s.txt)" % node)
        return
    msgs = list(kmsg_lines(kpath))
    last_t = msgs[-1][0] if msgs else 0.0
    print("  relock  %s inject=%d" % (dead_lines(msgs, "P-PREACQ-RELOCK-DEAD"),
          sum(1 for _, m in msgs if "P-PREACQ-RELOCK-INJECT" in m)))
    print("  setlock %s inject=%d" % (dead_lines(msgs, "P-RENAME-SETLOCK-DEAD"),
          sum(1 for _, m in msgs if "P-RENAME-SETLOCK-INJECT" in m)))
    # wait sites: frames after mxfs_dlm_ilock_begin in the records following P36-STACK
    sites = {}
    for i, (_, msg) in enumerate(msgs):
        if "P36-STACK" not in msg:
            continue
        key = "ino=%s mode=%s" % (field(msg, "ino"), field(msg, "mode"))
        frames = []
        seen = False
        misses = 0
        for _, fm in msgs[i + 1:i + 80]:
            fm = fm.strip()
            if "P36-STACK" in fm:
                break
            # '? fn+0x..' frames are the unwinder's guesses: skipped, not a break
            m = re.match(r"^(\?\s+)?([A-Za-z_][A-Za-z0-9_.]*)\+0x", fm)
            if not m:
                # another CPU's record can land inside a stack: give up only
                # after three in a row once the frames have started
                if seen:
                    misses += 1
                    if misses >= 3:
                        break
                continue
            misses = 0
            if m.group(1):
                continue
            fn = m.group(2)
            if seen:
                frames.append(fn)
                if len(frames) >= 5:
                    break
            elif fn == "mxfs_dlm_ilock_begin":
                seen = True
        site = "<".join(frames) if frames else "(no ilock_begin frame)"
        sites[(key, site)] = sites.get((key, site), 0) + 1
    print("  waits   %d P36-STACK" % sum(sites.values()))
    for (key, site), n in sorted(sites.items(), key=lambda kv: -kv[1])[:8]:
        print("          %dx %s %s" % (n, key, site))
    print("  agwait  dialloc_blocked=%d (P36-STACK whose frames have mxfs_ag_dlm_lock directly"
          " under xfs_dialloc: a create's blocking AG wait in the allocator)" % dialloc_waits(msgs))
    # One wait is one run of P36-RETRY lines whose retries_left counts down; the
    # kernel starts it at its maximum again for the next wait on the same inode,
    # so a count that does not go down begins a new wait.  Spanning first to last
    # line per inode instead adds separate waits together (lapq_rcd1 line 5,
    # node B: four waits of at most 11 s read as one of 237 s).
    # Every wait's first timeout also prints P36-STACK at the same instant, and
    # a wait's budget can start low (retries_left=2), below where the last one
    # ended, so a retry beside a P36-STACK of its inode begins a wait too
    # (lapq_rcd1 line 7, node B: a 10 s wait ending at 50 and a 2 s one starting
    # at 2 read as one of 82 s).
    firsts = set()
    for t, msg in msgs:
        if "P36-STACK" in msg:
            firsts.add((field(msg, "ino"), round(t, 3)))
    waits = {}
    for t, msg in msgs:
        if "P36-RETRY" in msg:
            ino = field(msg, "ino")
            left = int(field(msg, "retries_left") or -1)
            runs = waits.setdefault(ino, [])
            if runs and left >= 0 and left < runs[-1][3] and (ino, round(t, 3)) not in firsts:
                runs[-1][1] = t
                runs[-1][2] += 1
                runs[-1][3] = left
            else:
                runs.append([t, t, 1, left])
    longest = {ino: max(runs, key=lambda r: r[1] - r[0]) for ino, runs in waits.items()}
    order = sorted(longest, key=lambda i: -(longest[i][1] - longest[i][0]))
    print("  retries %d inodes, %d waits (lap's last record at %.1f s)"
          % (len(waits), sum(len(r) for r in waits.values()), last_t))
    # P36 lines carry no pid: two tasks' waits on one inode interleaved split
    # into short runs here, so every inode's whole first-to-last span is printed
    # beside its longest run, and a run much shorter than the span is read from
    # the lines before it is believed.
    for ino in order[:6]:
        t0, t1, n, _ = longest[ino]
        runs = waits[ino]
        print("          ino=%s longest wait %.1f..%.1f s span=%.1f s retries=%d;"
              " all %d waits %.1f..%.1f s"
              % (ino, t0, t1, t1 - t0, n, len(runs), runs[0][0], runs[-1][1]))
    holders = {}
    for _, msg in msgs:
        if "P-LKTIMEOUT-HOLDER" in msg:
            ino = field(msg, "ino")
            holders.setdefault(ino, set()).add("%s/%s" % (field(msg, "holder"), field(msg, "hmode")))
    for ino in order[:6]:
        if ino in holders:
            print("          holders ino=%s %s" % (ino, ",".join(sorted(holders[ino]))))
    hung = {}
    for t, msg in msgs:
        m = re.search(r"task (\S+) blocked for more than (\d+) seconds", msg)
        if m:
            h = hung.setdefault(m.group(1), [t, 0, 0])
            h[1] = max(h[1], int(m.group(2)))
            h[2] += 1
    print("  hung    %d reports" % sum(h[2] for h in hung.values()))
    for task, (t0, mx, n) in sorted(hung.items(), key=lambda kv: kv[1][0])[:6]:
        print("          %s first %.1f s, up to %d s, %d reports" % (task, t0, mx, n))
    shut = sum(1 for _, m in msgs if "Filesystem has been shut down" in m
               or "Corruption of in-memory data" in m)
    bug = sum(1 for _, m in msgs if re.search(r"\bBUG:|\bOops\b", m))
    print("  faults  shutdown_lines=%d bug_lines=%d" % (shut, bug))
    nlink0_report(evdir, node, msgs)


def nlink0_report(evdir, node, msgs):
    un_set = sum(1 for _, m in msgs if "P-RENAME-SETLOCK-DEAD" in m and field(m, "unlinked") == "1")
    un_rel = sum(1 for _, m in msgs if "P-PREACQ-RELOCK-DEAD" in m and field(m, "unlinked") == "1")
    outcomes = {}
    slow = []
    for i, (t, m) in enumerate(msgs):
        if "P-PREACQ-HOLD-RELOCK" not in m:
            continue
        oc = field(m, "outcome") or "?"
        outcomes[oc] = outcomes.get(oc, 0) + 1
        if int(field(m, "relock_ms") or 0) >= 6000:
            slow.append(i)
    exhaust = sum(1 for _, m in msgs if "PREACQ-EXHAUST" in m)
    print("  nlink0  setlock_unlinked1=%d relock_unlinked1=%d hold_relock %s slow_relocks(>=6000ms)=%d exhaust=%d"
          % (un_set, un_rel, " ".join("%s=%d" % kv for kv in sorted(outcomes.items())),
             len(slow), exhaust))
    for i in slow:
        t, m = msgs[i]
        pid = field(m, "pid")
        member = None
        for t2, m2 in reversed(msgs[:i]):
            if t - t2 > 2.0:
                break
            if "P-PREACQ-RELOCK-DEAD" in m2 and field(m2, "pid") == pid:
                member = m2
                break
        if member is None:
            print("          slow relock %.1f s outcome=%s relock_ms=%s pid=%s: no dead member line"
                  % (t, field(m, "outcome"), field(m, "relock_ms"), pid))
            continue
        ino = field(member, "ino")
        n0 = [t3 for t3, m3 in msgs
              if "P9-NLEDGE from_disk" in m3 and field(m3, "ino") == ino
              and field(m3, "new") == "0" and 0 <= t - t3 <= 60.0]
        print("          slow relock %.1f s outcome=%s relock_ms=%s pid=%s: dead member ino=%s unlinked=%s;"
              " nlink-0 reload within 60 s before: %s"
              % (t, field(m, "outcome"), field(m, "relock_ms"), pid, ino, field(member, "unlinked"),
                 ("%d (last %.1f s)" % (len(n0), max(n0))) if n0 else "none"))
    spath = os.path.join(evdir, "soak_%s.txt" % node)
    if os.path.exists(spath):
        with open(spath, "rb") as f:
            stalls = [l.decode("utf-8", "replace").strip() for l in f
                      if b"STALL" in l and b"took" in l]
        print("  stall   %d soak STALL lines" % len(stalls))
        for s in stalls[:6]:
            print("          " + s[:200])


def lap_report(evdir):
    print("=== %s" % evdir)
    for node in ("A", "B"):
        node_report(evdir, node)
    chk = os.path.join(evdir, "chk.txt")
    if os.path.exists(chk):
        with open(chk, "rb") as f:
            text = f.read().decode("utf-8", "replace")
        rcs = re.findall(r"(?m)^.*\brc=\d+.*$", text)
        orphans = len(re.findall(r"on NO AGI unlinked bucket", text))
        clean = "filesystem clean" in text
        print("  chk     clean=%d orphan_lines=%d %s" % (1 if clean else 0, orphans,
              (rcs[-1][:160] if rcs else "")))
    else:
        print("  chk     (no chk.txt: the cold audit did not run)")


def main(argv):
    if len(argv) < 2:
        print(__doc__.strip().splitlines()[0])
        print("usage: tools/relock_dead_grade.py <evidence dir> [...]")
        return 2
    for d in argv[1:]:
        if not os.path.isdir(d):
            print("not a directory: %s" % d)
            return 2
        lap_report(d)
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
