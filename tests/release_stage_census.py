#!/usr/bin/env python3
"""release_stage_census.py -- what one lock release costs, stage by stage, in a noino_reclaim lap's kernel logs.

    tests/release_stage_census.py <lapq-label | evidence-dir> ...

A lapq label expands to the evidence= directories its /mxfs/evidence/lapq_<label>.log names (the expansion of
tests/stall_op_census.py).  For each lap and each node (kmsg_A.txt, kmsg_B.txt), from the release pipeline's own
timing lines (xfs/xfs_mxfs_bast.c):

  P138-BAST       a BAST-driven release over 5 ms (ratelimited), split dir=1 / dir=0: count, the release's wall
                  p50/p90/max in ms and its sum in s, and each stage's sum in s:
                    sa  entry to stage a          sc  a to c (pages)          sb  c to b (settle + drain + flush)
                    sd  b to d                    sw  d to e (drain end to the unlock's entry)
                    sx  e to f (the wire unlock: the clean-release marker's log force, then the ledger unlock)
  P-REL-SX-SPLIT  printed only when sx > 500 ms: count, relmark_ms and unlock_ms p50 / max / sum
  latp_<node>.txt tests/lib/lun_latency_probe.sh's probe reads, when the lap ran it: mean, max, reads >= 1 s

A ratelimited line the kernel dropped is not counted.  The log's 'callbacks suppressed' lines are counted and
printed beside each node, so a cap that bit shows.
"""
import os
import re
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import stall_op_census as soc  # noqa: E402

STAGES = ('sa', 'sc', 'sb', 'sd', 'sw', 'sx')


def laps(arg):
    if os.path.isdir(arg):
        return [(os.path.basename(arg.rstrip('/')), arg)]
    return soc.expand(arg)


def pct(vals, p):
    if not vals:
        return 0
    s = sorted(vals)
    return s[min(len(s) - 1, int(p * len(s)))]


def node_census(path):
    out = {'dir': [], 'file': [], 'split': [], 'suppressed': 0, 'lines': 0}
    if not os.path.exists(path):
        return None
    for line in open(path, errors='replace'):
        m = soc.REC.match(line.rstrip('\n'))
        if not m:
            continue
        out['lines'] += 1
        msg = m.group(2)
        if 'callbacks suppressed' in msg:
            out['suppressed'] += 1
        elif 'P138-BAST ' in msg:
            rec = {k: soc.kv(msg, k) or 0 for k in ('dur_us',) + STAGES}
            out['dir' if soc.kv(msg, 'dir') == 1 else 'file'].append(rec)
        elif 'P-REL-SX-SPLIT ' in msg:
            out['split'].append({k: soc.kv(msg, k) or 0
                                 for k in ('dir', 'sx_ms', 'pre_ms', 'relmark_ms', 'unlock_ms')})
    return out


def latp(path):
    reads = []
    if not os.path.exists(path):
        return None
    for line in open(path, errors='replace'):
        m = re.match(r'^R \S+ rd_ms=(\d+)', line)
        if m:
            reads.append(int(m.group(1)))
    return reads


def show_releases(tag, recs):
    if not recs:
        print('  %s none' % tag)
        return
    walls = [r['dur_us'] / 1000.0 for r in recs]
    print('  %s n=%d wall p50=%.0f p90=%.0f max=%.0f ms sum=%.1f s | %s' % (
        tag, len(recs), pct(walls, 0.5), pct(walls, 0.9), max(walls), sum(walls) / 1000.0,
        ' '.join('%s=%.1f' % (k, sum(r[k] for r in recs) / 1e6) for k in STAGES)))


def main():
    args = sys.argv[1:]
    if not args or args[0] in ('-h', '--help'):
        sys.stderr.write(__doc__)
        return 2
    for arg in args:
        for label, ev in laps(arg):
            print('== %s %s' % (label, ev))
            for node in ('A', 'B'):
                c = node_census(os.path.join(ev, 'kmsg_%s.txt' % node))
                if c is None:
                    print(' %s: no kmsg_%s.txt' % (node, node))
                    continue
                print(' %s: kmsg lines=%d callbacks_suppressed_lines=%d' % (node, c['lines'], c['suppressed']))
                show_releases('%s dir ' % node, c['dir'])
                show_releases('%s file' % node, c['file'])
                sd = [s for s in c['split'] if s['dir'] == 1]
                if sd:
                    rm = [s['relmark_ms'] for s in sd]
                    un = [s['unlock_ms'] for s in sd]
                    print('  %s dir sx>500ms n=%d relmark p50=%d max=%d sum=%.1f s | unlock p50=%d max=%d sum=%.1f s'
                          ' | pre sum=%.1f s' % (node, len(sd), pct(rm, 0.5), max(rm), sum(rm) / 1000.0,
                                                 pct(un, 0.5), max(un), sum(un) / 1000.0,
                                                 sum(s['pre_ms'] for s in sd) / 1000.0))
                else:
                    print('  %s dir sx>500ms none' % node)
                r = latp(os.path.join(ev, 'latp_%s.txt' % node))
                if r:
                    print('  %s latp reads=%d mean=%.0f max=%d ms >=1s=%d' % (
                        node, len(r), sum(r) / len(r), max(r), sum(1 for x in r if x >= 1000)))
    return 0


if __name__ == '__main__':
    sys.exit(main())
