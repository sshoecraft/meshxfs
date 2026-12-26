#!/usr/bin/env python3
"""tests/drc32_iteration_scan.py -- per-iteration evidence for a drc32* lap queue
(D-32CAWMPATH-DIR-REUSE-ROUND7-RANK9-FAILED-WITH-READDIR-AND-LOOKUPS-WHOLE), read from the kept artifacts only.

    tests/drc32_iteration_scan.py <label> <first-lap> <last-lap>
    e.g. tests/drc32_iteration_scan.py drc32h 3 10

For every lap N it reads /mxfs/evidence/lapq_<label>_N.console, finds the six row run dirs it names, and prints:

  ROWS      each row's verdict word and its measured=(...) text, and whether run.sh skipped prep
  CC        crash_consistency exposure: each node's LAST mxfs-CCph phase after the crash row's own rowmark (the
            rowmark is the last 'mxfs-rowmark <runid>' line before that node's 'PHASE=start'), tallied, plus the
            count the queue READ grades on: nodes with PHASE=dropcaches-done and no PHASE=verify-done
            (EXPOSED-VERIFY when >= 16).  NOTE: the last phase is read from the whole kept ring after the mark, so
            it includes phases a node reached after the budget fired and before run.sh's leftover kill.
            Also every mxfs-cc-FAIL / mxfs-cc-COUNT / mxfs-cc-DISCRIM kernel line after the mark.
  DRC       dir_reuse: rank 1's drc-XOVER lines (count; min/max of files, extents, unmapped, filefrag_rc, pairs),
            XOVERLAP lines on every node, mxfs-drc-CONTENT / mxfs-drc-FORENSIC / ROUND_FAIL lines, drc_content_*
            entries, and the P-DSCAN-HELD-EX-SKIP line count (the datascan-skip switch's exposure, ratelimited).
  INTEG     over all six rows' kept kernlogs, lines after each row's first rowmark matching the integrity patterns
            ('corrupt' lines carrying 'corrupt=0', and call-trace frames naming a *corrupt* function, are not counted).

Raw counts only; the grading against the queue's READ is the caller's.
"""
import gzip
import os
import re
import sys

EV = '/mxfs/evidence'
INTEG = {
    'BUG:': re.compile(r'BUG:'),
    'Oops': re.compile(r'Oops'),
    'blocked': re.compile(r'blocked for more than'),
    'internal_error': re.compile(r'Internal error'),
    'gpf': re.compile(r'general protection'),
    'soft_lockup': re.compile(r'soft lockup'),
    'shutdown': re.compile(r'Shutting down filesystem|forced shutdown|xfs_do_force_shutdown'),
    'metadata_corruption': re.compile(r'Metadata corruption|Corruption (detected|of in-memory)'),
    'corrupt': re.compile(r'corrupt'),
    'table_full': re.compile(r'table full'),
}
# A call-trace frame ('  ? slot_appears_corrupt+0x4c/0x70 [mxfs]') names a function, not a corruption: lapq_drc32k
# lap 7 counted corrupt=6 from one P36-EXH-STACK diagnostic dump whose stale frames include slot_appears_corrupt.
# The dump itself is graded by the patterns that name a fault (BUG:, blocked for more than, ...), not by its frames.
STACK_FRAME = re.compile(r'\]\s+(\?\s+)?[\w.]+\+0x[0-9a-f]+/0x[0-9a-f]+')


def kernlogs(d):
    try:
        names = sorted(n for n in os.listdir(d) if n.startswith('kernlog_') and n.endswith('.gz'))
    except OSError:
        return []
    return [os.path.join(d, n) for n in names]


def lines(path):
    try:
        with gzip.open(path, 'rt', errors='replace') as f:
            return f.read().splitlines()
    except OSError:
        return []


def after_first_mark(ls, rid):
    for i, ln in enumerate(ls):
        if 'mxfs-rowmark ' + rid in ln:
            return ls[i:]
    return None


def scan_cc(d, rid):
    last = {}
    tally = {}
    exposed = 0
    cc_lines = []
    nomark = []
    for p in kernlogs(d):
        node = os.path.basename(p)[len('kernlog_'):-3]
        ls = lines(p)
        start = None
        for i, ln in enumerate(ls):
            if 'mxfs-CCph rank=' in ln and 'PHASE=start' in ln:
                start = i
        mark = None
        if start is not None:
            for i in range(start, -1, -1):
                if 'mxfs-rowmark ' + rid in ls[i]:
                    mark = i
                    break
        if mark is None:
            nomark.append(node)
            continue
        seg = ls[mark:]
        phases = re.findall(r'mxfs-CCph rank=\d+ PHASE=([a-z0-9-]+)', '\n'.join(seg))
        lp = phases[-1] if phases else 'none'
        last[node] = lp
        tally[lp] = tally.get(lp, 0) + 1
        if 'dropcaches-done' in phases and 'verify-done' not in phases:
            exposed += 1
        cc_lines += ['%s: %s' % (node, ln) for ln in seg if re.search(r'mxfs-cc-(FAIL|COUNT|DISCRIM)', ln)]
    return tally, exposed, cc_lines, nomark


