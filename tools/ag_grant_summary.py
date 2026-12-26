#!/usr/bin/env python3
"""How a 16-node devtree run spent its AG lock grants, and how long its copies and stalls were.

  ag_grant_summary.py <run dir>/devtree/r1 [more run dirs...]

Needs a run made with dbg_ag_grant_trace=1 (integrity/queues/devtree_ag_ab.sh).  Per run it prints
  COPY    each phase's wall over the nodes that finished it, and how many did not (rc other than 0)
  STALL   the longest operation on any node and the stalls the watcher counted
  GRANTS  fresh AG grants, blocking and not, and how many belong to a sweep: four or more blocking
          grants in a row by one task, each AG 1-3 above the last and under 1 s after it
  SPILL   where each node's overflow allocations went (P-AG-SPILL-HOME), if the build has it
The trace prints at most 20,000 grants a node in builds before ag_spill_home and 100,000 since, so
a node at that count is a floor.
"""
import collections
import glob
import os
import re
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import ag_stall_timeline as timeline


def copies(run):
    phases = collections.defaultdict(list)
    pat = re.compile(r'COPY (\S+) tree=(\S+) node=(\S+) rc=(\d+) s=([\d.]+)')
    text = open(os.path.join(run, 'workload.log'), errors='replace').read()
    for phase, tree, node, rc, secs in set(pat.findall(text)):
        phases[(phase, tree)].append((int(rc), float(secs)))
    for key, rows in sorted(phases.items()):
        good = sorted(s for rc, s in rows if rc == 0)
        wall = 's=%.0f-%.0f median %.0f' % (good[0], good[-1], good[len(good) // 2]) if good else 'none'
        print('COPY   %-10s %-10s finished=%d failed=%d %s' % (*key, len(good), len(rows) - len(good), wall))


def stalls(run):
    longest, count, nodes = (0.0, ''), 0, 0
    for path in glob.glob(os.path.join(run, 'opwatch.*')):
        node = path.rsplit('.', 1)[1]
        for m in re.finditer(r'^OPWATCH samples=.*?stalls=(\d+) longest_s=([\d.]+)',
                             open(path, errors='replace').read(), re.M):
            nodes += 1
            count += int(m[1])
            longest = max(longest, (float(m[2]), node))
    print('STALL  nodes=%d stalls=%d longest_s=%.1f on %s' % (nodes, count, *longest))


def grants(run):
    total = collections.Counter()
    sweeps = collections.Counter()
    in_sweeps = most = 0
    homes = {}
    for node, lines in sorted(timeline.load(run).items()):
        last, start, length, seen = {}, {}, collections.Counter(), 0
        for t, s in lines:
            if 'P-AG-SPILL-HOME' in s:
                homes.setdefault(node, []).append(timeline.num('ag', s))
            if 'P-AG-FRESH-GRANT' not in s:
                continue
            seen += 1
            nonblock = timeline.num('nonblock', s)
            total[nonblock] += 1
            if nonblock:
                continue
            ag, pid = timeline.num('ag', s), re.search(r'pid=(\d+)', s)[1]
            if pid in last and 1 <= ag - last[pid][0] <= 3 and t - last[pid][1] < 1:
                length[pid] += 1
            else:
                if length[pid] >= 3:
                    in_sweeps += length[pid] + 1
                    sweeps[node] += 1
                start[pid], length[pid] = ag, 0
            last[pid] = (ag, t)
        most = max(most, seen)
    print('GRANTS total=%d blocking=%d nonblock=%d most_on_a_node=%d in_sweeps=%d sweeps=%d'
          % (sum(total.values()), total[0], total[1], most, in_sweeps, sum(sweeps.values())))
    for node, ags in sorted(homes.items()):
        print('SPILL  %-7s moves=%d ags=%s' % (node, len(ags), ags[:12]))


def main():
    if len(sys.argv) < 2 or sys.argv[1] in ('-h', '--help'):
        sys.exit(__doc__)
    for run in sys.argv[1:]:
        print('==', run)
        copies(run)
        stalls(run)
        grants(run)


main()
