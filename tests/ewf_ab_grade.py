#!/usr/bin/env python3
"""ewf_ab_grade.py <label> -- grade an lapq_ewf* queue (D-NOINO-RELFENCE-AND-EVICT-WEDGE-... /
D-P975-BUSY-BUF-NOTE-...) by the READ in its header, from the evidence it kept.

Rows are the queue's path_fabric lines in order; each row's arm is read from its line: tenure_end_defer_busy=0
is C (the control), tenure_end_defer_ms=<n> is N (lapq_ewf6's widened-deferral arm), anything else is F (fix,
by module parameter in ewf3-ewf5, by the shipped default from ewf6 on).  A row's kernel lines are /mxfs/evidence/board_<stamp>-<group>_path_fabric/kmsg_test*_fromnode.gz,
board dirs taken in time order from the queue's start to its QUEUE DONE.  A row with no board dir (the lap
never started its row) is INVALID.  A line that also appears, same text, in the previous row's capture of
the same node belongs to the previous row (the captures overlap) and is not counted.

Prints one ROW line per row with every count the READ grades, then the gate arithmetic.  It decides
nothing the READ leaves to a reader: clause (d) (a deferred holder whose dumped stack is not in xfs_iget)
is reported as counts of phase=deferred lines with and without an xfs_iget frame in the next 60 lines.
"""
import glob, gzip, os, re, sys

E = '/mxfs/evidence'
label = sys.argv[1]
log = open('%s/lapq_%s.log' % (E, label), errors='replace').read().splitlines()
qstart = next(l for l in log if l.startswith('QUEUE START'))
qdone = next((l for l in log if l.startswith('QUEUE DONE')), None)
iso = lambda l: re.search(r'(\d{4}-\d\d-\d\dT\d\d:\d\d:\d\dZ)', l).group(1)
t0 = iso(qstart).replace('-', '').replace(':', '')
t1 = iso(qdone).replace('-', '').replace(':', '') if qdone else '99999999T999999Z'
laps = []
for l in log:
    m = re.match(r'QUEUE lap=(\d+) starting .*cmd=\[(.*)\] (\S+)$', l)
    if m and '--pool path_fabric' in m.group(2):
        cmd = m.group(2)
        arm = 'C' if 'tenure_end_defer_busy=0' in cmd else 'N' if 'tenure_end_defer_ms=' in cmd else 'F'
        laps.append([int(m.group(1)), arm, m.group(3).replace('-', '').replace(':', '')])
rc = {}
for l in log:
    m = re.match(r'QUEUE lap=(\d+) rc=(\d+) wall=(\d+)s', l)
    if m:
        rc[int(m.group(1))] = (int(m.group(2)), int(m.group(3)))
boards = sorted(d for d in glob.glob('%s/board_*_path_fabric' % E)
                if t0 <= os.path.basename(d)[6:22] <= t1)
# a board dir belongs to the path_fabric lap whose start precedes it most closely
rows = []
for i, (n, arm, st) in enumerate(laps):
    nxt = laps[i + 1][2] if i + 1 < len(laps) else t1
    b = [d for d in boards if st <= os.path.basename(d)[6:22] < nxt]
    rows.append((n, arm, b[0] if b else None))

def lines_of(path):
    try:
        return gzip.open(path, 'rt', errors='replace').read().splitlines()
    except OSError:
        return None

FLAGBAD = 0x400000 | 0x2 | 0x80 | 0x40000 | 0x40
TS = re.compile(r'^\[\s*(\d+\.\d+)\]')

def ts_of(x):
    m = TS.match(x)
    return float(m.group(1)) if m else None

