#!/usr/bin/env python3
"""tests/rvl_ab_scan.py -- per-arm evidence for an rvl* lap queue
(D-ON-32-DISK-CAW-MPATH-CACHE-COHERENCY-S-RENAME), read from the kept artifacts only.

    tests/rvl_ab_scan.py <label>
    e.g. tests/rvl_ab_scan.py rvl1

It walks /mxfs/evidence/lapq_<label>.log in lap order.  A lap whose command sets poison_revoke_local=<v> through
tests/fleet_set_params.sh makes <v> the current arm; a lap that runs ./run.sh ... cache_coherency is graded under
that arm.  For each such lap it reads the lap's console (verdict line, module srcversion, run dir) and the run dir's
kept kernlogs, and prints:

  ROW      the cache_coherency verdict word, its [wall/budget] and the measured=(...) text
  SPAN     per node, the rename_visibility verify span in seconds: the node's PHASE=rv-rename-done to its
           PHASE=rv-verify-done (the test's own kmsg marks, 1 s resolution), both taken after the row's rowmark.
           Printed: rank 1's span, the median and max over the other nodes, the nodes at >= 15 s, and nodes
           with no complete pair (no verify-done = the verify never finished inside the kept ring).
  MECH     summed over nodes, lines inside each node's own [rename-done, verify-done] window:
             xincarn   P-RELOAD-XINCARN-POISON  (a lookup found a dead incarnation: the exposure)
             poison    P566-POISON-N            (a shell was poisoned)
             revoke_ex P47-FILEBLOCK req=5 ... comm=kworker  (a kworker -- the revocation -- asking EX on a file)
             exwin5    P291-EXWIN path=claim mode=5         (any EX claim)
             orph      P15-REL-ABORT ... orph=1
             drain     P566-POISON-DRAINWAIT    and its waited_ms sum
             unretired P34H-POISON-UNRETIRED
           Several of these are ratelimited prints (P47, P291, P15, P34H): a count is a floor, compare arms only.
  KNOBS    from every fleet_set_params outfile the lap commands name: poison_revoke_local=<v> per node (tally)
           and the poison_revoke_local_n sum (> 0 proves the local revocation path ran).
  INTEG    over the row's kernlogs after the rowmark: BUG/Oops/hung/shutdown/corruption patterns.

Raw counts only; the grading against the queue's READ is the caller's.
"""
import datetime
import gzip
import os
import re
import statistics
import sys

EV = '/mxfs/evidence'
TS = re.compile(r'^\[(\w{3} \w{3} +\d+ \d\d:\d\d:\d\d \d{4})\]')
INTEG = {
    'BUG:': re.compile(r'BUG:'),
    'Oops': re.compile(r'Oops'),
    'blocked': re.compile(r'blocked for more than'),
    'internal_error': re.compile(r'Internal error'),
    'gpf': re.compile(r'general protection'),
    'soft_lockup': re.compile(r'soft lockup'),
    'shutdown': re.compile(r'Shutting down filesystem|forced shutdown|xfs_do_force_shutdown'),
    'metadata_corruption': re.compile(r'Metadata corruption|Corruption (detected|of in-memory)'),
    'corrupt': re.compile(r'corrupt'),
}
MECH = [
    ('xincarn', re.compile(r'P-RELOAD-XINCARN-POISON ')),
    ('poison', re.compile(r'P566-POISON-N ')),
    # a poisoned shell with no dentry and no page cache gets no revocation (poison_revoke_idle_skip): no cluster EX,
    # no reference to wait out.  revq = poison - idle_norevoke is the count of poisonings that queued a revocation,
    # the exposure the switch acts on (rvl1's back-to-back rows had 123/123 idle, revq 0: no exposure at all)
    ('idle_norevoke', re.compile(r'P-POISON-IDLE-NOREVOKE ')),
    ('revoke_ex', re.compile(r'P47-FILEBLOCK .*req=5 .*comm=kworker')),
    ('exwin5', re.compile(r'P291-EXWIN .*path=claim mode=5 ')),
    ('orph', re.compile(r'P15-REL-ABORT .*orph=1 ')),
    ('drain', re.compile(r'P566-POISON-DRAINWAIT ')),
    ('unretired', re.compile(r'P34H-POISON-UNRETIRED')),
]


