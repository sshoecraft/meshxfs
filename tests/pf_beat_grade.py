#!/usr/bin/env python3
"""pf_beat_grade.py <board_dir>... -- per-host evidence for the beat/path clauses of a
path_fabric row, for D-BEAT-WAITS-ON-CTX-LOCK-ACROSS-DEAD-PATH-LIVE-NODE-SHUTS-DOWN reads
(lapq_pvb14/pvb15, lapq_bwk2b).

Every count is TAG-ANCHORED: a line counts for tag T only when the token right after
'mxfs: ' (or 'mxfs (dm-N): ') is T.  A substring count is wrong here: P-HB-MONSLOW's
prose names '(P-HB-MON-STUCK)', so a grep for MON-STUCK counts every slow monitor pass as
a stuck monitor (pvb14's grade, 2026-11-17).

Per board it prints the phase lines of row.log (DOWN/UP, STALL, FAIL) and, per host:
  trig      P-PATH-UNANSWERED with issue=moved (the pass-over of a cached path)
  spared    P-PATH-UNANSWERED-MOVED-SPARED, with the kept path and state
  ctxlong   P-DL-CTXLOCK-LONG with held_ms >= 2000 (a non-beat holder across I/O)
  lw_c      P-HB-SLOW without beat_thread=1, lockwait_ms >= 1000 (the one-thread beat
            waiting on the context lock)
  lw_f      P-HB-SLOW beat_thread=1, lockwait_ms >= 1000 (OWN-LOCK: a FIX FAIL)
  susp / closed / p131 / withdraw   lease suspensions, closures, self-fences, withdrawals
  monstuck / monres / monover       P-HB-MON-STUCK, P-HB-MON-RESUMED, P-HB-MONPASS-OVER
                                    renewed_past_bound=1
  hold      P-MPATH-MOVE-HOLD (forced timing)
  beatthr   P-HB-BEAT-THREAD (the split ran on this host)
  wedge     another record's shutdown signature (P975-*/P-NOINO-*WEDGE*/P-INODE-WEDGE,
            'Metadata I/O Error' at xfs_mxfs_evict.c)
  faults    BUG:/Oops/general protection/blocked for more than
  arm1 / arm0  tagged lines in the window carrying beat_thread=1 / beat_thread=0 (which
            arm the row actually ran)
and, with -v, the timestamped lines behind trig, spared, closed, lw_c, lw_f, monstuck.

THE WINDOW.  kmsg_<host>_fromnode.gz is the node's whole ring since boot, so it holds
EARLIER rows too when the prep did not reboot the node (lapq_bwk2b: a control row counted
the previous fix row's P-HB-BEAT-THREAD).  Every count above is therefore taken only
inside this row's phases: from 10 s before the first 'network X DOWN' in row.log to 150 s
after the last one (the 60 s hold, reinstatement and settling).  The node's uptime is
mapped to wall time from its own lines that carry the wall clock (realns=/realms=), the
median of their offsets.  A host with no such line is reported UNWINDOWED and counted
whole-ring, marked so.
"""
import datetime
import statistics
import gzip
import os
import re
import sys

TAG = re.compile(r'\] mxfs(?: \([^)]*\))?: (?:disklock: )?(\S+)')
TS = re.compile(r'^\[\s*([0-9]+\.[0-9]+)\]')


def lines_of(path):
    opener = gzip.open if path.endswith('.gz') else open
    with opener(path, 'rt', errors='replace') as f:
        for line in f:
            yield line.rstrip('\n')


def num(field, line):
    m = re.search(r'\b' + field + r'=(-?[0-9]+)', line)
    return int(m.group(1)) if m else None


def boot_offset(path):
    """median of (wall seconds - uptime) over lines carrying realns= or realms="""
    offs = []
    for line in lines_of(path):
        t = TS.match(line)
        if not t:
            continue
        m = re.search(r'\brealns=([0-9]{16,})', line)
        if m:
            offs.append(int(m.group(1)) / 1e9 - float(t.group(1)))
            continue
        m = re.search(r'\brealms=([0-9]{12,})', line)
        if m:
            offs.append(int(m.group(1)) / 1e3 - float(t.group(1)))
    return statistics.median(offs) if offs else None


def row_window(board):
    """(start, end) wall seconds of the row's phases, or None"""
    downs = [t for _, t in row_downs(board)]
    if not downs:
        return None
    return min(downs) - 10, max(downs) + 150


