#!/usr/bin/env python3
"""What else ran on the rig while a benchmark run was measuring.

    python3 bench/cmpbench/overlap.py <invocation-dir> [workload]

For every run of the invocation (bench/cmpbench/results-*/<track>/<row>/<N>n/<stamp>),
its window is taken from driver.log ("--- HH:MM:SS <wl> run k/n" to the next "---"
line), and every suite-board row run in data/criteria.runs.jsonl whose
[end - elapsed_s, end] interval overlaps that window is listed: the rig's other
work on the same host, which shares its storage target, disks and CPUs.  The
run's own headline metric is printed beside it (bench/cmpbench/report.py).
"""
import datetime as dt
import glob
import json
import os
import re
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(os.path.dirname(HERE))
sys.path.insert(0, HERE)
import report  # noqa: E402

HEAD = {'fio-own': 'seq_write', 'fio-own-buf': 'rand_write_buf', 'fio-shared-overlap': 'measure_write',
        'fio-shared-stripe': 'measure_write', 'md-private': 'stat', 'md-shared': 'stat',
        'tree-untar-rm': 'rm', 'tree-walk': 'find', 'integrity': 'copy'}


def windows(inv):
    day = dt.datetime.strptime(os.path.basename(inv)[:8], '%Y%m%d').replace(tzinfo=dt.timezone.utc)
    marks, prev = [], None
    for line in open(os.path.join(inv, 'driver.log'), errors='replace'):
        m = re.match(r'^--- (\d\d):(\d\d):(\d\d) (.*)', line)
        if not m:
            continue
        t = day.replace(hour=int(m.group(1)), minute=int(m.group(2)), second=int(m.group(3)))
        if prev and t < prev:
            day += dt.timedelta(days=1)
            t += dt.timedelta(days=1)
        prev = t
        marks.append((t, m.group(4)))
    out = []
    for (t, what), nxt in zip(marks, marks[1:]):
        m = re.match(r'(\S+) run (\d+)/\d+', what)
        if m:
            out.append((m.group(1), int(m.group(2)), t, nxt[0]))
    return out


def rig_runs():
    out = []
    for line in open(os.path.join(ROOT, 'data', 'criteria.runs.jsonl'), errors='replace'):
        try:
            d = json.loads(line)
        except ValueError:
            continue
        if not d.get('iso') or not d.get('elapsed_s'):
            continue
        end = dt.datetime.fromisoformat(d['iso'].replace('Z', '+00:00'))
        if end.tzinfo is None:          # the board writes UTC, some records without the suffix
            end = end.replace(tzinfo=dt.timezone.utc)
        out.append((end - dt.timedelta(seconds=float(d['elapsed_s'])), end, d.get('config'), d.get('row')))
    return out


def main():
    inv = sys.argv[1].rstrip('/')
    want = sys.argv[2] if len(sys.argv) > 2 else None
    rig = rig_runs()
    for wl, rep, t0, t1 in windows(inv):
        if want and wl != want:
            continue
        mets = report.metrics(os.path.join(inv, wl, f'r{rep}'), wl)
        k = HEAD.get(wl)
        val = report.fmt(mets[k]['agg']) if k in mets else '-'
        hits = [r for r in rig if r[0] < t1 and r[1] > t0]
        cfgs = sorted({r[2] for r in hits if r[2]})
        busy = sum((min(r[1], t1) - max(r[0], t0)).total_seconds() for r in hits)
        print(f'{wl:18s} r{rep} {t0:%H:%M:%S}-{t1:%H:%M:%S} {k or "":14s} {val:>10s}  '
              f'rig rows overlapping: {len(hits):3d}  row-seconds {busy:7.0f}  {" ".join(cfgs)}')


if __name__ == '__main__':
    main()
