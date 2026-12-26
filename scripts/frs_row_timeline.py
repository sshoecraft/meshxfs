#!/usr/bin/env python3
"""Merged timeline of one path_fenced_return row.
usage: frs_row_timeline.py RUNDIR [pre_ms=20000] [post_ms=5000]
Survivor test1, victim test2; window = STALL last_before_ms-pre .. first_after_ms+post.
Uptime -> realms via lines carrying both 'realms=' and the kernel uptime stamp."""
import sys, re, gzip, statistics, collections
d = sys.argv[1].rstrip('/')
pre = int(sys.argv[2]) if len(sys.argv) > 2 else 20000
post = int(sys.argv[3]) if len(sys.argv) > 3 else 5000
rowlog = open(d + '/row.log').read().splitlines()
m = None
for l in rowlog:
    m = re.search(r'STALL max_ms=(\d+) last_before_ms=(\d+) first_after_ms=(\d+)', l)
    if m: break
mx, lb, fa = map(int, m.groups())
w0, w1 = lb - pre, fa + post
def load(n):
    out = []
    for l in gzip.open(f'{d}/kmsg_{n}_fromnode.gz', 'rt', errors='replace'):
        l = l.rstrip('\n')
        mm = re.match(r'\[\s*(\d+\.\d+)\]\s?(.*)', l)
        if mm: out.append((float(mm.group(1)), mm.group(2), len(out) + 1))
    return out
def offset(lines):
    offs = []
    for t, s, _ in lines:
        r = re.search(r'realms=(\d{13})', s)
        if r: offs.append(int(r.group(1)) - int(round(t * 1000)))
    return offs
S, V = load('test1'), load('test2')
so, vo = offset(S), offset(V)
def desc(o): return f'n={len(o)} min={min(o)} med={int(statistics.median(o))} max={max(o)}' if o else 'none'
print(f'ROW {d.split("/")[-1]}\nSTALL max_ms={mx} last_before_ms={lb} first_after_ms={fa}\nWINDOW realms {w0}..{w1}')
print(f'survivor realms-uptime offsets: {desc(so)}; victim: {desc(vo)}')
soff = int(statistics.median(so)) if so else None
voff = int(statistics.median(vo)) if vo else soff
print(f'USED survivor offset={soff} (realms = uptime_ms + offset); victim offset={voff}{"" if vo else " (survivor offset, victim has no realms lines)"}')
print(f'window in survivor uptime: {(w0-soff)/1000:.3f}..{(w1-soff)/1000:.3f}; lb={(lb-soff)/1000:.3f} fa={(fa-soff)/1000:.3f}')
def tag(s):
    s = re.sub(r'^mxfs( \([^)]*\))?: (MXFS: )?', '', s)
    return s.split()[0] if s.split() else ''
PRI = re.compile(r'heartbeat|lease|silent|peer|member|declar|fence|preempt|certif|recovery|replay|log force|log_force|timed out|multipath|iscsi|scsi|\\bpath\\b|P-RMAN|P-FRSTAB|P-WPS|P-CAW-PURGE-WALL|P138-ACQ|P-ACQ-STUCK|P-WAIT-EXTEND|P290|P131|P-INACT-CERT|scsipr|disklock:|dlm_caw|PROBE-A-REPLAY|P-LOGWR|owner|elect|P6H-HANDOFF|P-WITHDRAW|WITHDRAW', re.I)
EXC = re.compile(r'^(P141-DEAD-EXCLR|P-H22-PURGE-MASK|buf_io|P62-RELOAD-FORK-SHRINK|P36-MHT-REARM|P975-TENURE-END-EVICT|P174-STALEGEN-ADOPT|P65-EPOCH-ADOPT)')
def piece(lines):
    pts = []
    for t, s, _ in lines:
        r = re.search(r'realms=(\d{13})', s)
        if r: pts.append((t, int(r.group(1)) - int(round(t * 1000))))
    return pts
def offat(pts, t, default):
    if not pts: return default
    cur = pts[0][1]
    for pt, po in pts:
        if pt <= t: cur = po
        else: break
    return cur
def show(name, lines, off, keyfn, dolist=True):
    pts = piece(lines)
    lines = [(t, s, n) for t, s, n in lines]
    ofs = {n: offat(pts, t, off) for t, s, n in lines}
    win = [(t, s, n) for t, s, n in lines if w0 <= int(round(t*1000)) + ofs[n] <= w1]
    print(f'\n### {name}: kernel lines in window = {len(win)} of {len(lines)} total')
    c = collections.Counter(tag(s) for _, s, _ in win)
    pri = [x for x in win if keyfn(x[1]) and not EXC.match(re.sub(r'^mxfs( \([^)]*\))?: (MXFS: )?', '', x[1]))]
    print(f'{name}: priority-regex matches (excluding noisy tags P141-DEAD-EXCLR,P-H22-PURGE-MASK,buf_io,P62-RELOAD-FORK-SHRINK,P36-MHT-REARM,P975-TENURE-END-EVICT,P174-STALEGEN-ADOPT,P65-EPOCH-ADOPT) = {len(pri)}')
    for t, s, n in pri:
        print(f'L{n} up={t:.6f} realms={int(round(t*1000))+ofs[n]} {int(round(t*1000))+ofs[n]-lb:+d}ms_vs_lb off={ofs[n]} | {s[:330]}')
    rest = [x for x in win if x not in pri]
    print(f'{name}: non-priority lines in window = {len(rest)}; counts by tag over ALL window lines incl. excluded (top 40): {c.most_common(40)}')
    if len(rest) < 60:
        for t, s, n in rest: print(f'L{n} up={t:.6f} realms={int(round(t*1000))+ofs[n]} {int(round(t*1000))+ofs[n]-lb:+d}ms_vs_lb | {s[:200]}')
    else:
        print(f'first 60 non-priority lines:')
        for t, s, n in rest[:60]: print(f'L{n} up={t:.6f} realms={int(round(t*1000))+ofs[n]} {int(round(t*1000))+ofs[n]-lb:+d}ms_vs_lb | {s[:200]}')
print('\n### harness row.log phase lines'); 
for i, l in enumerate(rowlog, 1):
    if re.search(r'frozen|fenced|thaw|failed|resum|REMOUNT|STALL|RESULT|rejoin|registrations', l): print(f'row.log:{i}: {l[:300]}')
show('SURVIVOR test1', S, soff, lambda s: bool(PRI.search(s)))
VP = re.compile(r'path|PATH|multipath|iscsi|scsi|sd[a-z]\b|fence|Fence|FENCE|shut|withdraw|WITHDRAW|unmount|umount|mount|P131|P290|AUTH-CLOSED|dead|DEAD|DLM inode lock|conn|I/O error|offline|rejoin|mxfs: DLM|journal', re.I)
show('VICTIM test2', V, voff, lambda s: bool(VP.search(s)))
