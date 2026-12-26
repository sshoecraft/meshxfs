#!/usr/bin/env python3
"""Grade tests/fourkn_merge_disk_load_ab.sh laps for the caw_purge_threads A/B.

One block per lap evidence directory, every number read from the lap's own files:

  * each node's whole-table CAW purges, in order: flags (0x1 KEEP_EX, 0x2
    SKIP_TRACKED), threads, ms, purged.  From P-CAW-PURGE-WALL; a build without
    that line falls back to the P-H22-PURGE-MASK ENTRY/DONE timestamps (threads=?).
  * the remount walls from lap.txt: the first node's second mount measured from
    the chk line before it, the second node's from the first node's mount.  A
    mount with no OK line is reported as NOT COMPLETED, never as a number.
  * the workload (WORKER_DONE / WORKER_STOPPED rounds, errors), iwr_merge_failed,
    chk_mxfs verdicts and every FAIL line.
  * the PEER's heartbeat beats while the second node remounts.  The first node to
    remount is the peer: after its own second mount's last purge, the only thing
    the lap does is the other node's remount, so its beats from that point to the
    end of its log are read on its own clock, with no cross-node alignment.
    Needs hb_slow_log_ms=0 (P-HB-SLOW on every beat); with no P-HB-SLOW line in
    that window the measure is reported ABSENT, not zero.
  * BUG/Oops/hung-task/withdrawal/corruption lines in either kernel log, the
    lap's STALL samples and its sda saturation line.

Usage: tests/caw_purge_ab_grade.py <evidence-dir> [<evidence-dir> ...]
"""
import os
import re
import statistics
import sys

KMSG_RE = re.compile(r'^(\d+),(\d+),(\d+),[^;]*;(.*)$')
WALL_RE = re.compile(r'P-CAW-PURGE-WALL mask=(0x[0-9a-f]+) flags=(0x[0-9a-f]+) '
                     r'threads=(\d+) ms=(\d+) purged=(-?\d+) retained=(-?\d+)'
                     r'(?: started=(\d+) width_from=(\S+))?')
# per-remount milestones: the span P-LBS-REGIONS -> 'Ending clean mount', and the
# phase lines the READs grade (settle wait, admission sweep, the table scans)
SPAN_START = 'P-LBS-REGIONS'
SPAN_END = 'Ending clean mount'
PHASE_RE = re.compile(r'(P-BARRIER-CLOCK result=\S+ wait_ms=\d+|'
                      r'P-ADMIT-SWEEP table=\d+ table_rc=-?\d+ slot_reads=\d+ ms=\d+|'
                      r'P-HBSCAN phase=\S+ scan=\S+ table=\d+ table_rc=-?\d+ slot_reads=\d+ ms=\d+|'
                      r'P-PATH-AVOID[^-]*|P-BOOT-SCAN-VERDICT[^-]*|P226-SETTLE-DEFER\S*[^-]*)')
# the READs' safety and peer-liveness signatures, counted per node.  Each is a
# string the module really prints: the lease's missed-beat warning is 'may be
# unreachable' (dlm/lease.c), and its gap summaries are read for max_gap_ms below
SAFETY_SIGS = ('MX-DOUBLEGRANT', 'P-TAUTH-DOUBLE-GRANT', 'P294-REAFFIRM-EPOCH-MISMATCH',
               'P-DEPART-UNCLEAN-SETTLE-PENDING', 'P231-PURGE-INCOMPLETE', 'may be unreachable',
               'P-PATH-AVOID', 'self-fence', 'lease expired', 'P225-ADOPT-RETAINED',
               'P-DEPART-SETTLE-DEFER-RETRY', 'P226-SETTLE-DEFER-RETRY', 'P226-SETTLE-DEFER-STOPPED',
               'P226-SETTLE-FRESH-LEFTOVER', 'BUG:', 'Oops', 'blocked for more than')
GAP_RE = re.compile(r'P-LEASE-(RX|TX)-GAP-SUMMARY .*?max_gap_ms=(\d+)')
AGE_RE = re.compile(r'P-HB-SLOW slot=-?\d+ .*?age_since_last_ok_ms=(\d+)')
ENTRY_RE = re.compile(r'P-H22-PURGE-MASK ENTRY dead_mask=(0x[0-9a-f]+)')
DONE_RE = re.compile(r'P-H22-PURGE-MASK DONE mask=(0x[0-9a-f]+) flags=(0x[0-9a-f]+) '
                     r'purged=(-?\d+)')
