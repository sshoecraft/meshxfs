#!/usr/bin/env python3
"""stall_op_census.py -- what each slow soak operation of a noino_reclaim lap spent its time on, across many laps.

    tests/stall_op_census.py <lapq-label | evidence-dir> ... [--all-slowest] [--min S] [-v]

A lapq label (yld2, wrm4, ...) expands to every evidence= directory its /mxfs/evidence/lapq_<label>.log names.
For every STALL line (and, with --all-slowest, every SLOWEST line) of soak_A.txt / soak_B.txt at or above --min
seconds, the op's own node's kmsg is cut to the op's wall window (the same monotonic->wall placement as
tests/stall_window.py) and the op's task is found from its syscall number.  Per op it prints:

    dirPR/dirEX   the task's slow directory acquisitions by mode (P34-ACQ-SLOW isdir=1): count and summed ms
    lost          the task's directory grants taken by a peer's demand inside the op (P138-BAST gpid=task),
                  with each grant's age when it went (gage_ms): a grant lost before the syscall used it
    estale        -ESTALE returned to the VFS by the task (P-ESTALE-OUT), i.e. whole-op retries
    setdead       the rename set acquire refused a dead member (P-RENAME-SETLOCK-DEAD)
    agwait        the task's blocking AG waits (P1-AGWAIT) and pre-acquire hand-offs (P271-AGWAIT-PREACQ)
    hold          pre-grant holds fired on this node inside the op, and the task's lost relocks (ms)
    peer_dir      the peer's releases of the op's directory inside the op: count, summed release ms (P138-BAST
                  dur_us), longest tenure (gage_ms)

and a total line per term.  Every count is scoped to the op's window on its own node; nothing outside it.
"""
import argparse
import collections
import datetime
import os
import re
import sys

EVROOT = '/mxfs/evidence'
REC = re.compile(r'^\d+,\d+,(\d+),[^;]*;(.*)$')
OPLINE = re.compile(r'^(STALL|SLOWEST) (INTEG_SOAK_\w+) (.*?) took ([\d.]+) s.*?start_utc=(\S+)')
SYSCLASS = {
    'rename': {82, 264, 316},
    'create': {2, 85, 257, 1, 74, 75},
    'unlink': {87, 263},
    'counter': {72, 0, 1, 17, 18},
}


def node_offset_ms(lines):
    for line in lines:
        m = REC.match(line)
        if not m:
            continue
        mono_ms = int(m.group(1)) / 1000.0
        r = re.search(r'realms=(\d+)', m.group(2))
        if r:
            return int(r.group(1)) - mono_ms
        r = re.search(r'realns=(\d+)', m.group(2))
        if r:
            return int(r.group(1)) / 1e6 - mono_ms
    return None


def wall_ms(utc):
    st = utc.rstrip('Z')
    return datetime.datetime.fromisoformat(st).replace(tzinfo=datetime.timezone.utc).timestamp() * 1000.0


def op_class(desc, cls):
    if cls == 'INTEG_SOAK_COUNTER':
        return 'counter'
    for k in ('rename', 'unlink', 'create'):
        if desc.startswith(k):
            return k
    return 'create'


def expand(arg):
    if os.path.isdir(arg):
        return [arg]
    log = os.path.join(EVROOT, 'lapq_%s.log' % arg)
    if not os.path.exists(log):
        sys.exit('no evidence dir and no %s' % log)
    out = []
    for line in open(log, errors='replace'):
        if not line.startswith('QUEUE lap=') or ' rc=' not in line:
            continue
        m = re.search(r'evidence=(\S+)', line)
        lap = re.match(r'QUEUE lap=(\d+)', line).group(1)
        if not m:
            # a long RESULT pushes evidence= past the cut: the lap's console names the directory
            con = os.path.join(EVROOT, 'lapq_%s_%s.console' % (arg, lap))
            hit = None
            if os.path.exists(con):
                for cl in open(con, errors='replace'):
                    c = re.search(r'(/mxfs/evidence/noino_reclaim/\d{8}T\d{6}Z_[\w-]+?_test\d+-test\d+)', cl)
                    if c:
                        hit = c.group(1)
                        break
            if not hit:
                continue
            m = re.match(r'(.*)', hit)
        ev = m.group(1)
        if not os.path.isdir(ev):
            # the queue log cuts its RESULT field, so the path may end early: take the one directory it starts
            d, base = os.path.split(ev)
            hits = [os.path.join(d, x) for x in os.listdir(d) if x.startswith(base)] if os.path.isdir(d) else []
            ev = hits[0] if len(hits) == 1 else None
        if ev and ev not in [o[1] for o in out]:
            out.append(('%s:%s' % (arg, lap), ev))
    return out


