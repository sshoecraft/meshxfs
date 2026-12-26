#!/usr/bin/env python3
"""evidence_census.py -- what holds the space in /mxfs/evidence, by producer and by date, in slices.

WHY.  /mxfs is the lab host's sda: every pool LUN, every guest root image and the evidence tree share it, and when it
fills the preflight refuses every fleet run (D-RIG-EVIDENCE-DISK-MXFS-AT-17G-FREE-NO-RETENTION-BOUND-STORM-LAPS-ABORT).
Deciding what to compress or remove needs a census, and a walk of the tree saturates sda and voids every lap running
beside it (D-RIG-SESSION-RECURSIVE-READ-OF-THE-EVIDENCE-TREE-SATURATES-SDA-UNDER-LAPS).  So the walk runs as a host
loader, one slice of the top-level entries per invocation, each under tests/lib/host_load_lock.sh exclusive with its own
stated hold (other lanes get their turns between slices), at idle I/O priority (the caller's ionice -c3), and its result
is kept as one file so nobody walks the tree twice.

Usage:
    tools/evidence_census.py walk --slice K/N --out FILE [--root /mxfs/evidence]
        Appends one TSV line per top-level entry of slice K of N (entries sorted by name):
        name <TAB> bytes on disk (st_blocks x 512) <TAB> files <TAB> newest mtime day (UTC) <TAB> producer
        and a final '# slice K/N entries=<n> wall_s=<s>' line.
    tools/evidence_census.py summary FILE [--top N]
        Totals by producer, by newest day, and the N largest entries; says which slices are present.

The producer is read from the entry's name: lapq_<label>_<n>.console -> 'lapq.console', a run directory
'<UTC stamp>_<kind>_...' -> its kind, 'run_<row>_<stamp>-pool-...' -> 'run_<row>', otherwise its first word.
"""
from __future__ import annotations

import os
import re
import sys
import time
from collections import defaultdict

STAMP = re.compile(r'^\d{8}T\d{6}Z_([A-Za-z0-9]+)')
LAPQ = re.compile(r'^lapq_.+?\.([A-Za-z0-9]+)(\.gz)?$')
RUNROW = re.compile(r'^run_([a-z0-9_]+?)_\d{8}T\d{6}Z')


def producer(name: str) -> str:
    m = LAPQ.match(name)
    if m:
        return 'lapq.' + m.group(1) + (m.group(2) or '')
    m = STAMP.match(name)
    if m:
        return m.group(1)
    m = RUNROW.match(name)
    if m:
        return 'run_' + m.group(1)
    w = re.split(r'[_.\-]', name, maxsplit=1)[0]
    return w or name


def size_of(path: str) -> tuple[int, int, float]:
    try:
        st = os.lstat(path)
    except OSError:
        return 0, 0, 0.0
    if not os.path.isdir(path) or os.path.islink(path):
        return st.st_blocks * 512, 1, st.st_mtime
    total, files, newest = 0, 0, st.st_mtime
    for dirpath, dirs, names in os.walk(path):
        for n in names + dirs:
            try:
                s = os.lstat(os.path.join(dirpath, n))
            except OSError:
                continue
            total += s.st_blocks * 512
            files += 1
            if s.st_mtime > newest:
                newest = s.st_mtime
    return total, files, newest


def walk(argv: list[str]) -> int:
    root, k, n, out = '/mxfs/evidence', None, None, None
    i = 0
    while i < len(argv):
        if argv[i] == '--slice':
            k, n = (int(x) for x in argv[i + 1].split('/'))
            i += 2
        elif argv[i] == '--out':
            out = argv[i + 1]
            i += 2
        elif argv[i] == '--root':
            root = argv[i + 1]
            i += 2
        else:
            print(f'evidence_census: unknown argument {argv[i]}', file=sys.stderr)
            return 2
    if k is None or out is None or not (1 <= k <= n):
        print('usage: evidence_census.py walk --slice K/N --out FILE [--root DIR]', file=sys.stderr)
        return 2
    t0 = time.time()
    names = sorted(os.listdir(root))
    per = (len(names) + n - 1) // n
    mine = names[(k - 1) * per:k * per]
    lines = []
    for name in mine:
        b, f, m = size_of(os.path.join(root, name))
        day = time.strftime('%Y-%m-%d', time.gmtime(m)) if m else '-'
        lines.append(f'{name}\t{b}\t{f}\t{day}\t{producer(name)}\n')
    with open(out, 'a') as fh:
        fh.writelines(lines)
        fh.write(f'# slice {k}/{n} entries={len(mine)} of={len(names)} wall_s={time.time() - t0:.0f}\n')
    print(f'CENSUS slice {k}/{n} entries={len(mine)} wall_s={time.time() - t0:.0f} out={out}')
    return 0


def summary(argv: list[str]) -> int:
    path, top = argv[0], 30
    if '--top' in argv:
        top = int(argv[argv.index('--top') + 1])
    byp: dict[str, list[int]] = defaultdict(lambda: [0, 0, 0])
    byday: dict[str, int] = defaultdict(int)
    rows, slices, total = [], [], 0
    with open(path) as fh:
        for line in fh:
            if line.startswith('# slice'):
                slices.append(line.split()[2])
                continue
            parts = line.rstrip('\n').split('\t')
            if len(parts) != 5:
                continue
            name, b, f, day, prod = parts[0], int(parts[1]), int(parts[2]), parts[3], parts[4]
            byp[prod][0] += b
            byp[prod][1] += 1
            byp[prod][2] += f
            byday[day] += b
            rows.append((b, name, day, prod))
            total += b
    g = 1024 ** 3
    print(f'SUMMARY slices={",".join(slices)} entries={len(rows)} total_gib={total / g:.1f}')
    print('BY PRODUCER (GiB, entries, files)')
    for prod, (b, e, f) in sorted(byp.items(), key=lambda x: -x[1][0])[:top]:
        print(f'  {b / g:9.1f}  {e:6d}  {f:9d}  {prod}')
    print('BY NEWEST DAY (GiB)')
    for day in sorted(byday):
        if byday[day] >= g // 10:
            print(f'  {day}  {byday[day] / g:8.1f}')
    print(f'LARGEST {top} ENTRIES (GiB)')
    for b, name, day, prod in sorted(rows, reverse=True)[:top]:
        print(f'  {b / g:8.2f}  {day}  {prod:20s}  {name}')
    return 0


def main() -> int:
    if len(sys.argv) < 2 or sys.argv[1] not in ('walk', 'summary'):
        print(__doc__)
        return 2
    return walk(sys.argv[2:]) if sys.argv[1] == 'walk' else summary(sys.argv[2:])


if __name__ == '__main__':
    sys.exit(main())
