#!/usr/bin/env python3
"""r7_census_sum.py <console> [<console> ...]

Totals the r7_census counters (xfs/xfs_mxfs_dir_evict.c) across nodes for each
tests/dir_reuse_path_flap.sh console given, from its 'fork audit counters:' line
(one 'node:name=value,...' field per node; a '(sampled)' suffix marks the last
sample taken while the module was loaded).  Prints, per console, the row's
verdict line, the number of nodes read, the nodes with no reading, the switch
values seen, and every r7_ counter summed.  Counters are only summed from nodes
that report a numeric value; a node reading 'none' or 'unread' is listed.
"""
import re
import sys

# switch readings carried among the r7_ fields: reported as values seen, never summed
SWITCHES = {'r7_ocs'}


def one(path):
    text = open(path, errors='replace').read()
    m = None
    for line in text.splitlines():
        if 'fork audit counters:' in line:
            m = line
    row = [l for l in text.splitlines() if re.match(r'^\s*(PASS|FAIL|FLAKY|SKIP)\s+dir_reuse_coherency', l)]
    res = [l for l in text.splitlines() if l.startswith('RESULT:')]
    print('==', path)
    print('  row:', (row[-1].strip()[:200] if row else 'none'))
    print('  result:', (res[-1][:200] if res else 'none'))
    if not m:
        print('  no fork audit counters line')
        return
    fields = m.split('fork audit counters:', 1)[1].split()
    sums, sw, ocs, unread = {}, {}, {}, []
    for f in fields:
        node, _, kv = f.partition(':')
        sampled = kv.endswith('(sampled)')
        kv = kv.replace('(sampled)', '')
        vals = dict(p.split('=', 1) for p in kv.split(',') if '=' in p)
        if not any(k.startswith('r7') for k in vals) or vals.get('r7') in (None, 'none'):
            unread.append(node)
            continue
        sw[vals['r7']] = sw.get(vals['r7'], 0) + 1
        o = vals.get('r7_ocs', 'none')
        ocs[o] = ocs.get(o, 0) + 1
        for k, v in vals.items():
            if k in SWITCHES:
                continue
            if k.startswith('r7_') and v.lstrip('-').isdigit():
                sums[k] = sums.get(k, 0) + int(v)
    print('  nodes: %d read, unread=%s, r7_census values seen=%s, '
          'inode_cluster_owned_skip values seen=%s' %
          (len(fields) - len(unread), unread or 'none', sw, ocs))
    for k in sorted(sums):
        print('  %-16s %d' % (k, sums[k]))


for p in sys.argv[1:]:
    one(p)