def ts(ln):
    m = TS.match(ln)
    if not m:
        return None
    try:
        return datetime.datetime.strptime(m.group(1).replace('  ', ' '), '%a %b %d %H:%M:%S %Y')
    except ValueError:
        return None


def kernlogs(d):
    try:
        names = sorted(n for n in os.listdir(d) if n.startswith('kernlog_') and n.endswith('.gz'))
    except OSError:
        return []
    return [os.path.join(d, n) for n in names]


def lines(path):
    try:
        with gzip.open(path, 'rt', errors='replace') as f:
            return f.read().splitlines()
    except OSError:
        return []


def row_segment(ls, rid):
    """Lines from the last rowmark of rid that precedes the row's last PHASE=cv-write-done."""
    start = None
    for i, ln in enumerate(ls):
        if 'mxfs-CCph rank=' in ln and 'PHASE=cv-write-done' in ln:
            start = i
    if start is None:
        return None
    for i in range(start, -1, -1):
        if 'mxfs-rowmark ' + rid in ls[i]:
            return ls[i:]
    return None


def scan_row(d, rid):
    spans = {}
    incomplete = []
    nomark = []
    mech = {k: 0 for k, _ in MECH}
    drain_ms = 0
    integ = {k: 0 for k in INTEG}
    integ_ex = []
    for p in kernlogs(d):
        node = os.path.basename(p)[len('kernlog_'):-3]
        seg = row_segment(lines(p), rid)
        if seg is None:
            nomark.append(node)
            continue
        rank = None
        i_ren = i_ver = None
        for i, ln in enumerate(seg):
            m = re.search(r'mxfs-CCph rank=(\d+) PHASE=(rv-rename-done|rv-verify-done)', ln)
            if m:
                rank = int(m.group(1))
                if m.group(2) == 'rv-rename-done':
                    i_ren = i
                else:
                    i_ver = i
            for k, rx in INTEG.items():
                if rx.search(ln):
                    if k == 'corrupt' and 'corrupt=0' in ln:
                        continue
                    integ[k] += 1
                    if len(integ_ex) < 6:
                        integ_ex.append('%s: %s' % (node, ln[:240]))
        if i_ren is None or i_ver is None or i_ver < i_ren:
            incomplete.append(node)
            continue
        t0, t1 = ts(seg[i_ren]), ts(seg[i_ver])
        if t0 is None or t1 is None:
            incomplete.append(node)
            continue
        spans[node] = (rank, int((t1 - t0).total_seconds()))
        for ln in seg[i_ren:i_ver + 1]:
            for k, rx in MECH:
                if rx.search(ln):
                    mech[k] += 1
            if 'P566-POISON-DRAINWAIT ' in ln:
                m = re.search(r'waited_ms=(\d+)', ln)
                if m:
                    drain_ms += int(m.group(1))
    return spans, incomplete, nomark, mech, drain_ms, integ, integ_ex


def knob_files(cmd):
    return re.findall(r'(\S+\.txt)\s*<', cmd + ' <')


def read_knobs(path):
    if not path.startswith('/'):
        path = os.path.join('/src/mxfs', path)
    try:
        text = open(path, errors='replace').read()
    except OSError:
        return None
    vals = re.findall(r'\bpoison_revoke_local=(\S+)', text)
    tally = {}
    for v in vals:
        tally[v] = tally.get(v, 0) + 1
    nsum = sum(int(v) for v in re.findall(r'\bpoison_revoke_local_n=(\d+)', text))
    return tally, nsum