def noino_a6(own):
    """lapq_ewf6's A6 on one node's own lines: (credited, holder+defer seen but no thaw within 15 s)."""
    holders = {}          # pid -> set of frozen LSNs ('' when the line names none)
    defers, thaws, stuck = [], [], False
    for x in own:
        if 'P-NOINO-DRAIN-STUCK' in x or 'P-NOINO-RELFENCE-WEDGE' in x:
            stuck = True
        lsn = re.search(r'\blsn=(0x[0-9a-f]+)', x)
        lsn = lsn.group(1) if lsn else ''
        if re.search(r'P-AILMIN ino=\d+ BUF|P-NOINO-WEDGE-ITEM .* BUF ', x):
            s, p = re.search(r'\bsema=(-?\d+)', x), re.search(r'\block_pid=(\d+)', x)
            if s and p and int(s.group(1)) <= 0 and int(p.group(1)) > 0:
                holders.setdefault(int(p.group(1)), set()).add(lsn)
        elif 'P-NOINO-WEDGE-ITEM' in x and ' INODE ' in x:
            s, p = re.search(r'\bbp_sema=(-?\d+)', x), re.search(r'\bbp_lock_pid=(\d+)', x)
            if s and p and int(s.group(1)) <= 0 and int(p.group(1)) > 0:
                holders.setdefault(int(p.group(1)), set()).add(lsn)
            p = re.search(r'\bilk_wr_pid=(\d+)', x)
            if p and int(p.group(1)) > 0:
                holders.setdefault(int(p.group(1)), set()).add(lsn)
        elif 'P-NOINO-WEDGE-HOLDER' in x:
            p = re.search(r'\bpid=(\d+)', x)
            if p:
                holders.setdefault(int(p.group(1)), set()).add('')
        elif 'P975-TENURE-DEFER' in x:
            t = ts_of(x)
            pids = {int(v) for v in re.findall(r'\b(?:first_)?lock_pid=(\d+)', x)}
            if t is not None:
                defers.append((t, pids))
        elif 'P-NOINO-FENCE-THAW' in x:
            t, fm = ts_of(x), re.search(r'\bfrozen_min=(0x[0-9a-f]+)', x)
            if t is not None:
                thaws.append((t, fm.group(1) if fm else ''))
    credited = nothaw = 0
    for t, pids in defers:
        hit = [p for p in pids if p in holders]
        if not hit:
            continue
        lsns = set().union(*(holders[p] for p in hit)) - {''}
        ok = [1 for (tt, fm) in thaws if t <= tt <= t + 15 and (not lsns or fm in lsns)]
        if ok and not stuck:
            credited = 1
        elif not ok:
            nothaw = 1
    return credited, nothaw

prev = {}
out = []
for n, arm, b in rows:
    r = {'lap': n, 'arm': arm, 'rc': rc.get(n, ('?', '?'))}
    if not b:
        r['valid'] = 0; r['why'] = 'no board dir (row never started)'; out.append(r); continue
    con = open('%s/lapq_%s_%d.console' % (E, label, n), errors='replace').read()
    row = re.findall(r'^\s*(PASS|FAIL)\s+path_fabric\b.*$', con, re.M)
    rowline = re.search(r'^\s*(PASS|FAIL)\s+path_fabric\b.*$', con, re.M)
    files = sorted(glob.glob(b + '/kmsg_test*_fromnode.gz'))
    c = dict.fromkeys(['busy', 'tdefer', 'refused', 'deferred', 'evictw', 'relw', 'noinow', 'shut',
                       'igetbad', 'localwork', 'whyrel', 'flagbad', 'pin', 'gen', 'seq', 'bug',
                       'noino_exp', 'a3', 'def_iget', 'def_noiget', 'stuck', 'thaw', 'a6credit',
                       'a6nothaw', 'nshort'], 0)
    for f in files:
        node = re.search(r'kmsg_(test\d+)_', f).group(1)
        L = lines_of(f) or []
        seen = prev.get(node, set())
        own = [x for x in L if x not in seen]
        cr, nt = noino_a6(own)
        c['a6credit'] += cr
        c['a6nothaw'] += nt
        for i, x in enumerate(own):
            if 'P-NOINO-DRAIN-STUCK' in x: c['stuck'] += 1
            if 'P-NOINO-FENCE-THAW' in x: c['thaw'] += 1
            if arm == 'N' and 'P975-TENURE-DEFER' in x:
                w = re.search(r'\bwaited_ms=(\d+)', x)
                if w and int(w.group(1)) < 14000: c['nshort'] += 1
            if 'P975-BUSY-BUF' in x: c['busy'] += 1
            if 'P975-TENURE-DEFER' in x: c['tdefer'] += 1
            if 'P975-DEFER-REFUSED' in x: c['refused'] += 1
            if 'P975-EVICT-WEDGE' in x: c['evictw'] += 1
            if 'P975-REL-WEDGE' in x: c['relw'] += 1
            if 'P-NOINO-RELFENCE-WEDGE' in x: c['noinow'] += 1
            if 'Shutting down filesystem' in x: c['shut'] += 1
            if re.search(r'BUG:|Oops|KFENCE|general protection', x): c['bug'] += 1
            if re.search(r"P-NOINO-LISTDRAIN.*fence stalled|P-NOINO-DRAIN-RETRY|P-NOINO-DRAIN-STUCK", x): c['noino_exp'] += 1
            m = re.search(r'P-IGET-CREATE-RETRIED.*\bms=(\d+).*\brc=(-?\d+)', x)
            if m and (int(m.group(2)) != 0 or (arm != 'N' and int(m.group(1)) >= 5000)): c['igetbad'] += 1
            if re.search(r'P975-DEFER-APPLIED.*result=localwork deferred=1', x): c['localwork'] += 1
            isdef = 'P975-TENURE-DEFER' in x or 'phase=deferred' in x
            if 'phase=deferred' in x:
                c['deferred'] += 1
                if any('xfs_iget' in y for y in own[i + 1:i + 61]): c['def_iget'] += 1
                else: c['def_noiget'] += 1
            if isdef:
                if 'why=release' in x: c['whyrel'] += 1
                m = re.search(r'\bflags=(0x[0-9a-f]+)', x)
                if m and int(m.group(1), 16) & FLAGBAD: c['flagbad'] += 1
                m = re.search(r'\bpin=(\d+)', x)
                if m and int(m.group(1)) > 0: c['pin'] += 1
                d, k = re.search(r'\bdirty_gen=(\d+)', x), re.search(r'\bclean_gen=(\d+)', x)
                if d and k and d.group(1) != k.group(1): c['gen'] += 1
            if 'P975-BUSY-BUF' in x:
                a, w = re.search(r'\blogged_seq=(\d+)', x), re.search(r'\bwritten_seq=(\d+)', x)
                if a and w and a.group(1) != w.group(1): c['seq'] += 1
            if 'P975-TENURE-DEFER' in x:
                fp, lp = re.search(r'first_lock_pid=(\d+)', x), re.search(r'\block_pid=(\d+)', x)
                if fp and lp and fp.group(1) != lp.group(1): c['a3'] += 1
        prev[node] = set(L)
    r.update(c)
    r['row'] = rowline.group(0).strip()[:90] if rowline else None
    r['valid'] = int(bool(rowline) and len(files) == 3 and c['nshort'] == 0 and
                     (arm != 'C' or (c['tdefer'] == 0 and c['refused'] == 0 and c['deferred'] == 0)))
    r['why'] = '' if r['valid'] else ('no row line' if not rowline else 'kmsg files=%d' % len(files) if len(files) != 3
                                      else 'N arm deferred before 14000 ms' if c['nshort'] else 'C arm printed a deferral')
    r['exposed'] = int(c['busy'] + c['tdefer'] + c['refused'] > 0)
    r['board'] = os.path.basename(b)
    out.append(r)

