#!/usr/bin/env python3
"""soak_slow_ops.py — line up the slow-operation stacks an integ-soak run kept on every node.

  tools/soak_slow_ops.py <run dir> [min_s]          each wait of the whole cluster past min_s (10): per
                                                     node, what its slow operation was blocked in, second by second
Reads slow_ops.<node>.txt (integrity/node/stampio.py watch_ops).  An operation's stack is reduced to
one class: DIR (waiting for an inode's cluster lock), AG (waiting for an allocation group's), or its
top two frames.  A node that is not in DIR during a cluster-wide wait is the one to look at.
"""
import glob
import os
import re
import sys
from datetime import datetime, timezone


def klass(st):
    s = [re.sub(r"\+0x.*", "", f).strip() for f in st.split(" < ") if f.strip()]
    if not s:
        return "running"
    if any(f.startswith("mxfs_ag_dlm_lock") for f in s):
        ops = [f for f in s if f.startswith(("xfs_dialloc", "xfs_free_ag", "xfs_alloc_", "xfs_iunlink", "xfs_ifree", "xfs_inactive", "xfs_difree", "xfs_read_ag", "xfs_dir_", "xfs_create", "xfs_rename", "xfs_remove", "xfs_droplink"))]
        return "AG:" + "<".join(ops[:3] + ops[-1:])
    if any(f.startswith(("caw_wait_for_grant", "mxfs_dlm_caw_lock")) for f in s):
        ops = [f for f in s if f.startswith(("xfs_lookup", "xfs_rename", "xfs_remove", "xfs_create", "xfs_trans_alloc_dir", "xfs_file_open", "xfs_file_", "xfs_lock_", "mxfs_lock_", "xfs_dir_"))]
        return "INO:" + "<".join(ops[:3])
    return "<".join(s[:3])


def main():
    run = sys.argv[1]
    lim = float(sys.argv[2]) if len(sys.argv) > 2 else 10
    rows = []
    for path in sorted(glob.glob(os.path.join(run, "slow_ops.*.txt"))):
        node, t, op = os.path.basename(path).split(".")[1], 0, None
        for ln in open(path, errors="replace"):
            if ln.startswith("SLOW_OP"):
                t = datetime.strptime(ln.split("utc=")[1].strip(), "%Y-%m-%dT%H:%M:%SZ").replace(tzinfo=timezone.utc).timestamp()
                op = None
            elif ln.startswith("  OP "):
                m = re.search(r"tid=(\d+) age_s=([\d.]+) (.*)", ln)
                op = (float(m.group(2)), m.group(3))
            elif ln.startswith("  KT "):
                op = ("KT", ln.split(None, 1)[1].strip())
            elif op and ln.strip():
                if op[0] != "KT" and "counter" not in op[1]:
                    rows.append((t, node, op[0], op[1], klass(ln.strip())))
                op = None
    big = sorted({round(t - a) for t, _, a, _, _ in rows if a >= lim})
    last = -99
    for s in big:
        if s - last < 15:
            continue
        last = s
        ev = sorted(r for r in rows if s - 2 <= r[0] - r[2] and r[0] - r[2] <= s + 60 and s <= r[0] <= s + 75)
        print("=== wait starting %s" % datetime.fromtimestamp(s, timezone.utc).strftime("%H:%M:%S"))
        seen = {}
        for t, node, age, what, k in ev:
            if seen.get(node) != (k, what):
                seen[node] = (k, what)
                print("  +%3ds %s age=%4.1f %-28s %s" % (t - s, node, age, re.sub(r"/\S*/", "", what)[:28], k[:200]))


main()