class Node:
    def __init__(self, path):
        self.recs = []
        if not os.path.exists(path):
            self.off = None
            return
        lines = open(path, errors='replace').read().splitlines()
        self.off = node_offset_ms(lines)
        if self.off is None:
            return
        for line in lines:
            m = REC.match(line)
            if m:
                self.recs.append((int(m.group(1)) / 1000.0 + self.off, m.group(2)))

    def window(self, w0, w1):
        return [(t, msg) for t, msg in self.recs if w0 <= t <= w1]


def kv(msg, key):
    m = re.search(r'\b%s=(-?\d+)' % key, msg)
    return int(m.group(1)) if m else None


def census(win, peerwin, ocls):
    # the op's task: the python3 pid whose syscalls match the op class; else the pid seen most
    pids = collections.Counter()
    syspid = collections.Counter()
    for _, msg in win:
        if 'comm=python3' not in msg:
            continue
        p = kv(msg, 'pid')
        if p is None:
            continue
        pids[p] += 1
        s = kv(msg, 'sys')
        if s is not None and s in SYSCLASS[ocls]:
            syspid[p] += 1
    task = syspid.most_common(1)[0][0] if syspid else (pids.most_common(1)[0][0] if pids else None)
    r = collections.OrderedDict()
    r['task'] = task
    dirs = collections.Counter()
    acq = {3: [0, 0], 5: [0, 0]}
    lost = []
    estale = setdead = agwait = handoff = fired = relock_lost_ms = relock_lost = relockdead = 0
    timeline = []
    lost_at = []      # (t, ino) of each grant of the task's taken by a peer inside the op
    reacq = 0         # losses followed by a slow re-acquisition of the same directory by the same task
    # the task's pre-acquire hand-off windows: from its P271-AGWAIT-PREACQ (comm only; the next P1-AGWAIT of
    # the task names it) to the end of its relock (P-PREACQ-HOLD-RELOCK pid=task, or a dead member)
    hwin = []
    hstart = None
    pending_preacq = False
    for t, msg in win:
        if msg.startswith('mxfs: P271-AGWAIT-PREACQ') and 'comm=python3' in msg:
            pending_preacq = True
        elif msg.startswith('mxfs: P1-AGWAIT') and kv(msg, 'pid') == task and pending_preacq:
            hstart = t
            pending_preacq = False
        elif hstart is not None and ((msg.startswith('mxfs: P-PREACQ-HOLD-RELOCK') and kv(msg, 'pid') == task)
                                     or msg.startswith('mxfs: P-PREACQ-RELOCK-DEAD')):
            hwin.append((hstart, t))
            hstart = None
    if hstart is not None:
        hwin.append((hstart, win[-1][0] if win else hstart))
    for t, msg in win:
        if msg.startswith('mxfs: P34-ACQ-SLOW') and 'isdir=1' in msg and kv(msg, 'pid') == task:
            mode = kv(msg, 'req_mode')
            if mode in acq:
                acq[mode][0] += 1
                acq[mode][1] += kv(msg, 'dur_ms') or 0
            ino = kv(msg, 'ino')
            dirs[ino] += 1
            # the acquisition began dur_ms before this line: count a loss it re-acquires after
            began = t - (kv(msg, 'dur_ms') or 0)
            for lt, lino in list(lost_at):
                if lino == ino and lt <= began + 1:
                    reacq += 1
                    lost_at.remove((lt, lino))
            timeline.append((t, 'acq %s %s %dms' % (ino, {3: 'PR', 5: 'EX'}.get(mode, mode),
                                                    kv(msg, 'dur_ms') or 0)))
        elif msg.startswith('mxfs: P138-BAST') and ' dir=1' in msg and kv(msg, 'gpid') == task:
            lost.append(kv(msg, 'gage_ms') or 0)
            dirs[kv(msg, 'ino')] += 1
            lost_at.append((t, kv(msg, 'ino')))
            timeline.append((t, 'lost %s age %dms rel %dms' % (kv(msg, 'ino'), kv(msg, 'gage_ms') or 0,
                                                               (kv(msg, 'dur_us') or 0) // 1000)))
        elif msg.startswith('mxfs: P-ESTALE-OUT') and kv(msg, 'pid') == task:
            estale += 1
            timeline.append((t, 'ESTALE to the VFS (whole-op retry)'))
        elif msg.startswith('mxfs: P-RENAME-SETLOCK-DEAD') and kv(msg, 'pid') == task:
            setdead += 1
            timeline.append((t, 'rename set acquire met a dead member'))
        elif msg.startswith('mxfs: P1-AGWAIT') and kv(msg, 'pid') == task:
            agwait += 1
            timeline.append((t, 'AG %s wait' % kv(msg, 'ag')))
        elif msg.startswith('mxfs: P271-AGWAIT-PREACQ') and 'comm=python3' in msg:
            handoff += 1
        elif msg.startswith('mxfs: P-PREACQ-HOLD-FIRED'):
            fired += 1
            timeline.append((t, 'pre-grant hold fired ag %s' % kv(msg, 'ag')))
        elif msg.startswith('mxfs: P-PREACQ-HOLD-RELOCK') and 'outcome=lost' in msg and kv(msg, 'pid') == task:
            relock_lost += 1
            relock_lost_ms += kv(msg, 'relock_ms') or 0
            timeline.append((t, 'relock lost %dms' % (kv(msg, 'relock_ms') or 0)))
        elif msg.startswith('mxfs: P-PREACQ-RELOCK-DEAD'):
            relockdead += 1
            timeline.append((t, 'relock met a dead member'))
    hot = dirs.most_common(1)[0][0] if dirs else None
    prel = []
    pten = []
    for _, msg in peerwin:
        if msg.startswith('mxfs: P138-BAST') and ' dir=1' in msg and (hot is None or kv(msg, 'ino') == hot):
            prel.append((kv(msg, 'dur_us') or 0) / 1000.0)
            pten.append(kv(msg, 'gage_ms') or 0)
    r['dirPR'] = '%d/%dms' % tuple(acq[3])
    r['dirEX'] = '%d/%dms' % tuple(acq[5])
    loss_times = [tt for tt, s in timeline if s.startswith('lost ')]
    in_h = sum(1 for lt in loss_times if any(h0 <= lt <= h1 for h0, h1 in hwin))
    r['lost'] = '%d%s' % (len(lost), ('[' + ','.join(str(x) for x in lost) + ']') if lost else '')
    r['lost_in_handoff'] = in_h
    r['reacq'] = reacq
    r['estale'] = estale
    r['setdead'] = setdead
    r['agwait'] = '%d/h%d' % (agwait, handoff)
    r['hold'] = 'f%d/l%d:%dms/dead%d' % (fired, relock_lost, relock_lost_ms, relockdead)
    r['peer_dir'] = '%d/%dms/max_ten%dms' % (len(prel), sum(prel), max(pten) if pten else 0)
    r['_acq'] = acq
    r['_lost'] = lost
    r['_reacq'] = reacq
    r['_in_h'] = in_h
    r['_hwin'] = hwin
    r['_timeline'] = timeline
    r['_peer'] = [(t, msg) for t, msg in peerwin
                  if msg.startswith('mxfs: P138-BAST') and ' dir=1' in msg and (hot is None or kv(msg, 'ino') == hot)]
    r['_estale'] = estale
    r['_prel'] = prel
    r['_fired'] = fired
    r['_relock'] = relock_lost_ms
    return r


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument('src', nargs='+')
    ap.add_argument('--all-slowest', action='store_true', help='also every SLOWEST line, not only STALL')
    ap.add_argument('--min', type=float, default=0.0, help='only ops at or above this many seconds')
    ap.add_argument('-v', action='store_true')
    a = ap.parse_args()
    laps = []
    for s in a.src:
        e = expand(s)
        if not e:
            print('%s: no evidence directory found' % s)
            continue
        laps.extend(e if isinstance(e[0], tuple) else [(os.path.basename(e[0]), e[0])])
    tot = collections.Counter()
    n = 0
    for name, ev in laps:
        nodes = {x: None for x in 'AB'}
        seen = set()
        for side in 'AB':
            path = os.path.join(ev, 'soak_%s.txt' % side)
            if not os.path.exists(path):
                continue
            for line in open(path, errors='replace'):
                m = OPLINE.match(line)
                if not m:
                    continue
                kind, cls, desc, secs, utc = m.group(1), m.group(2), m.group(3), float(m.group(4)), m.group(5)
                if kind == 'SLOWEST' and not a.all_slowest:
                    continue
                if secs < a.min or (side, utc, cls) in seen:
                    continue
                seen.add((side, utc, cls))
                for x in 'AB':
                    if nodes[x] is None:
                        nodes[x] = Node(os.path.join(ev, 'kmsg_%s.txt' % x))
                own, peer = nodes[side], nodes['B' if side == 'A' else 'A']
                if own.off is None:
                    print('%s %s %s: no placeable kmsg' % (name, side, desc[:40]))
                    continue
                w0 = wall_ms(utc)
                w1 = w0 + secs * 1000.0
                r = census(own.window(w0, w1), peer.window(w0, w1) if peer.off is not None else [],
                           op_class(desc, cls))
                n += 1
                short = re.sub(r'/mnt/shared/\S*/', '', desc)
                print('%-9s %s %-6.1f %-22s %s' % (name, side, secs, short[:22],
                      ' '.join('%s=%s' % (k, v) for k, v in r.items() if not k.startswith('_'))))
                tot['secs'] += secs
                tot['pr_n'] += r['_acq'][3][0]
                tot['pr_ms'] += r['_acq'][3][1]
                tot['ex_n'] += r['_acq'][5][0]
                tot['ex_ms'] += r['_acq'][5][1]
                if a.v:
                    ev_all = [(t, 'own  ' + s) for t, s in r['_timeline']] + \
                             [(t, 'peer released dir %s after holding %sms (release %dms)'
                               % (kv(m2, 'ino'), kv(m2, 'gage_ms'), (kv(m2, 'dur_us') or 0) // 1000))
                              for t, m2 in r['_peer']]
                    for t, s in sorted(ev_all):
                        print('      %7.3f %s' % ((t - w0) / 1000.0, s))
                tot['lost'] += len(r['_lost'])
                tot['lost_in_h'] += r['_in_h']
                tot['handoffs'] += len(r['_hwin'])
                tot['handoff_ms'] += sum(h1 - h0 for h0, h1 in r['_hwin'])
                tot['reacq'] += r['_reacq']
                tot['ops_with_reacq'] += 1 if r['_reacq'] else 0
                tot['ops_with_lost'] += 1 if r['_lost'] else 0
                tot['estale'] += r['_estale']
                tot['ops_with_estale'] += 1 if r['_estale'] else 0
                tot['peer_rel_ms'] += sum(r['_prel'])
                tot['peer_rel_n'] += len(r['_prel'])
                tot['fired'] += r['_fired']
                tot['relock_lost_ms'] += r['_relock']
    if n:
        print('TOTAL ops=%d secs=%.1f dirPR=%d/%dms dirEX=%d/%dms lost=%d (in %d ops; %d inside a pre-acquire '
              'hand-off) reacquired_after_loss=%d (in %d ops) estale=%d (in %d ops) handoffs=%d/%dms '
              'peer_dir_releases=%d/%dms holds_fired=%d relock_lost_ms=%d'
              % (n, tot['secs'], tot['pr_n'], tot['pr_ms'], tot['ex_n'], tot['ex_ms'], tot['lost'],
                 tot['ops_with_lost'], tot['lost_in_h'], tot['reacq'], tot['ops_with_reacq'], tot['estale'],
                 tot['ops_with_estale'], tot['handoffs'], tot['handoff_ms'], tot['peer_rel_n'],
                 tot['peer_rel_ms'], tot['fired'], tot['relock_lost_ms']))
    else:
        print('TOTAL ops=0')
    return 0


if __name__ == '__main__':
    sys.exit(main())