def spare_route(board, host, line, off, downs):
    """Which phase a spare fell in and what multipath said of the path it kept, from
    the row's own mid-phase path-state file: ' phase=F3a kept sdb: dm=active ...'.
    A spare must keep the path the phase left standing (dm=active)."""
    t = TS.match(line)
    sd = re.search(r'keeps its cached path \S+ \((sd[a-z]+)\)', line)
    if off is None or not t or not sd or not downs:
        return ' phase=? (no wall clock, no DOWN line or no path named)'
    wall = float(t.group(1)) + off
    before = [(dt, letter) for letter, dt in downs if dt - 10 <= wall]
    if not before:
        return ' phase=none (before the first DOWN)'
    phase = 'F3' + max(before)[1]
    state = '?'
    sp = os.path.join(board, 'state_%s_%s_mid.txt' % (host, phase))
    if os.path.exists(sp):
        for sl in lines_of(sp):
            if re.search(r'\bsd=%s\b' % sd.group(1), sl):
                state = ' '.join(w for w in sl.split() if w.startswith(('dm=', 'chk=', 'dev=', 'nic=')))
    since = wall - max(before)[0]
    return ' phase=%s +%.1fs after its DOWN, kept %s at mid-phase: %s' % (phase, since, sd.group(1), state)


def row_downs(board):
    """[(letter, wall seconds)] of the row's 'network X DOWN' lines"""
    rl = os.path.join(board, 'row.log')
    if not os.path.exists(rl):
        return []
    m = re.search(r'(20[0-9]{6})T([0-9]{6})Z', os.path.basename(board.rstrip('/')))
    if m:
        day = datetime.datetime.strptime(m.group(1), '%Y%m%d').replace(
            tzinfo=datetime.timezone.utc)
        start_hms = m.group(2)
    else:
        # boards named by run id alone (board_pvb15bs1_path_fabric): row.log's
        # last write ends the row, so the row started on that UTC day or, when
        # it crossed midnight, the day before; a DOWN time later than the last
        # write's time of day belongs to the day before
        end = datetime.datetime.fromtimestamp(os.path.getmtime(rl), datetime.timezone.utc)
        day = end.replace(hour=0, minute=0, second=0, microsecond=0)
        end_hms = end.strftime('%H%M%S')
    downs = []
    for line in lines_of(rl):
        d = re.search(r'network ([ab]) DOWN on all .* at ([0-9]{2}):([0-9]{2}):([0-9]{2})', line)
        if not d:
            continue
        hh, mm, ss = (int(x) for x in d.groups()[1:])
        t = day + datetime.timedelta(hours=hh, minutes=mm, seconds=ss)
        if m:
            if '%02d%02d%02d' % (hh, mm, ss) < start_hms:
                t += datetime.timedelta(days=1)   # the row crossed midnight
        elif '%02d%02d%02d' % (hh, mm, ss) > end_hms:
            t -= datetime.timedelta(days=1)       # the row crossed midnight
        downs.append((d.group(1), t.timestamp()))
    return downs


def ring_arm(path):
    """Whole ring, after the module's last load: P-HB-BEAT-THREAD lines (they print at
    the heartbeat's start, before any row window) and -REFUSED/-FAILED ones."""
    bt = bad = 0
    for line in lines_of(path):
        m = TAG.search(line)
        if not m:
            continue
        if m.group(1) == 'P-HOSTID-LOAD':
            bt = bad = 0
        elif m.group(1) == 'P-HB-BEAT-THREAD':
            bt += 1
        elif m.group(1) in ('P-HB-BEAT-THREAD-REFUSED', 'P-HB-BEAT-THREAD-FAILED'):
            bad += 1
    return bt, bad


