#!/usr/bin/env python3
"""round7_listb_desk.py <out.tsv> [run_dir ...]

Desk step of item round7-listb-new-candidates-measured
(D-32CAWMPATH-DIR-REUSE-ROUND7-RANK9-FAILED-WITH-READDIR-AND-LOOKUPS-WHOLE).
For each kept 32/disk/caw/mpath dir_reuse_coherency run directory (default: the
non-recursive glob /mxfs/evidence/run_dir_reuse_coherency_*pool32*), reads every
kernlog_test*.gz and counts, inside the run's own window (first to last
mxfs-DRCph marker of that node), each candidate's marker line, and how many of
those fall inside a verify window (PHASE=wrbar-done .. PHASE=verify-done of a
round on that node).  The run's hostload and verdict come from
data/criteria.runs.jsonl (the row recorded within 90 minutes after the run
directory's start).  VALID = 32 kernel logs present.  'dbg' counts P74-GRANT
lines, a debug-level probe: 0 means debug lines were not kept, so a zero of a
debug-level marker in that run is void.

Markers, with their print level in today's tree:
  lkfail110   'DLM inode lock failed: ... rc=-110'  WARN, not rate-limited (every
              exhausted per-inode acquire budget; 0.75.28: the old code shut the
              requester down here)
  iclfail110  'DLM iclus lock failed: ... rc=-110'  WARN, not rate-limited (the same
              for an inode routed to its cluster lock, mxfs_iclus_lock)
  lkfailoth   either line with another rc (EAGAIN/EDEADLK print at debug only)
  lkwait      P-LKWAIT-LIVE          debug
  holemask    P-DIALLOC-HOLEMASK     debug, ratelimited (0.85.3)
  holepick    P-DIALLOC-HOLEPICK     debug
  incdefer    P346-INCARN-DEFER      debug (0.84.24)
  reusecoord  P346-REUSE-COORD       debug, ratelimited (0.84.24)
  poisonunins P-POISON-UNINSERTED    WARN (0.89.75)
  revokedf    P-REVOKE-DIRECT-FREE   debug (0.89.75)
  unretired   P34H-POISON-UNRETIRED  WARN (0.75.102)
  shutdown    'Shutting down filesystem'
  content     mxfs-drc-CONTENT (a failed content compare)
"""
import glob
import gzip
import json
import os
import re
import sys
from datetime import datetime, timedelta

MARKERS = [
    ('lkfail110', re.compile(r'DLM inode lock failed: ino=\d+ mode=\d+ rc=-110')),
    ('iclfail110', re.compile(r'DLM iclus lock failed: base=\d+ mode=\d+ rc=-110')),
    ('lkfailoth', re.compile(r'DLM (inode|iclus) lock failed: \S+ mode=\d+ rc=-(?!110\b)\d+')),
    ('lkwait', re.compile(r'P-LKWAIT-LIVE')),
    ('holemask', re.compile(r'P-DIALLOC-HOLEMASK')),
    ('holepick', re.compile(r'P-DIALLOC-HOLEPICK')),
    ('incdefer', re.compile(r'P346-INCARN-DEFER')),
    ('reusecoord', re.compile(r'P346-REUSE-COORD')),
    ('poisonunins', re.compile(r'P-POISON-UNINSERTED')),
    ('revokedf', re.compile(r'P-REVOKE-DIRECT-FREE')),
    ('unretired', re.compile(r'P34H-POISON-UNRETIRED')),
    ('shutdown', re.compile(r'Shutting down filesystem')),
    ('content', re.compile(r'mxfs-drc-CONTENT')),
]
DBG = re.compile(r'P74-GRANT')
PH = re.compile(r'mxfs-DRCph r=(\d+) rank=\d+ PHASE=([A-Za-z0-9-]+)')


def jsonl_rows():
    rows = []
    for line in open('/src/mxfs/data/criteria.runs.jsonl', errors='replace'):
        try:
            r = json.loads(line)
        except ValueError:
            continue
        if r.get('config') != '32/disk/caw/mpath' or r.get('row') != 'dir_reuse_coherency':
            continue
        try:
            t = datetime.strptime(r['iso'], '%Y-%m-%dT%H:%M:%SZ')
        except (KeyError, ValueError):
            continue
        m = re.search(r'hostload=([0-9.]+)', r.get('measured', ''))
        rows.append((t, m.group(1) if m else '?', r.get('outcome', '?')))
    return rows


def scan_log(path):
    tot = {k: 0 for k, _ in MARKERS}
    inv = {k: 0 for k, _ in MARKERS}
    dbg = 0
    try:
        lines = gzip.open(path, 'rt', errors='replace').read().splitlines()
    except (OSError, EOFError):
        return None
    idx = [i for i, l in enumerate(lines) if PH.search(l)]
    if not idx:
        return tot, inv, 0, 0
    lo, hi = idx[0], idx[-1]
    in_verify = False
    rounds = set()
    for l in lines[lo:hi + 1]:
        m = PH.search(l)
        if m:
            rounds.add(m.group(1))
            if m.group(2) == 'wrbar-done':
                in_verify = True
            elif m.group(2) == 'verify-done':
                in_verify = False
            continue
        if DBG.search(l):
            dbg += 1
        for k, rx in MARKERS:
            if rx.search(l):
                tot[k] += 1
                if in_verify:
                    inv[k] += 1
    return tot, inv, dbg, len(rounds)


def main():
    out = sys.argv[1]
    dirs = sys.argv[2:] or sorted(glob.glob('/mxfs/evidence/run_dir_reuse_coherency_*pool32*'))
    jr = jsonl_rows()
    keys = [k for k, _ in MARKERS]
    grand = {k: [0, 0] for k in keys}
    grand_dbg_runs = valid_runs = 0
    with open(out, 'w') as fo:
        fo.write('\t'.join(['run', 'hostload', 'outcome', 'nlogs', 'valid', 'rounds_max', 'dbg']
                           + ['%s(tot/inv)' % k for k in keys]) + '\n')
        for d in dirs:
            m = re.search(r'(\d{8}T\d{6}Z)', os.path.basename(d))
            hl, oc = '?', '?'
            if m:
                t0 = datetime.strptime(m.group(1), '%Y%m%dT%H%M%SZ')
                cand = [r for r in jr if t0 <= r[0] <= t0 + timedelta(minutes=90)]
                if cand:
                    hl, oc = min(cand, key=lambda r: r[0])[1:]
            logs = sorted(glob.glob(os.path.join(d, 'kernlog_test*.gz')))
            tot = {k: 0 for k in keys}
            inv = {k: 0 for k in keys}
            dbg = 0
            rmax = 0
            for p in logs:
                r = scan_log(p)
                if r is None:
                    continue
                t, i, g, n = r
                for k in keys:
                    tot[k] += t[k]
                    inv[k] += i[k]
                dbg += g
                rmax = max(rmax, n)
            valid = len(logs) == 32
            valid_runs += valid
            grand_dbg_runs += dbg > 0
            for k in keys:
                grand[k][0] += tot[k]
                grand[k][1] += inv[k]
            fo.write('\t'.join([os.path.basename(d), hl, oc, str(len(logs)), str(int(valid)),
                                str(rmax), str(dbg)]
                               + ['%d/%d' % (tot[k], inv[k]) for k in keys]) + '\n')
    print('runs=%d valid=%d runs_with_debug_lines=%d' % (len(dirs), valid_runs, grand_dbg_runs))
    for k in keys:
        print('  %-12s total=%d in_verify=%d' % (k, grand[k][0], grand[k][1]))


if __name__ == '__main__':
    main()
