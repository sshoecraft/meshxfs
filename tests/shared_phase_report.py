#!/usr/bin/env python3
"""tests/shared_phase_report.py <evidence dir> <arm> <next arm> <inode>

How one on-disk lock slot spent an arm of tests/samefile_rename_lap.sh, from every node's kmsg_<n>.txt merged on the
wall clock the lines carry.  Needs PROBES=P138-ACQ,P138-BAST,P6H-PRBATCH,P6H-HANDOFF,P381-UNLK-CONTEND.

ACQ      waits for the lock by mode (3 shared, 5 exclusive): count, summed s, mean, p50 and max ms, how many ended in error
REL      releases: count, mean and max ms, mean ms of it in the on-disk unlock
CONTEND  releases that lost a compare: count, compares lost, summed s, of that reading the slot / sleeping
EXCL     exclusive tenures (P6H-ADOPT too): count, summed s, and the mean ms of each part of one: from the hand-off that
         made the node the holder until it saw that (adopt), its use of the lock (hold), its writeback (drain) and
         its on-disk unlock (unlock); max is the longest whole tenure
PHASE    one line per shared batch: its size, ms until the next exclusive hand-off (the batch's drain), then the
         exclusive hand-offs and ms until the next batch
"""
import collections
import glob
import re
import sys

d, a, b, ino = sys.argv[1:5]


def arm(lines):
    s = [i for i, l in enumerate(lines) if l.endswith('SRL-' + a)]
    for l in lines[s[-1] + 1:] if s else []:
        if l.endswith('SRL-' + b):
            return
        yield l


ev = []
for f in sorted(glob.glob(d + '/kmsg_*.txt')):
    node = re.search(r'_(\d+)\.txt', f)[1]
    for l in arm(open(f, errors='replace').read().split('\n')):
        m = re.search(r'mxfs: (P6H-PRBATCH|P6H-HANDOFF|P6H-ADOPT|P138-ACQ|P138-BAST|P381-UNLK-CONTEND) (.*)', l)
        if not m:
            continue
        v = dict(re.findall(r'(\w+)=(-?\w+)', m[2]))
        if v.get('ino') != ino or (m[1] == 'P138-ACQ' and v.get('type') != '1'):
            continue
        t = int(v['realms']) if 'realms' in v else int(v['realns']) // 1000000 if 'realns' in v else None
        ev.append((t, m[1], node, v))
if not ev:
    sys.exit('no lines for inode %s in arm %s of %s' % (ino, a, d))

acq = collections.defaultdict(list)
for t, k, n, v in ev:
    if k == 'P138-ACQ':
        acq[v['mode']].append((int(v['elapsed_ms']), int(v['rc'])))
for mode, w in sorted(acq.items()):
    ms = sorted(x for x, _ in w)
    print('ACQ mode=%s n=%d sum=%.1fs mean=%d p50=%d max=%d errors=%d' % (
        mode, len(ms), sum(ms) / 1000, sum(ms) / len(ms), ms[len(ms) // 2], ms[-1], sum(1 for _, r in w if r)))
rel = [(int(v['dur_us']) / 1000, int(v['sx']) / 1000) for t, k, n, v in ev if k == 'P138-BAST']
if rel:
    print('REL n=%d mean=%d max=%d unlock_mean=%d' % (
        len(rel), sum(x for x, _ in rel) / len(rel), max(x for x, _ in rel), sum(y for _, y in rel) / len(rel)))
un = [v for t, k, n, v in ev if k == 'P381-UNLK-CONTEND']
if un:
    tot = lambda q: sum(int(v.get(q, 0)) for v in un)
    print('CONTEND n=%d lost=%d wall=%.1fs read=%.1fs slept=%.1fs turns=%d' % (
        len(un), tot('miscmp'), tot('wall_ms') / 1000, tot('find_ms') / 1000,
        (tot('sleep_ms') + tot('backoff_ms')) / 1000, tot('turns')))

ev = sorted((e for e in ev if e[0] is not None), key=lambda e: e[0])
t0 = ev[0][0]
hand = [e[0] for e in ev if e[1] == 'P6H-HANDOFF']
minted = {v['gen']: t for t, k, n, v in ev if k == 'P6H-HANDOFF'}
excl, took = [], {}        # took: node -> (when it had the lock exclusively, adopt ms or None)
for t, k, n, v in ev:
    if k == 'P6H-ADOPT' and v['mode'] == '5':
        w = t - minted.get(v['gen'], t + 1)     # a slot written afresh starts its generations again: only a near one
        took[n] = (t, w if 0 <= w < 2000 else None)
    elif k == 'P138-ACQ' and v['mode'] == '5' and v['rc'] == '0':
        took.setdefault(n, (t, None))
    elif k == 'P138-BAST' and n in took:
        since, adopt = took.pop(n)
        dur, un = int(v['dur_us']) / 1000, int(v['sx']) / 1000
        excl.append((t - since + (adopt or 0), adopt, max(0, t - since - dur), dur - un, un))
if excl:
    mean = lambda i: sum(x[i] for x in excl if x[i] is not None) / max(1, sum(1 for x in excl if x[i] is not None))
    print('EXCL n=%d sum=%.1fs mean=%d max=%d adopt=%d hold=%d drain=%d unlock=%d' % (
        len(excl), sum(x[0] for x in excl) / 1000, mean(0), max(x[0] for x in excl), mean(1), mean(2), mean(3), mean(4)))
batch = [e for e in ev if e[1] == 'P6H-PRBATCH']
drain = []
for i, e in enumerate(batch):
    end = batch[i + 1][0] if i + 1 < len(batch) else ev[-1][0]
    hs = [h for h in hand if e[0] < h <= end]
    if hs:
        drain.append(hs[0] - e[0])
        print('PHASE at=%.1fs readers=%s drain=%dms handoffs=%d until_next=%dms' % (
            (e[0] - t0) / 1000, e[3]['n'], hs[0] - e[0], len(hs), end - hs[0]))
if drain:
    print('PHASES n=%d drain_mean=%d drain_max=%d handoffs_total=%d' % (
        len(drain), sum(drain) / len(drain), max(drain), len(hand)))