def scan_drc(d, rid):
    out = {}
    raw = os.path.join(d, 'test1.raw')
    xo = []
    try:
        with open(raw, errors='replace') as f:
            xo = [ln for ln in f if 'drc-XOVER' in ln]
    except OSError:
        pass
    out['xover_lines'] = len(xo)
    for k in ('files', 'extents', 'unmapped', 'filefrag_rc', 'pairs'):
        vals = [int(m) for ln in xo for m in re.findall(r'\b%s=(-?\d+)' % k, ln)]
        out[k] = (min(vals), max(vals)) if vals else None
    out['xover_example'] = xo[0].strip()[:300] if xo else None
    xoverlap = 0
    content = []
    for n in sorted(os.listdir(d)):
        p = os.path.join(d, n)
        if n.startswith('drc_content_'):
            content.append('DIR ' + n)
        if os.path.isfile(p) and not n.endswith('.gz'):
            try:
                with open(p, errors='replace') as f:
                    for ln in f:
                        if 'XOVERLAP' in ln:
                            xoverlap += 1
                        if re.search(r'mxfs-drc-(CONTENT|FORENSIC)|ROUND_FAIL', ln):
                            content.append('%s: %s' % (n, ln.strip()[:300]))
            except OSError:
                pass
    out['xoverlap'] = xoverlap
    out['content'] = content
    skip = 0
    for p in kernlogs(d):
        seg = after_first_mark(lines(p), rid) or []
        skip += sum(1 for ln in seg if 'P-DSCAN-HELD-EX-SKIP' in ln)
    out['dscan_skip_lines'] = skip
    return out


def scan_integ(dirs, rid):
    counts = {k: 0 for k in INTEG}
    ex = {k: [] for k in INTEG}
    nomark = 0
    for d in dirs:
        for p in kernlogs(d):
            seg = after_first_mark(lines(p), rid)
            if seg is None:
                nomark += 1
                continue
            for ln in seg:
                for k, rx in INTEG.items():
                    if rx.search(ln):
                        if k == 'corrupt' and ('corrupt=0' in ln or STACK_FRAME.search(ln)):
                            continue
                        counts[k] += 1
                        if len(ex[k]) < 3:
                            ex[k].append('%s/%s: %s' % (os.path.basename(d), os.path.basename(p), ln[:240]))
    return counts, ex, nomark


def main():
    label, a, b = sys.argv[1], int(sys.argv[2]), int(sys.argv[3])
    for lap in range(a, b + 1):
        con = os.path.join(EV, 'lapq_%s_%d.console' % (label, lap))
        try:
            text = open(con, errors='replace').read()
        except OSError:
            print('== lap %d: no console' % lap)
            continue
        dirs = re.findall(r'logs: (/mxfs/evidence/run_[^\s]+)', text)
        rows = re.findall(r'^\s+(PASS|FAIL|FLAKY|SKIP)\s+(\S+)\s+\((.*)\)\s*(\[[^\]]*\])?', text, re.M)
        print('== lap %d (%s)' % (lap, con))
        print('  prep: %s' % ('skipped' if 'skipping prep' in text else 'NOT SKIPPED (or no line)'))
        for verdict, row, meas, wall in rows:
            print('  ROW %s %s %s %s' % (verdict, row, wall or '', meas[:200]))
        rid = None
        for d in dirs:
            m = re.search(r'_(\d{8}T\d{6}Z-[^/]+)$', d)
            if m:
                rid = m.group(1)
        if not rid:
            print('  no run id')
            continue
        ccd = [d for d in dirs if '/run_crash_consistency_' in d]
        drd = [d for d in dirs if '/run_dir_reuse_coherency_' in d]
        if ccd:
            tally, exposed, cc_lines, nomark = scan_cc(ccd[0], rid)
            print('  CC last-phase tally: %s' % ' '.join('%s=%d' % kv for kv in sorted(tally.items())))
            print('  CC dropcaches-done-without-verify-done: %d (EXPOSED-VERIFY needs >= 16)  nomark=%s' %
                  (exposed, ','.join(nomark) or '-'))
            print('  CC fail/count/discrim lines: %d' % len(cc_lines))
            for ln in cc_lines[:5]:
                print('    ' + ln[:300])
        if drd:
            o = scan_drc(drd[0], rid)
            print('  DRC xover_lines=%d files=%s extents=%s unmapped=%s filefrag_rc=%s pairs=%s xoverlap=%d dscan_skip_lines=%d' %
                  (o['xover_lines'], o['files'], o['extents'], o['unmapped'], o['filefrag_rc'], o['pairs'],
                   o['xoverlap'], o['dscan_skip_lines']))
            print('  DRC xover example: %s' % o['xover_example'])
            print('  DRC content/forensic/round_fail: %d' % len(o['content']))
            for ln in o['content'][:5]:
                print('    ' + ln)
        counts, ex, nomark = scan_integ(dirs, rid)
        nz = {k: v for k, v in counts.items() if v}
        print('  INTEG nonzero: %s  (kernlogs without the run mark: %d)' %
              (' '.join('%s=%d' % kv for kv in nz.items()) or 'none', nomark))
        for k in nz:
            for ln in ex[k]:
                print('    %s: %s' % (k, ln))


if __name__ == '__main__':
    main()
