#!/bin/bash
# tests/transctx_punt_sample.sh -- one sample, on every pool node, of the counters and kernel-log lines that grade
# the trans_ctx_dirty_punt A/B (D-CLEAN-TRANS-DEFERRED-BAST-DRAIN-RUNS-WRITEBACK-UNDER-JOURNAL-INFO-WARN), for a lap
# line between run.sh iterations.
#
#   tests/transctx_punt_sample.sh <tag>            sample (nodes from MXFS_POOL_NODES, which lap_queue.sh exports)
#   tests/transctx_punt_sample.sh --mark <tag>     write 'mxfs-TCDP-MARK <tag>' into every node's kernel log
#
# WHY.  The defect is a deferred inode release drained inside its own still-current transaction (the clean-trans
# ABBA pre-wait in mxfs_ag_dlm_lock_once) on an inode with dirty page cache: xfs_vm_writepages refuses the writeback
# with a WARN_ON_ONCE, the invalidate meets the dirty folio and the release aborts into the dwork re-arm.  The
# WARNING prints once per module load per node, so it cannot count exposure; the module counts every such drain at
# both settings of the switch (trans_ctx_dirty_punt_n when handed to the dwork, trans_ctx_dirty_inline_n when drained
# inline -- the control), reset by each prep's module load.  The kernel log of a node keeps every earlier module
# load of the same boot, so the log counts below cover only the lines after the newest mark: write the mark right
# after an arm's prep, and an arm's sample sees that arm alone.
#
# Output: one line per node 'NODE <n> rc=<ssh rc> srcversion=<v> mounted=<0|1> knob=<v> punt_n=<v> inline_n=<v>
# marked=<0|1> warn=<n> invfail=<n> punt_lines=<n> inline_lines=<n>' and a final 'SUM' line over the nodes that
# answered; every line also goes to /mxfs/evidence/tcdp_<tag>.txt.  warn counts the xfs_aops.c:1549 WARNING lines,
# invfail the P-D512-REL-DRAIN-INVFAIL lines (any release whose invalidate failed, not only this path's).  A node
# that did not answer is named, never folded into the sum; marked=0 means the counts span the whole boot.
set -u
mark=0
if [ "${1:-}" = --mark ]; then mark=1; shift; fi
tag=${1:?usage: transctx_punt_sample.sh [--mark] <tag>}
nodes=${MXFS_POOL_NODES:-}
[ -n "$nodes" ] || { echo "transctx_punt_sample: MXFS_POOL_NODES is empty (run from a lap line)"; exit 2; }
nodes=${nodes//,/ }
out=/mxfs/evidence/tcdp_${tag}.txt
REPO=$(cd "$(dirname "$0")/.." && pwd)

if [ "$mark" = 1 ]; then
    CMD="echo 'mxfs-TCDP-MARK $tag' > /dev/kmsg && echo marked=1"
else
    CMD='p=/sys/module/mxfs/parameters; r(){ cat $p/$1 2>/dev/null || echo none; }; printf "srcversion=%s mounted=%s knob=%s punt_n=%s inline_n=%s " "$(cat /sys/module/mxfs/srcversion 2>/dev/null || echo none)" "$(mountpoint -q /mnt/shared && echo 1 || echo 0)" "$(r trans_ctx_dirty_punt)" "$(r trans_ctx_dirty_punt_n)" "$(r trans_ctx_dirty_inline_n)"; dmesg 2>/dev/null | awk "/mxfs-TCDP-MARK/{m=1;w=0;f=0;pl=0;il=0} /xfs_aops.c:1549/{w++} /P-D512-REL-DRAIN-INVFAIL/{f++} /P-TRANSCTX-DIRTY-PUNT/{pl++} /P-TRANSCTX-DIRTY-INLINE/{il++} END{printf \"marked=%d warn=%d invfail=%d punt_lines=%d inline_lines=%d\n\", m, w, f, pl, il}"'
fi

tmpd=$(mktemp -d)
for n in $nodes; do
    ( timeout 20 "$REPO/tools/mxfs_sshpass.sh" "$n" "$CMD" < /dev/null > "$tmpd/$n.out" 2>&1; echo $? > "$tmpd/$n.rc" ) &
done
wait
{
    echo "SAMPLE tag=$tag mark=$mark $(date -u +%Y-%m-%dT%H:%M:%SZ) nodes=$(echo $nodes | wc -w)"
    for n in $nodes; do
        rc=$(cat "$tmpd/$n.rc" 2>/dev/null || echo none)
        line=$(grep -a -E '(^| )(srcversion|marked)=' "$tmpd/$n.out" 2>/dev/null | tail -1)
        echo "NODE $n rc=$rc ${line:-unread}"
    done
} > "$tmpd/all"
python3 - "$tmpd/all" >> "$tmpd/all" <<'EOF'
import sys, re
sums = {}; answered = 0; unread = []
for ln in open(sys.argv[1]):
    if not ln.startswith('NODE '):
        continue
    f = ln.split()
    if 'unread' in f or not any(x.startswith(('srcversion=', 'marked=')) for x in f):
        unread.append(f[1]); continue
    answered += 1
    for kv in f[3:]:
        k, _, v = kv.partition('=')
        if k in ('srcversion', 'mounted', 'knob'):
            sums.setdefault(k, set()).add(v); continue
        if re.fullmatch(r'-?\d+', v):
            sums[k] = sums.get(k, 0) + int(v)
            if k in ('warn', 'inline_n', 'punt_n') and int(v) > 0:
                sums.setdefault(k + '_nodes', 0); sums[k + '_nodes'] += 1
        else:
            sums.setdefault(k + '_none', 0); sums[k + '_none'] += 1
parts = []
for k, v in sums.items():
    parts.append('%s=%s' % (k, ','.join(sorted(v)) if isinstance(v, set) else v))
print('SUM answered=%d unread=%s %s' % (answered, ','.join(unread) or '-', ' '.join(parts)))
EOF
tee -a "$out" < "$tmpd/all"
grep -q '^SUM answered=0 ' "$tmpd/all" && exit 1
exit 0