HB_RE = re.compile(r'P-HB-SLOW slot=(-?\d+) write_ms=(\d+) lockwait_ms=(\d+) rc=(-?\d+)')
# failure signatures only: routine lines that merely contain 'withdraw' or
# 'corrupt=0' (P290-AUTH-WITHDRAW-THREAD, P304-RETIRE-QUIESCED) are not matched
BAD_RE = re.compile(r'BUG:|Oops|blocked for more than|[Cc]orruption|Shutting down filesystem|'
                    r'force_shutdown|P231-PURGE-INCOMPLETE|P-HB-IO-LATE|heartbeat write failed|'
                    r'P-RMAN-GUARD-REFUSED|P226-SETTLE-DEGRADED|P226-PURGE-REFUSED|lease expired')
TS_RE = re.compile(r'^(\d{4}-\d\d-\d\dT\d\d:\d\d:\d\dZ) (\S+) (.*)$')


def read_kmsg(path):
    """[(seconds, message)] from a followed /dev/kmsg capture."""
    out = []
    try:
        with open(path, errors='replace') as f:
            for line in f:
                m = KMSG_RE.match(line.rstrip('\n'))
                if m:
                    out.append((int(m.group(3)) / 1e6, m.group(4)))
    except OSError:
        return None
    return out


def purges(kmsg):
    """Every whole-table purge, in order: dict(t_end, flags, threads, ms, purged)."""
    res = []
    walls = [(t, WALL_RE.search(msg)) for t, msg in kmsg if 'P-CAW-PURGE-WALL' in msg]
    walls = [(t, m) for t, m in walls if m]
    if walls:
        for t, m in walls:
            res.append(dict(t_end=t, flags=m.group(2), threads=m.group(3),
                            ms=int(m.group(4)), purged=int(m.group(5)),
                            retained=int(m.group(6)), started=m.group(7) or '?',
                            width_from=m.group(8) or '?'))
        return res
    entry = None
    for t, msg in kmsg:
        if ENTRY_RE.search(msg):
            entry = t
        else:
            m = DONE_RE.search(msg)
            if m and entry is not None:
                res.append(dict(t_end=t, flags=m.group(2), threads='?',
                                ms=int(round((t - entry) * 1000)), purged=int(m.group(3)),
                                retained=0, started='?', width_from='?'))
                entry = None
    return res


def lap_lines(path):
    """[(iso, word, rest)] from lap.txt."""
    out = []
    try:
        with open(path, errors='replace') as f:
            for line in f:
                m = TS_RE.match(line.rstrip('\n'))
                if m:
                    out.append(m.groups())
    except OSError:
        pass
    return out


def iso_s(iso):
    hh, mm, ss = iso[11:19].split(':')
    return int(hh) * 3600 + int(mm) * 60 + int(ss)


def pct(vals, p):
    vals = sorted(vals)
    k = min(len(vals) - 1, max(0, int(round(p / 100.0 * (len(vals) - 1)))))
    return vals[k]