for r in out:
    print('ROW', ' '.join('%s=%s' % (k, r[k]) for k in r))
C = [r for r in out if r['arm'] == 'C' and r['valid']]
F = [r for r in out if r['arm'] == 'F' and r['valid']]
N = [r for r in out if r['arm'] == 'N' and r['valid']]
inv = [r['lap'] for r in out if not r['valid']]
crep = [r['lap'] for r in C if (r['evictw'] or r['noinow']) and r['shut']]
cnoino = [r['lap'] for r in C if r['noinow']]
fexp = [r['lap'] for r in F if r['exposed'] and r['tdefer']]
nexp = [r['lap'] for r in N if r['exposed'] and r['tdefer']]
ZK = ('evictw', 'relw', 'noinow', 'stuck', 'shut', 'igetbad')
FK = ('localwork', 'flagbad', 'pin', 'gen', 'seq', 'whyrel', 'def_noiget')
print('INVALID rows:', inv)
print('CONTROL REPRODUCES (>=2 C rows with EVICT/RELFENCE wedge + shutdown): %s -> %s' % (crep, len(crep) >= 2))
print('F rows EXPOSED with TENURE-DEFER (need >=3): %s -> %s' % (fexp, len(fexp) >= 3))
print('F zero-counts:', {k: sum(r[k] for r in F) for k in ZK},
      ' F rows not PASS:', [r['lap'] for r in F if not (r['row'] or '').startswith('PASS')])
print('FALSIFIERS in F rows:', {k: sum(r[k] for r in F) for k in FK}, ' A3 witness lines (F):', sum(r['a3'] for r in F))
if N or cnoino:
    print('N rows EXPOSED with TENURE-DEFER: %s' % nexp)
    print('N zero-counts:', {k: sum(r[k] for r in N) for k in ZK},
          ' N rows not PASS (attribute each):', [r['lap'] for r in N if not (r['row'] or '').startswith('PASS')])
    print('FALSIFIERS in N rows:', {k: sum(r[k] for r in N) for k in FK}, ' A3 witness lines (N):', sum(r['a3'] for r in N))
    ncred = [r['lap'] for r in N if r['a6credit']]
    print('NOINO: C rows with RELFENCE-WEDGE %s; A6-credited N rows %s; credited F rows %s; N/F rows holder+defer but '
          'no THAW in 15 s %s -> NOINO GATE %s' % (
              cnoino, ncred, [r['lap'] for r in F if r['a6credit']],
              [r['lap'] for r in N + F if r['a6nothaw']],
              len(cnoino) >= 1 and len(ncred) >= 2 and not any(r['stuck'] or r['noinow'] for r in N + F)))
print('INTEGRITY: BUG/Oops/KFENCE lines in any row:', sum(r['bug'] for r in out if r['valid']))
