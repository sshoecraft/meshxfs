#!/usr/bin/env python3
"""Count, from kept kernel rings, how often a run met the two inode-generation
order gates that 0.89.76 changed -- the cases where the rule before 0.89.76
would have decided differently from today's.

  usage: tests/drc_gen_order_exposure.py <run-artifact-dir> [...]

Each directory is a run.sh artifact holding kernlog_<node>.gz.  Only the lines
after that node's last 'mxfs-drc-START' marker are counted, so a ring that
still carries an earlier run is not charged to this one.

Gate 1, the recycle gate (xfs/xfs_icache.c, P-RECYCLE-GATE).  Today a stale
shell adopts a live platter image of any other incarnation:
    adopt = disk_mode != 0 && disk_gen != incore_gen && disk_gen + 1 != incore_gen
Before 0.89.76 it adopted only a strictly newer generation:
    adopt = (s32)(disk_gen - incore_gen) > 0
Generations are drawn at random, so on a reused number the old rule kept the
dead incarnation's shell on a coin flip; the grant-time reload then found the
mismatch, poisoned the shell, and the first read of a valid file returned
ESTALE (CHANGELOG 0.89.76, s171c ino 4241).  'old_refused' counts the gate
lines where today's rule adopts and the old rule would not have.

Gate 2, the eviction-ring consumer (xfs/xfs_mxfs_coherency.c,
EVICT-RING-OTHER-INCARN).  Today a free entry acts only on the freed
incarnation (gen or gen-1); the line is printed for a live cached shell of
another incarnation, which is left alone.  Before 0.89.76 any live shell with
i_generation <= freed_gen was flagged, and an open one poisoned (the held
descriptor read ESTALE, s170f).  'old_flag' counts the lines where the old
rule would have flagged, 'old_poison' those with opens > 0 as well.

Both probes are pr_debug_ratelimited (10 per 5 s per call site), so every
count is a LOWER bound; 'suppressed' reports the ring's 'callbacks suppressed'
lines so the cap is visible.
"""
import gzip
import os
import re
import sys

GATE = re.compile(r'P-RECYCLE-GATE ino=(\d+) disk_mode=0?([0-7]+) disk_gen=(\d+) '
                  r'incore_mode=0?([0-7]+) incore_gen=(\d+) adopt=(\d)')
RING = re.compile(r'EVICT-RING-OTHER-INCARN ino=(\d+) incore_gen=(\d+) freed_gen=(\d+) '
                  r'opens=(-?\d+) mapped=(\d)')
SUPP = re.compile(r'callbacks suppressed')
START = 'mxfs-drc-START'


def s32(v):
    v &= 0xffffffff
    return v - (1 << 32) if v & 0x80000000 else v


def is_reg(mode_oct):
    return (int(mode_oct, 8) & 0o170000) == 0o100000


def node_lines(path):
    with gzip.open(path, 'rt', errors='replace') as f:
        lines = f.read().splitlines()
    last = -1
    for i, ln in enumerate(lines):
        if START in ln:
            last = i
    return lines[last + 1:] if last >= 0 else None


def grade(d):
    tot = dict(gate=0, gate_reg=0, old_refused=0, old_refused_reg=0,
               ring=0, old_flag=0, old_poison=0, suppressed=0, nostart=0)
    per = []
    for fn in sorted(os.listdir(d)):
        m = re.match(r'kernlog_(.+)\.gz$', fn)
        if not m:
            continue
        lines = node_lines(os.path.join(d, fn))
        if lines is None:
            tot['nostart'] += 1
            per.append((m.group(1), 'NO mxfs-drc-START in ring'))
            continue
        c = dict(gate=0, gate_reg=0, old_refused=0, old_refused_reg=0,
                 ring=0, old_flag=0, old_poison=0, suppressed=0)
        ex = []
        for ln in lines:
            g = GATE.search(ln)
            if g:
                _, dmode, dgen, imode, igen, adopt = g.groups()
                dgen, igen = int(dgen), int(igen)
                reg = is_reg(imode)
                c['gate'] += 1
                c['gate_reg'] += reg
                new = int(dmode, 8) != 0 and dgen != igen and ((dgen + 1) & 0xffffffff) != igen
                old = s32(dgen - igen) > 0
                if new and not old:
                    c['old_refused'] += 1
                    c['old_refused_reg'] += reg
                    if len(ex) < 2:
                        ex.append(ln.strip()[:200])
                continue
            r = RING.search(ln)
            if r:
                _, igen, fgen, opens, _ = r.groups()
                c['ring'] += 1
                if int(igen) <= int(fgen):
                    c['old_flag'] += 1
                    if int(opens) > 0:
                        c['old_poison'] += 1
                        if len(ex) < 4:
                            ex.append(ln.strip()[:200])
                continue
            if SUPP.search(ln):
                c['suppressed'] += 1
        for k in c:
            tot[k] += c[k]
        if any(c[k] for k in c):
            per.append((m.group(1), ' '.join('%s=%d' % (k, c[k]) for k in c)))
            for e in ex:
                per.append((m.group(1), '  e.g. ' + e))
    print('== %s' % d)
    for n, s in per:
        print('  %-8s %s' % (n, s))
    print('  TOTAL ' + ' '.join('%s=%d' % (k, tot[k]) for k in tot))


def main():
    if len(sys.argv) < 2:
        print(__doc__.split('\n\n')[1])
        return 2
    for d in sys.argv[1:]:
        grade(d)
    return 0


if __name__ == '__main__':
    sys.exit(main())
