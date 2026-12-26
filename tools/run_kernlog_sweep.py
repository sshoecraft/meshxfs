#!/usr/bin/env python3
"""tools/run_kernlog_sweep.py <run_id> [NAME=REGEX ...] [--shape NAME=REGEX] [--samples N]

Sweep the node kernel logs a board run kept (MXFS_KEEP_ARTIFACTS=1) and say which row each matching line
belongs to.

A row's kept log is a snapshot of the node's whole kernel ring when the row ended, so one line appears in the
log of its own row and of every later row whose snapshot still reaches it, and a plain count over the files
counts it many times.  Here each node's lines are deduplicated (its uptime stamp plus its text), and a line is
given to the earliest row, in the order the rows' logs were saved, whose snapshot holds it: the row it was
printed in, or the first row after it that kept a log.

Reads /mxfs/evidence/run_<row>_<run_id>/kernlog_<node>.gz and /mxfs/evidence/board_<run_id>_<row>/*.gz
(gzip, read whole; never plain grep, which reads a compressed file as zero matches).

Prints, for each NAME=REGEX: the per-row count of distinct lines and up to --samples of them per row.
For each --shape NAME=REGEX: the distinct values of the regex's groups per node, with counts.
Then one line per kept file: node, row, lines, first and last stamp, so a gap between snapshots shows.
Exit 0; 2 on usage or when the run kept no log.
"""
import gzip
import os
import re
import sys
from collections import OrderedDict, defaultdict

EVIDENCE = os.path.join(os.path.dirname(os.path.abspath(__file__)), '..', 'tests', 'evidence')
STAMP = re.compile(r'^\[\s*([^\]]+)\]\s?(.*)$')


def usage(msg):
    print('usage: tools/run_kernlog_sweep.py <run_id> [NAME=REGEX ...] [--shape NAME=REGEX] [--samples N]: ' + msg)
    sys.exit(2)


def kept_files(run_id):
    """[(saved_mtime, row, node, path)] for every kept node log of the run."""
    out = []
    for d in sorted(os.listdir(EVIDENCE)):
        p = os.path.join(EVIDENCE, d)
        if not os.path.isdir(p):
            continue
        row = None
        if d.startswith('run_') and d.endswith('_' + run_id):
            row = d[len('run_'):-len('_' + run_id)]
        elif d.startswith('board_' + run_id + '_'):
            row = d[len('board_' + run_id + '_'):]
        if row is None:
            continue
        for f in sorted(os.listdir(p)):
            if not f.endswith('.gz'):
                continue
            m = re.match(r'(?:kernlog|kmsg)_?([A-Za-z0-9.-]+?)(?:_fromnode)?\.gz$', f)
            if not m:
                continue
            fp = os.path.join(p, f)
            out.append((os.path.getmtime(fp), row, m.group(1), fp))
    out.sort()
    return out


def main(argv):
    if len(argv) < 1:
        usage('no run_id')
    run_id = argv[0]
    pats = OrderedDict()
    shapes = OrderedDict()
    samples = 3
    i = 1
    while i < len(argv):
        a = argv[i]
        if a == '--shape':
            i += 1
            if i >= len(argv) or '=' not in argv[i]:
                usage('--shape needs NAME=REGEX')
            n, r = argv[i].split('=', 1)
            shapes[n] = re.compile(r)
        elif a == '--samples':
            i += 1
            if i >= len(argv):
                usage('--samples needs N')
            samples = int(argv[i])
        elif '=' in a:
            n, r = a.split('=', 1)
            pats[n] = re.compile(r)
        else:
            usage('not NAME=REGEX: ' + a)
        i += 1
    files = kept_files(run_id)
    if not files:
        print('run %s kept no node log under %s' % (run_id, EVIDENCE))
        return 2
    rows_in_order = []
    for _, row, _, _ in files:
        if row not in rows_in_order:
            rows_in_order.append(row)
    seen = {}          # (node, stamp, text) -> row of first appearance
    per_file = []
    for mt, row, node, fp in files:
        n = 0
        first = last = None
        with gzip.open(fp, 'rt', errors='replace') as fh:
            for line in fh:
                line = line.rstrip('\n')
                m = STAMP.match(line)
                if not m:
                    continue
                n += 1
                st, text = m.group(1), m.group(2)
                if first is None:
                    first = st
                last = st
                key = (node, st, text)
                if key not in seen:
                    seen[key] = row
        per_file.append((node, row, n, first, last))
    counts = {k: defaultdict(int) for k in pats}
    ex = {k: defaultdict(list) for k in pats}
    shape_vals = {k: defaultdict(lambda: defaultdict(int)) for k in shapes}
    for (node, st, text), row in seen.items():
        for k, rx in pats.items():
            if rx.search(text):
                counts[k][row] += 1
                if len(ex[k][row]) < samples:
                    ex[k][row].append('%s [%s] %s' % (node, st, text[:220]))
        for k, rx in shapes.items():
            m = rx.search(text)
            if m:
                shape_vals[k][node][' '.join(g or '' for g in m.groups()) or m.group(0)] += 1
    print('run %s: %d kept node logs, %d rows, %d distinct lines' % (run_id, len(files), len(rows_in_order), len(seen)))
    for k in pats:
        tot = sum(counts[k].values())
        print('== %s: %d distinct line(s)' % (k, tot))
        for row in rows_in_order:
            if counts[k].get(row):
                print('   %-28s %d' % (row, counts[k][row]))
                for s in ex[k][row]:
                    print('      ' + s)
    for k in shapes:
        print('== shape %s' % k)
        for node in sorted(shape_vals[k]):
            for v, c in sorted(shape_vals[k][node].items(), key=lambda kv: -kv[1]):
                print('   %-8s %5d  %s' % (node, c, v))
    print('== kept files (save order)')
    for node, row, n, first, last in per_file:
        print('   %-8s %-28s lines=%-7d first=[%s] last=[%s]' % (node, row, n, first, last))
    return 0


if __name__ == '__main__':
    sys.exit(main(sys.argv[1:]))