def grade(d):
    print('=== %s' % d)
    run = os.path.join(d, 'run.log')
    try:
        with open(run, errors='replace') as f:
            runlog = f.read().splitlines()
    except OSError:
        runlog = []
    for line in runlog:
        # 'kernel log is not whole' means a follower lost marks: every zero count
        # below is then unproven for that node, so it is printed with the rest
        if line.startswith(('LAP ', 'LOAD-SAW', 'INFO sda', 'STALL', 'RESULT')) or 'not whole' in line:
            print('  run: %s' % line[:200])

    lines = lap_lines(os.path.join(d, 'lap.txt'))
    head = ''
    try:
        with open(os.path.join(d, 'lap.txt'), errors='replace') as f:
            head = f.readline()
    except OSError:
        pass
    m = re.search(r"modargs='([^']*)'", head)
    print('  modargs: %s' % (m.group(1) if m else 'NOT READ'))
    m = re.search(r'nodes=(\S+?),(\S+)', head)
    nodes = [m.group(1), m.group(2)] if m else []

    # remount walls: the mounts after the last chk line
    chk_i = max([i for i, l in enumerate(lines) if 'chk_mxfs' in l[2]] or [-1])
    remounts = [l for l in lines[chk_i + 1:] if l[1] == 'OK' and l[2].startswith('mount ')]
    order = [l[2].split()[1] for l in remounts]
    prev = iso_s(lines[chk_i][0]) if chk_i >= 0 else None
    for l in remounts:
        print('  remount %s: %d s (to %s)' % (l[2].split()[1], iso_s(l[0]) - prev, l[0]))
        prev = iso_s(l[0])
    for n in nodes:
        if n not in order:
            print('  remount %s: NOT COMPLETED in the lap' % n)

    for l in lines:
        if 'WORKER_' in l[2] or 'iwr_merge_failed' in l[2]:
            print('  lap: %s %s' % (l[1], l[2][:200]))
        elif l[1] in ('FAIL', 'PASS') and 'chk_mxfs' in l[2]:
            print('  lap: %s %s' % (l[1], l[2][:160]))
        elif l[1] == 'FAIL':
            print('  lap: FAIL %s' % l[2][:200])

    # What the workload's wall is made of (tests/fourkn_merge_2node.sh prints each
    # node's LUN reads, writes and busy time across the workload): the steps each
    # worker finished (a round is nf/2 pairs: chmod its own file, stat the peer's),
    # the I/Os per step, the mean ms per I/O, and the device's busy time as a
    # share of the workload's wall.
    mh = re.search(r'rounds=(\d+) nf=(\d+)', head)
    rounds_n, nf_n = (int(mh.group(1)), int(mh.group(2))) if mh else (20, 64)
    wall_all = None
    worker = {}
    lun = {}
    for l in lines:
        mw = re.match(r'workload wall (\d+) ms; (.*)$', l[2])
        if mw:
            wall_all = int(mw.group(1))
            for part in mw.group(2).split('; '):
                mp = re.match(r'(\S+): rc=\S+ (WORKER_\w+)(.*)$', part)
                if not mp:
                    continue
                wm = re.search(r'wall_ms=(\d+)', mp.group(3))
                at = re.search(r'at=(\d+):(\d+)', mp.group(3))
                if mp.group(2) == 'WORKER_DONE':
                    steps = rounds_n * (nf_n // 2)
                elif at:
                    steps = (int(at.group(1)) - 1) * (nf_n // 2) + int(at.group(2))
                else:
                    steps = 0
                worker[mp.group(1)] = (mp.group(2), steps, int(wm.group(1)) if wm else 0)
        ml = re.match(r'(\S+) LUN during the workload: (.*)$', l[2])
        if ml:
            lun[ml.group(1)] = {k: int(v) for k, v in re.findall(r'(\w+)=(-?\d+)', ml.group(2))}
    busy_sum = 0
    for n in nodes:
        if n not in worker:
            continue
        word, steps, wms = worker[n]
        st = lun.get(n)
        if not st or not steps or not wms:
            print('  workload %s: %s steps=%d of %d wall_ms=%d LUN stat %s'
                  % (n, word, steps, rounds_n * (nf_n // 2), wms, 'unread' if not st else st))
            continue
        ios = st.get('reads', 0) + st.get('writes', 0)
        io_ms = st.get('read_ms', 0) + st.get('write_ms', 0)
        busy_sum += st.get('io_ticks_ms', 0)
        print('  workload %s: %s steps=%d of %d wall_ms=%d ms_per_step=%.1f | LUN reads=%d writes=%d ios_per_step=%.2f '
              'ms_per_io=%.2f busy_ms=%d busy_share=%.2f'
              % (n, word, steps, rounds_n * (nf_n // 2), wms, wms / steps, st.get('reads', 0), st.get('writes', 0),
                 ios / steps, (io_ms / ios) if ios else 0.0, st.get('io_ticks_ms', 0),
                 st.get('io_ticks_ms', 0) / wms))
    if wall_all and busy_sum:
        print('  workload both nodes: wall_ms=%d, the two LUN busy times together %d ms = %.2f of the wall'
              % (wall_all, busy_sum, busy_sum / wall_all))

    kms = {}
    for n in nodes:
        k = read_kmsg(os.path.join(d, 'kmsg_%s.txt' % n))
        kms[n] = k
        if k is None:
            print('  %s: NO KERNEL LOG' % n)
            continue
        print('  %s purges: %s' % (n, '; '.join(
            'flags=%s threads=%s started=%s from=%s ms=%d purged=%d retained=%d' % (
                p['flags'], p['threads'], p['started'], p['width_from'], p['ms'], p['purged'],
                p['retained'])
            for p in purges(k)) or 'none'))
        # each mount's span and its phase lines, in order
        start = None
        for t, msg in k:
            if SPAN_START in msg:
                start = t
                print('  %s mount at %.2f' % (n, t))
            elif SPAN_END in msg and start is not None:
                print('  %s   span %.2f s (%.2f -> %.2f)' % (n, t - start, start, t))
                start = None
            elif start is not None or 'P226-SETTLE' in msg or 'P-PATH-AVOID' in msg:
                pm = PHASE_RE.search(msg)
                if pm:
                    print('  %s   %.2f %s' % (n, t, pm.group(1).strip()[:150]))
        if start is not None:
            print('  %s   span OPEN at the log end (%.2f s after %.2f)' % (n, k[-1][0] - start, start))
        counts = ['%s=%d' % (s, sum(1 for _, msg in k if s in msg)) for s in SAFETY_SIGS]
        print('  %s safety: %s' % (n, ' '.join(counts)))
        gaps = [int(g.group(2)) for g in (GAP_RE.search(msg) for _, msg in k) if g]
        ages = [int(a.group(1)) for a in (AGE_RE.search(msg) for _, msg in k) if a]
        print('  %s liveness: lease gap summaries n=%d max_gap_ms=%s; beat age_since_last_ok_ms max=%s'
              % (n, len(gaps), max(gaps) if gaps else 'ABSENT', max(ages) if ages else 'ABSENT'))
        hb = [int(HB_RE.search(msg).group(2)) for t, msg in k if HB_RE.search(msg)]
        print('  %s beats (whole log): n=%d%s' % (n, len(hb), (' p50=%d p95=%d max=%d ms' % (
            statistics.median(hb), pct(hb, 95), max(hb))) if hb else ' (P-HB-SLOW absent)'))
        bad = [(t, msg) for t, msg in k if BAD_RE.search(msg)]
        for t, msg in bad[:8]:
            print('  %s BAD %.3f %s' % (n, t, msg[:180]))
        if len(bad) > 8:
            print('  %s BAD ... %d lines in all' % (n, len(bad)))

    # the peer: the first node to remount; its window opens after its own
    # second mount's last purge
    if order and kms.get(order[0]):
        peer = order[0]
        k = kms[peer]
        ps = purges(k)
        if len(ps) >= 2:
            t0 = ps[-1]['t_end']
            win = [(t, int(HB_RE.search(msg).group(2))) for t, msg in k
                   if t > t0 and HB_RE.search(msg)]
            span = (k[-1][0] - t0) if k else 0
            if win:
                vals = [v for _, v in win]
                print('  PEER %s beats while the other node remounts (%.1f s after its own last purge): '
                      'n=%d p50=%d p95=%d max=%d ms' % (peer, span, len(vals), statistics.median(vals),
                                                        pct(vals, 95), max(vals)))
            else:
                print('  PEER %s beats while the other node remounts: ABSENT (no P-HB-SLOW after %.3f; '
                      'hb_slow_log_ms=0 not in force or the log ended)' % (peer, t0))
        else:
            print('  PEER %s: fewer than two purges in its log; window not placed' % peer)

    # the peer over the second node's own KEEP_EX purge.  The two kernel clocks
    # are joined through lap.txt: each node's last 'OK mount' wall second is
    # paired with its last 'Ending clean mount' kmsg time, so the window is
    # placed to within the 1 s stamp plus the ssh return (about 2 s), and it is
    # reported with that tolerance named.
    if len(order) == 2 and kms.get(order[0]) and kms.get(order[1]):
        peer, other = order
        walls = {l[2].split()[1]: iso_s(l[0]) for l in remounts}
        ends = {}
        for n in (peer, other):
            e = [t for t, msg in kms[n] if SPAN_END in msg]
            ends[n] = e[-1] if e else None
        keep = [p for p in purges(kms[other]) if p['flags'] == '0x1']
        if ends[peer] is not None and ends[other] is not None and keep:
            p = keep[-1]
            # other's clock -> wall -> peer's clock
            to_wall = walls[other] - ends[other]
            from_wall = ends[peer] - walls[peer]
            w1 = p['t_end'] + to_wall + from_wall
            w0 = w1 - p['ms'] / 1000.0
            vals = [int(HB_RE.search(msg).group(2)) for t, msg in kms[peer]
                    if w0 - 2 <= t <= w1 + 2 and HB_RE.search(msg)]
            if vals:
                print('  PEER %s beats over %s\'s KEEP_EX purge (%.1f s, +/-2 s): n=%d p50=%d max=%d ms'
                      % (peer, other, p['ms'] / 1000.0, len(vals), statistics.median(vals), max(vals)))
            else:
                print('  PEER %s beats over %s\'s KEEP_EX purge: ABSENT' % (peer, other))


def main(argv):
    if len(argv) < 2:
        print(__doc__)
        return 2
    for d in argv[1:]:
        grade(d.rstrip('/'))
    return 0


if __name__ == '__main__':
    sys.exit(main(sys.argv))
