#!/usr/bin/env python3
"""f4_ab_grade.py -- grade an F4-registry A/B per module instance, not per file.

A path_fenced_return row with PF_KEEP_KMSG=1 keeps each node's followed kernel
log (kmsg_<node>_fromnode.gz), and that follower starts with whatever the
node's kernel ring still holds: the tail of the PREVIOUS run on the same node,
including that run's whole P285-F4 burst and its module exit.  Counting a
file's lines therefore credits one arm with the other arm's lines (lapq_f4a1,
2026-11-05: each fix run's file repeated the control before it, P285 lines and
its P286 orphan included).  This grader merges every capture of one node,
drops the repeats, orders the lines by the kernel's own uptime stamp, and cuts
them at each 'Mounting V5 Filesystem <uuid>' line: one instance per mount,
from its mount to the next mount.  Its module exit (the F4-REGISTRY-TOTAL line
and any P286-F4-ORPHAN) is printed after its 'Unmounting Filesystem <uuid>'
line, by the next run's prep, so an instance's exit is graded only when that
window was captured; when it was not, the instance says so and is not graded
on it.

Usage: tests/f4_ab_grade.py [-c <probe> ...] <node> <capture> [<capture> ...]
  a capture is a board dir (its kmsg_<node>_fromnode.gz is read), a .gz file,
  or a plain-text kernel log (a dmesg taken from the node).
  -c <probe> also counts lines holding that exact text per instance (repeatable),
  printed as count[<probe>]=<n>, e.g. -c P227-FR-REFUSED-WHY for refused replays.
Prints one line per instance, in mount order:
  INSTANCE uuid=<u> mount=<t> unmount=<t|-> leafwr_rc0=<n> p285=<n>
           p285_sg0=<n> p287=<n> orphans=<n|uncaptured> registry=<F4-REGISTRY-TOTAL fields|uncaptured>
p287 counts P287-F4-SUPPRESSED-COMPLETION: a write the fence suppressed whose
record stays open (the real committed-never-submitted case, which the bmbt FUA
arm's submit stamp must leave alone).
"""
import gzip
import os
import re
import sys

TS = re.compile(r'^\[\s*(\d+\.\d+)\]')
MOUNT = re.compile(r'Mounting V5 Filesystem ([0-9a-f-]{36})')
UNMOUNT = re.compile(r'Unmounting Filesystem ([0-9a-f-]{36})')
SG0 = re.compile(r'\bsubmit_gen=0\b')


def lines_of(path, node):
    if os.path.isdir(path):
        path = os.path.join(path, 'kmsg_%s_fromnode.gz' % node)
    opener = gzip.open if path.endswith('.gz') else open
    with opener(path, 'rt', errors='replace') as f:
        for line in f:
            yield line.rstrip('\n')


def main(argv):
    args = argv[1:]
    probes = []
    while len(args) >= 2 and args[0] == '-c':
        probes.append(args[1])
        args = args[2:]
    if len(args) < 2:
        print(__doc__, file=sys.stderr)
        return 2
    node, captures = args[0], args[1:]
    seen = set()
    stamped = []
    for cap in captures:
        for line in lines_of(cap, node):
            m = TS.match(line)
            if not m or line in seen:
                continue
            seen.add(line)
            stamped.append((float(m.group(1)), line))
    stamped.sort(key=lambda x: x[0])
    insts = []
    cur = None
    for ts, line in stamped:
        m = MOUNT.search(line)
        if m:
            cur = {'uuid': m.group(1), 'mount': ts, 'unmount': None,
                   'leafwr_rc0': 0, 'p285': 0, 'p285_sg0': 0,
                   'orphans': 0, 'p287': 0, 'registry': None,
                   'probes': {p: 0 for p in probes}}
            insts.append(cur)
            continue
        if cur is None:
            continue
        m = UNMOUNT.search(line)
        if m and m.group(1) == cur['uuid']:
            cur['unmount'] = ts
            continue
        if 'P63-LEAFWR' in line and 'rc=0' in line:
            cur['leafwr_rc0'] += 1
        if 'P285-F4' in line:
            cur['p285'] += 1
            if SG0.search(line):
                cur['p285_sg0'] += 1
        if 'P286-F4-ORPHAN' in line:
            cur['orphans'] += 1
        if 'P287-F4-SUPPRESSED-COMPLETION' in line:
            cur['p287'] += 1
        for p in probes:
            if p in line:
                cur['probes'][p] += 1
        if 'F4-REGISTRY-TOTAL' in line:
            cur['registry'] = line.split('F4-REGISTRY-TOTAL', 1)[1].strip()
    for i in insts:
        exit_seen = i['registry'] is not None
        print('INSTANCE uuid=%s mount=%.3f unmount=%s leafwr_rc0=%d p285=%d p285_sg0=%d p287=%d orphans=%s registry=%s' % (
            i['uuid'], i['mount'], '%.3f' % i['unmount'] if i['unmount'] is not None else '-',
            i['leafwr_rc0'], i['p285'], i['p285_sg0'], i['p287'],
            i['orphans'] if exit_seen else 'uncaptured',
            '[%s]' % i['registry'] if exit_seen else 'uncaptured')
            + ''.join(' count[%s]=%d' % (p, n) for p, n in i['probes'].items()))
    return 0


if __name__ == '__main__':
    sys.exit(main(sys.argv))
