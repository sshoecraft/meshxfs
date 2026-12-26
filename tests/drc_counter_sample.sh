#!/bin/bash
# tests/drc_counter_sample.sh -- one sample of the dir_reuse candidate-mechanism counters on every pool node, for a
# lap line between run.sh iterations (D-32CAWMPATH-DIR-REUSE-ROUND7-RANK9-FAILED-WITH-READDIR-AND-LOOKUPS-WHOLE).
#
#   tests/drc_counter_sample.sh <tag>          nodes from MXFS_POOL_NODES (lap_queue.sh exports it)
#
# WHY.  run.sh's rows keep kernel logs but no module counters, and the probes that would show a candidate's exposure
# are ratelimited or dynamic-debug only.  The counters below are module parameters, cumulative since the module's
# load; in a lap that preps once and runs every later iteration on the same load, the sample after iteration N is
# the exposure of iterations 1..N.  A row that re-preps reloads the module and resets them, so the sample records
# the module's srcversion and the mount's presence beside the numbers.
#
# What each counter is (same names and meanings as tests/dir_reuse_path_flap.sh CNT_CMD):
#   sz_above / sz_sever      reloads of a regular file whose VFS size was above the platter's (R2, data/size at read)
#   stale_total / btree_audits / unlogged_ext / unlogged_btree   inode-flush fork audit (R6, stale unlogged fork)
#   reload_protect           reloads that kept a cluster buffer with uncheckpointed co-resident changes (R6 precondition)
#   slot_refreshed / slot_skipped / slot_stale_tracked / slot_stale_written   kept-slot refresh (R6's second guard)
#   flip_reg / flip_regshell / flip_open   regular-file recycles the pre-0.89.76 generation order decides otherwise (R3)
#   force_poison             dbg recycle-force-poison takes (must be 0: no test injector in a dir_reuse lap)
#   dscan_skip / gg_refresh  the two CAW directory switches as the module reads them (both 0 = the control path)
#   land                     reg_release_land as the module reads it (D-A-REGULAR-FILE-S-EX-RELEASE-CAN-FINISH-WITH)
#   rel_undurable / rel_landed / rel_land_wedge   regular-file EX release drains whose 8 core flushes failed with the
#                            core in the AIL / of those, landed by reg_release_land bit 1 / wedged instead (non-durable
#                            releases = rel_undurable - rel_landed)
#   merge_own / blind_inrel  merge overlays of a file's own newer core inside its release / regular files discharged
#                            clean over a merged-away image inside their release (P241 CLEAN DETACH)
#
# Output: one line per node 'NODE <n> rc=<ssh rc> srcversion=<v> mounted=<0|1> <name>=<value> ...' and a final
# 'SUM' line over the nodes that answered; every line also goes to /mxfs/evidence/drc_counters_<tag>.txt.
# Per-node files and exit codes are kept so a node that did not answer is named, never folded into the sum.
set -u
tag=${1:?usage: drc_counter_sample.sh <tag>}
nodes=${MXFS_POOL_NODES:-}
[ -n "$nodes" ] || { echo "drc_counter_sample: MXFS_POOL_NODES is empty (run from a lap line)"; exit 2; }
nodes=${nodes//,/ }
out=/mxfs/evidence/drc_counters_${tag}.txt
REPO=$(cd "$(dirname "$0")/.." && pwd)

CNT='p=/sys/module/mxfs/parameters; printf "srcversion=%s mounted=%s " "$(cat /sys/module/mxfs/srcversion 2>/dev/null || echo none)" "$(mountpoint -q /mnt/shared && echo 1 || echo 0)"; for c in reload_size_above_disk:sz_above reload_size_sever_seen:sz_sever iflush_fork_stale_total:stale_total iflush_fork_btree_audits:btree_audits iflush_fork_unlogged_ext:unlogged_ext iflush_fork_unlogged_btree:unlogged_btree reload_protect_total:reload_protect kept_slot_whole_refreshed:slot_refreshed kept_slot_whole_skipped:slot_skipped kept_slot_stale_tracked:slot_stale_tracked kept_slot_stale_written:slot_stale_written recycle_gen_flip_reg:flip_reg recycle_gen_flip_regshell:flip_regshell ring_gen_flip_open:flip_open recycle_force_poison_n:force_poison dir_dscan_skip_held_ex:dscan_skip dir_gg_refresh_caw_epoch:gg_refresh reg_release_land:land reg_rel_undurable:rel_undurable reg_rel_land_retried:rel_landed reg_rel_land_wedge:rel_land_wedge reg_merge_own_seen:merge_own reg_blind_discharge:blind_inrel; do v=$(cat $p/${c%%:*} 2>/dev/null) || v=none; printf "%s=%s " ${c#*:} "${v:-none}"; done; echo'

tmpd=$(mktemp -d)
for n in $nodes; do
    ( timeout 20 "$REPO/tools/mxfs_sshpass.sh" "$n" "$CNT" < /dev/null > "$tmpd/$n.out" 2>&1; echo $? > "$tmpd/$n.rc" ) &
done
wait
{
    echo "SAMPLE tag=$tag $(date -u +%Y-%m-%dT%H:%M:%SZ) nodes=$(echo $nodes | wc -w)"
    for n in $nodes; do
        rc=$(cat "$tmpd/$n.rc" 2>/dev/null || echo none)
        line=$(grep -a -E '(^| )srcversion=' "$tmpd/$n.out" 2>/dev/null | tail -1)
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
    if 'unread' in f or not any(x.startswith('srcversion=') for x in f):
        unread.append(f[1]); continue
    answered += 1
    for kv in f[3:]:
        k, _, v = kv.partition('=')
        if k in ('srcversion', 'mounted', 'dscan_skip', 'gg_refresh', 'land'):
            sums.setdefault(k, set()).add(v); continue
        if re.fullmatch(r'-?\d+', v):
            sums[k] = sums.get(k, 0) + int(v)
        else:
            sums.setdefault(k + '_none', 0); sums[k + '_none'] += 1
parts = []
for k, v in sums.items():
    parts.append('%s=%s' % (k, ','.join(sorted(v)) if isinstance(v, set) else v))
print('SUM answered=%d unread=%s %s' % (answered, ','.join(unread) or '-', ' '.join(parts)))
EOF
cat "$tmpd/all" | tee -a "$out"
grep -q '^SUM answered=0 ' "$tmpd/all" && exit 1
exit 0