def grade_host(path, verbose, win=None, board=None, host=None):
    c = dict(trig=0, spared=0, ctxlong=0, lw_c=0, lw_f=0, susp=0, closed=0, p131=0,
             withdraw=0, monstuck=0, monres=0, monover=0, hold=0, beatthr=0, wedge=0,
             faults=0, arm1=0, arm0=0)
    shown = []
    lo = hi = None
    off = None
    downs = row_downs(board) if board else []
    if win is not None:
        off = boot_offset(path)
        if off is not None:
            lo, hi = win[0] - off, win[1] - off
    for line in lines_of(path):
        if lo is not None:
            t = TS.match(line)
            if not t or not (lo <= float(t.group(1)) <= hi):
                continue
        if re.search(r'BUG:|Oops|general protection|blocked for more than', line):
            c['faults'] += 1
        if 'Metadata I/O Error' in line and 'xfs_mxfs_evict.c' in line:
            c['wedge'] += 1
        m = TAG.search(line)
        if not m:
            continue
        t = m.group(1)
        if 'beat_thread=1' in line:
            c['arm1'] += 1
        elif 'beat_thread=0' in line:
            c['arm0'] += 1
        keep = None
        if t == 'P-PATH-UNANSWERED' and 'issue=moved' in line:
            c['trig'] += 1; keep = 'trig'
        elif t == 'P-PATH-UNANSWERED-MOVED-SPARED':
            c['spared'] += 1; keep = 'spared'
        elif t == 'P-DL-CTXLOCK-LONG' and (num('held_ms', line) or 0) >= 2000:
            c['ctxlong'] += 1; keep = 'ctxlong'
        elif t == 'P-HB-SLOW' and (num('lockwait_ms', line) or 0) >= 1000:
            if 'beat_thread=1' in line:
                c['lw_f'] += 1; keep = 'lw_f'
            else:
                c['lw_c'] += 1; keep = 'lw_c'
        elif t == 'P290-AUTH-SUSPENDED':
            c['susp'] += 1
        elif t == 'P290-AUTH-CLOSED':
            c['closed'] += 1; keep = 'closed'
        elif t.startswith('P131-SELF-FENCE'):
            c['p131'] += 1
        elif t == 'P-WITHDRAW':
            c['withdraw'] += 1
        elif t == 'P-HB-MON-STUCK':
            c['monstuck'] += 1; keep = 'monstuck'
        elif t == 'P-HB-MON-RESUMED':
            c['monres'] += 1
        elif t == 'P-HB-MONPASS-OVER' and 'renewed_past_bound=1' in line:
            c['monover'] += 1; keep = 'monover'
        elif t == 'P-MPATH-MOVE-HOLD':
            c['hold'] += 1
        elif t == 'P-HB-BEAT-THREAD':
            c['beatthr'] += 1
        elif (t.startswith('P975-') and 'WEDGE' in t) or t in ('P-NOINO-RELFENCE-WEDGE',
                                                               'P-NOINO-DRAIN-STUCK',
                                                               'P-INODE-WEDGE'):
            c['wedge'] += 1; keep = 'wedge'
        if verbose and keep:
            shown.append('      %-8s %s' % (keep, line[:300]))
            if keep == 'spared' and board:
                shown.append('               SPARE ROUTE' + spare_route(board, host, line, off, downs))
    return c, shown, lo is not None


def main():
    args = sys.argv[1:]
    verbose = False
    if args and args[0] == '-v':
        verbose = True
        args = args[1:]
    if not args:
        print(__doc__)
        return 2
    for board in args:
        print('BOARD %s' % board)
        rl = os.path.join(board, 'row.log')
        if os.path.exists(rl):
            for line in lines_of(rl):
                if re.search(r'INFO F3[ab]: network|STALL max|^\s*FAIL', line):
                    print('  row: ' + line.strip()[:220])
        else:
            print('  row: no row.log')
        win = row_window(board)
        if win:
            print('  window %s .. %s UTC' % tuple(
                datetime.datetime.fromtimestamp(x, datetime.timezone.utc).strftime('%H:%M:%S')
                for x in win))
        else:
            print('  window: none (no row.log or no DOWN line in it)')
        hosts = sorted(f for f in os.listdir(board)
                       if f.startswith('kmsg_') and f.endswith('_fromnode.gz'))
        if not hosts:
            print('  no kmsg_*_fromnode.gz: kernel logs not kept')
        for f in hosts:
            h = f[len('kmsg_'):-len('_fromnode.gz')]
            c, shown, windowed = grade_host(os.path.join(board, f), verbose, win, board, h)
            bt, bad = ring_arm(os.path.join(board, f))
            print('  %s %s' % (h, '' if windowed else 'UNWINDOWED(whole ring) ') +
                  ' '.join('%s=%d' % kv for kv in c.items()) +
                  ' | since the last module load: beat_thread_lines=%d refused_or_failed=%d' % (bt, bad))
            for s in shown:
                print(s)
    return 0


if __name__ == '__main__':
    sys.exit(main())
