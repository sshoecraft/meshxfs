#!/usr/bin/env python3
"""partition_unconfirmed_grade.py -- per-lap readings of tests/net_partition_sustained.sh
evidence for the early-leave hold-back (acq_unconfirmed_reach, acq_unconfirmed_reach_probes).

Usage: tests/partition_unconfirmed_grade.py <evidence dir>...
  each <evidence dir> is one run's /mxfs/evidence/<stamp>_net_partition_sustained_<label>;
  every lapN/ under it is read.

Prints, per lap, only what the kept files say -- no verdict:
  ARM      both nodes' acq_unconfirmed_* and TCP timer parameters (params.txt)
  WINNER   the lap's 'lap N:' line outcome and alive=[...] (summary.txt)
  IDS      each node's peer id, from its own 'TCP peer <id> disconnected' line
  <node>   LEAVE / UNREACHABLE / WOULD counts, the masters they name, every distinct
           link=[...] reading and why= value, members_excluding= lines, REFUSED lines
           by kind, hung-task, BUG/Oops/WARNING/corruption lines, the node's XDPROBE
  VERIFY   verify.txt's INTEG_VERIFY lines
A node's link= reading is printed as un/rt/pr so a grader can apply its own rule.
"""
import os
import re
import sys
from collections import Counter

P958 = re.compile(r'P958-ACQ-UNCONFIRMED-(LEAVE|UNREACHABLE|WOULD)\b(.*)')
PEER_DISC = re.compile(r'TCP peer (\d+) disconnected')
MASTER = re.compile(r'\bmaster=(\d+)')
LINK = re.compile(r'link=\[([^\]]*)\]')
WHY = re.compile(r'\bwhy=([A-Za-z_-]+)')
REFUSED = re.compile(r'\b(P\d+-[A-Z-]*REFUSED)\b')
HUNG = re.compile(r'blocked for more than \d+ seconds')
BAD = re.compile(r'\bBUG\b|\bOops\b|WARNING:|[Cc]orrupt')


def field(link, name):
    m = re.search(r'\b' + name + r'=(-?\d+)', link)
    return int(m.group(1)) if m else None


def read(path):
    try:
        with open(path, 'r', errors='replace') as f:
            return f.read().splitlines()
    except OSError:
        return None


def node_report(lines):
    out = {'LEAVE': 0, 'UNREACHABLE': 0, 'WOULD': 0, 'masters': Counter(), 'links': Counter(),
           'why': Counter(), 'memb_excl': 0, 'refused': Counter(), 'hung': 0, 'bad': [],
           'peer': None}
    for ln in lines:
        m = PEER_DISC.search(ln)
        if m and out['peer'] is None:
            out['peer'] = m.group(1)
        m = P958.search(ln)
        if m:
            kind, rest = m.group(1), m.group(2)
            out[kind] += 1
            mm = MASTER.search(rest)
            out['masters'][(kind, mm.group(1) if mm else '-')] += 1
            lk = LINK.search(rest)
            if lk:
                l = lk.group(1)
                if 'members_excluding=' in l:
                    out['memb_excl'] += 1
                un, rt, pr = field(l, 'un'), field(l, 'rt'), field(l, 'pr')
                key = 'un=%s rt=%s pr=%s' % (un, rt, pr) if un is not None or rt is not None or pr is not None \
                    else l.split()[0] if l else '(empty)'
                out['links'][(kind, key)] += 1
            else:
                out['links'][(kind, 'no-link-field')] += 1
            w = WHY.search(rest)
            if w:
                out['why'][(kind, w.group(1))] += 1
        r = REFUSED.search(ln)
        if r:
            out['refused'][r.group(1)] += 1
        if HUNG.search(ln):
            out['hung'] += 1
        if BAD.search(ln):
            out['bad'].append(ln.strip()[:240])
    return out


def main(argv):
    if len(argv) < 2:
        print(__doc__.strip())
        return 2
    for ev in argv[1:]:
        label = os.path.basename(ev.rstrip('/'))
        summ = read(os.path.join(ev, 'summary.txt')) or []
        laps = sorted(d for d in os.listdir(ev) if re.fullmatch(r'lap\d+', d))
        if not laps:
            print('%s: no lapN directory' % label)
            continue
        for lapdir in laps:
            n = lapdir[3:]
            L = os.path.join(ev, lapdir)
            print('=== %s %s' % (label, lapdir))
            params = read(os.path.join(L, 'params.txt')) or ['(no params.txt)']
            for p in params:
                if p.startswith('PARAMS'):
                    keep = [t for t in p.split() if t.startswith(('acq_unconfirmed', 'tcp_user_timeout', 'tcp_death_grace'))]
                    print('ARM    %s %s' % (p.split()[1], ' '.join(keep)))
            lapline = [s for s in summ if re.search(r'\blap %s: ' % n, s)]
            if lapline:
                m = re.search(r'lap %s: (\S+) alive=\[([^\]]*)\]' % n, lapline[0])
                print('WINNER %s alive=[%s]' % ((m.group(1), m.group(2)) if m else ('?', '?')))
                for x in re.findall(r'XDPROBE \S+ [^X]*', lapline[0]):
                    print('       %s' % x.strip()[:200])
            else:
                print('WINNER (no lap line in summary.txt)')
            reps = {}
            for node in ('test1', 'test2'):
                lines = read(os.path.join(L, 'dmesg.%s.txt' % node))
                if lines is None:
                    print('%s  (no dmesg.%s.txt)' % (node, node))
                    continue
                reps[node] = node_report(lines)
            print('IDS    ' + ' '.join('%s.peer=%s' % (k, v['peer']) for k, v in reps.items()))
            for node, r in reps.items():
                print('%s  LEAVE=%d UNREACHABLE=%d WOULD=%d memb_excl=%d hung=%d' % (
                    node, r['LEAVE'], r['UNREACHABLE'], r['WOULD'], r['memb_excl'], r['hung']))
                for (kind, mst), c in sorted(r['masters'].items()):
                    print('       master %s %s x%d' % (kind, mst, c))
                for (kind, key), c in sorted(r['links'].items()):
                    print('       link %s [%s] x%d' % (kind, key, c))
                for (kind, w), c in sorted(r['why'].items()):
                    print('       why %s %s x%d' % (kind, w, c))
                if r['refused']:
                    print('       refused ' + ' '.join('%s x%d' % kv for kv in sorted(r['refused'].items())))
                for b in r['bad'][:8]:
                    print('       BADLINE %s' % b)
                if len(r['bad']) > 8:
                    print('       BADLINE ... %d in all' % len(r['bad']))
            for v in read(os.path.join(L, 'verify.txt')) or ['(no verify.txt)']:
                if 'INTEG_VERIFY' in v or v.startswith('('):
                    print('VERIFY %s' % v.strip()[:200])
    return 0


if __name__ == '__main__':
    sys.exit(main(sys.argv))
