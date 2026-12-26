#!/usr/bin/env python3
"""stall_window.py -- cut both nodes' kernel logs of a noino_reclaim soak lap to one stalled operation's window.

    tests/stall_window.py <evidence-dir> <start_utc> <seconds> [--pre S] [--post S] [--out DIR] [--grep REGEX]

<start_utc> and <seconds> come from the soak's STALL line ('took N s ... start_utc=...').  The guests' kmsg
records carry monotonic microseconds only; each node's monotonic->wall offset is taken from the first record that
prints a wall clock (realms= / realns=), so both nodes land on one time axis, printed as seconds from the op's start.

Writes <out>/win_A.txt and win_B.txt (every record in [start-pre, end+post], one line each, 't msg') and prints per
node the offset used, the record count and the tags by count.  With --grep, also prints that node's matching lines.
The default --out is the evidence directory's basename under the session scratchpad if $SCRATCH is set, else ".".
"""
import argparse
import collections
import datetime
import os
import re
import sys

REC = re.compile(r'^\d+,\d+,(\d+),[^;]*;(.*)$')


def node_offset_ms(lines):
    """wall ms minus monotonic ms, from the first record that prints realms= or realns="""
    for line in lines:
        m = REC.match(line)
        if not m:
            continue
        mono_ms = int(m.group(1)) / 1000.0
        r = re.search(r'realms=(\d+)', m.group(2))
        if r:
            return int(r.group(1)) - mono_ms
        r = re.search(r'realns=(\d+)', m.group(2))
        if r:
            return int(r.group(1)) / 1e6 - mono_ms
    return None


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument('evidence')
    ap.add_argument('start_utc')
    ap.add_argument('seconds', type=float)
    ap.add_argument('--pre', type=float, default=3.0)
    ap.add_argument('--post', type=float, default=2.0)
    ap.add_argument('--out')
    ap.add_argument('--grep')
    a = ap.parse_args()

    st = a.start_utc.rstrip('Z')
    w0 = datetime.datetime.fromisoformat(st).replace(tzinfo=datetime.timezone.utc).timestamp() * 1000.0
    w1 = w0 + a.seconds * 1000.0
    out = a.out or os.path.join(os.environ.get('SCRATCH', '.'), os.path.basename(a.evidence.rstrip('/')))
    os.makedirs(out, exist_ok=True)
    pat = re.compile(a.grep) if a.grep else None
    for n in 'AB':
        path = os.path.join(a.evidence, 'kmsg_%s.txt' % n)
        if not os.path.exists(path):
            print('== %s: no %s' % (n, path))
            continue
        lines = open(path, errors='replace').read().splitlines()
        off = node_offset_ms(lines)
        if off is None:
            print('== %s: no record with a wall clock; cannot place it' % n)
            continue
        sel = []
        tags = collections.Counter()
        for line in lines:
            m = REC.match(line)
            if not m:
                continue
            t = int(m.group(1)) / 1000.0 + off
            if w0 - a.pre * 1000 <= t <= w1 + a.post * 1000:
                msg = m.group(2)
                tm = re.match(r'(?:mxfs: )?(?:tauth: )?(\S+)', msg)
                tags[tm.group(1) if tm else '?'] += 1
                sel.append('%8.3f %s' % ((t - w0) / 1000.0, msg))
        wpath = os.path.join(out, 'win_%s.txt' % n)
        with open(wpath, 'w') as f:
            f.write('\n'.join(sel) + '\n')
        print('== %s offset_ms=%.3f records=%d -> %s' % (n, off, len(sel), wpath))
        print('   ' + ' '.join('%s:%d' % kv for kv in tags.most_common(30)))
        if pat:
            for s in sel:
                if pat.search(s):
                    print('   ' + s[:300])
    return 0


if __name__ == '__main__':
    sys.exit(main())