def main():
    label = sys.argv[1]
    log = os.path.join(EV, 'lapq_%s.log' % label)
    try:
        text = open(log, errors='replace').read().splitlines()
    except OSError:
        print('no log %s' % log)
        return 1
    arm = None
    starts = {}
    for ln in text:
        m = re.match(r'QUEUE lap=(\d+) starting .*cmd=\[(.*)\] \S+$', ln)
        if m:
            starts[int(m.group(1))] = m.group(2)
    since_prep = None
    for lap in sorted(starts):
        cmd = starts[lap]
        # the arm can come from a prep's or a row's MXFS_EXTRA_MODARGS (the switch loaded at prep, so run.sh's
        # prep marker matches the live parameters) as well as from a runtime set step
        m = re.search(r'MXFS_EXTRA_MODARGS="[^"]*\bpoison_revoke_local=(\d)', cmd)
        if m:
            arm = m.group(1)
        if 'prep_cluster' in cmd:
            if not m:
                # a prep that names no value loads the module's own default; the arm's read-back says what it is
                arm = 'default'
            since_prep = 0
            print('== lap %d PREP arm=%s' % (lap, arm))
            continue
        if 'fleet_set_params.sh' in cmd:
            m = re.search(r'poison_revoke_local=(\d)', cmd)
            if m:
                arm = m.group(1)
            for f in knob_files(cmd):
                k = read_knobs(f)
                print('== lap %d KNOBS %s arm=%s %s' % (lap, f, arm,
                      'unreadable' if k is None else
                      'values=%s local_n_sum=%d' % (k[0], k[1])))
            continue
        if './run.sh' not in cmd or 'cache_coherency' not in cmd:
            continue
        con = os.path.join(EV, 'lapq_%s_%d.console' % (label, lap))
        try:
            ctext = open(con, errors='replace').read()
        except OSError:
            print('== lap %d arm=%s: no console' % (lap, arm))
            continue
        srcv = re.findall(r'srcversion (\w+)', ctext)
        dirs = re.findall(r'logs: (/mxfs/evidence/run_cache_coherency_[^\s]+)', ctext)
        rows = re.findall(r'^\s+(PASS|FAIL|FLAKY|SKIP)\s+(cache_coherency)\s+\((.*)\)\s*(\[[^\]]*\])?', ctext, re.M)
        role = '-'
        if since_prep is not None:
            role = 'LEAD-IN' if since_prep == 0 else 'MEASURED-%d' % since_prep
            since_prep += 1
        refused = 'marker stale' in ctext or 'ERROR: cluster is prepped' in ctext
        print('== lap %d arm=%s role=%s srcversion=%s prep=%s%s' % (
              lap, arm, role, ','.join(sorted(set(srcv))) or '?',
              'skipped' if 'skipping prep' in ctext else 'NOT SKIPPED (or no line)',
              ' REFUSED-BY-RUN.SH (marker/prep mismatch: no row ran)' if refused else ''))
        for verdict, row, meas, wall in rows:
            print('  ROW %s %s %s' % (verdict, wall or '', meas[:240]))
        if not dirs:
            print('  no run dir')
            continue
        d = dirs[-1]
        m = re.search(r'_(\d{8}T\d{6}Z-[^/]+)$', d)
        if not m:
            print('  no run id in %s' % d)
            continue
        spans, incomplete, nomark, mech, drain_ms, integ, integ_ex = scan_row(d, m.group(1))
        r1 = [s for (r, s) in spans.values() if r == 1]
        others = sorted(s for (r, s) in spans.values() if r != 1)
        slow = sorted(n for n, (r, s) in spans.items() if s >= 15)
        print('  SPAN rank1=%s others_n=%d median=%s max=%s nodes>=15s=%d %s' % (
            r1[0] if r1 else '?', len(others),
            statistics.median(others) if others else '?', others[-1] if others else '?',
            len(slow), ','.join(slow)))
        print('  SPAN incomplete=%s nomark=%s' % (','.join(incomplete) or '-', ','.join(nomark) or '-'))
        print('  MECH %s revq=%d drain_ms_sum=%d' % (' '.join('%s=%d' % (k, mech[k]) for k, _ in MECH),
              mech['poison'] - mech['idle_norevoke'], drain_ms))
        nz = {k: v for k, v in integ.items() if v}
        print('  INTEG nonzero: %s' % (' '.join('%s=%d' % kv for kv in nz.items()) or 'none'))
        for ln in integ_ex:
            print('    ' + ln)
    return 0


if __name__ == '__main__':
    sys.exit(main())
