#!/bin/bash
# tree_pace_lap.sh -- the comparison benchmark's kernel-tree workload on a freshly formed rig pair.
#
# The 0.90.134 comparison benchmark's MeshXFS rows finished their tree workloads DNF: two nodes
# each extracting linux-6.8 (83,411 files) into their own directory under one shared parent did
# not finish in 450 s (XFS 1 node: 9.3 s).  This lap runs that same workload -- the benchmark's
# own bench/cmpbench/wl/tree.sh, at the benchmark's own bound (CB_BOUND=1200: untar and rm 450 s
# each, the cross-node counts 90 s each) -- on a pair formed by run.sh, so a module change can be
# measured against it without a whole benchmark row.
#
# The VMs are held (vmhold_take) for the lap's life: wl/tree.sh runs outside run.sh, and the
# pool's release shuts a VM nobody holds off 600 s after the last run.sh exits.
# KNOBS="name=value ..." writes those mxfs module parameters on both nodes after the prep (each
# read back).  Each node's /dev/kmsg is followed from before a start mark to after an end mark,
# and the fault check grades only a read that holds both.
#
#   PASS   untar, both cross-node counts (each equal to the tarball's file count) and rm all
#          finished inside their bounds, and no fault signature in either node's kernel log
#   FAIL   otherwise, naming what failed (a DNF is a failure: the bound is the assertion)
#   ABORT  the VMs could not be held or the pair could not be formed
#
# Bound: prep_cluster 37-84 s measured; the workload's own 1200 s; kernel-log reads 30 s.  A caller
# bounds the lap at 84 + 1200 + 30 = 1314 s.
#
# Usage: [GROUP=g2] [CONFIG=2/net/mesh/direct] [KNOBS="..."] tests/tree_pace_lap.sh <label>
# Leaves the pair mounted.  Exit: 0 PASS, 1 FAIL, 2 ABORT.
set -u
LABEL=${1:?label}
GROUP=${GROUP:-g2}
CONFIG=${CONFIG:-2/net/mesh/direct}
cd "$(dirname "$0")/.." || exit 2
REPO=$PWD
SSH=tools/mxfs_sshpass.sh
. tests/lib/rig.sh
. tests/lib/runlock.sh
NODES=${MXFS_NODE_LIST:-test1,test2}
A=${NODES%%,*}; B=${NODES##*,}
MNT=${MXFS_MNT:-/mnt/shared}
OUT=/mxfs/evidence/$(date -u +%Y%m%dT%H%M%SZ)_treepace_$LABEL
mkdir -p "$OUT/r1"
echo "LAP tree_pace start $(date -u +%FT%TZ) label=$LABEL at=$CONFIG group=$GROUP A=$A B=$B knobs='${KNOBS:-}' out=$OUT"
vmhold_take "tree_pace_lap $LABEL" "$A" "$B" || { echo "LAP tree_pace ABORT: cannot hold $A $B in the VM pool"; exit 2; }
t0=$SECONDS
prep=$(MXFS_FORCE_PREP=1 ./run.sh "$CONFIG" --group "$GROUP" prep_cluster < /dev/null 2>&1)
rc=$?
echo "$prep" > "$OUT/prep.log"
[ "$rc" = 0 ] || { echo "LAP tree_pace ABORT: prep_cluster rc=$rc: $(echo "$prep" | tail -2 | tr '\n' ' ' | cut -c1-240)"; exit 2; }
echo "  prep_cluster rc=0 in $((SECONDS - t0)) s"
MARK="TREEPACE-$LABEL-$$"
KL=/root/treepace.$LABEL.$$.kmsg
for n in "$A" "$B"; do
    rs 20 "$n" "rm -f $KL $KL.pid; nohup setsid sh -c 'echo \$\$ > $KL.pid; exec cat /dev/kmsg > $KL' > /dev/null 2>&1 < /dev/null & echo started" > /dev/null
done
sleep 1
for n in "$A" "$B"; do
    v=$(rs 20 "$n" "echo '$MARK' > /dev/kmsg; echo m=\$(grep -c ' mxfs ' /proc/mounts)")
    [ "$v" = "m=1" ] || { echo "LAP tree_pace ABORT: $n is not mounted after the prep ($v)"; exit 2; }
    for kv in ${KNOBS:-}; do
        k=${kv%%=*}; val=${kv#*=}
        got=$(rs 20 "$n" "echo '$val' > /sys/module/mxfs/parameters/$k && cat /sys/module/mxfs/parameters/$k")
        [ "$got" = "$val" ] || { echo "LAP tree_pace ABORT: $n did not take $k=$val (reads '$got')"; exit 2; }
    done
    rs 20 "$n" "cat /sys/module/mxfs/srcversion; grep -H . /sys/module/mxfs/parameters/* 2>/dev/null" > "$OUT/${n}_params.txt"
done
echo "  module $(head -1 "$OUT/${A}_params.txt") on $A, $(head -1 "$OUT/${B}_params.txt") on $B"
t1=$SECONDS
CB_SSH=$REPO/$SSH CB_NODE_CB=/src/mxfs/bench/cmpbench CB_BOUND=1200 \
    timeout -k 60 1200 bench/cmpbench/wl/tree.sh tree-untar-rm "$OUT/r1" "$MNT" "$A" "$B" > "$OUT/r1/workload.log" 2>&1
wrc=$?
echo "  tree-untar-rm rc=$wrc in $((SECONDS - t1)) s"
for f in "$OUT"/r1/untar.* "$OUT"/r1/rm.*; do
    [ -f "$f" ] && echo "  $(basename "$f"): $(grep -a -h -E '^TREE|^STEP_RC' "$f" | tr '\n' ' ')"
done
grep -a -E '^(COUNT|DNF|CMPBENCH_TREE_FAIL)|failed on' "$OUT/r1/workload.log" | sed 's/^/  /'
unread=""
for n in "$A" "$B"; do
    rs 20 "$n" "echo '$MARK-END' > /dev/kmsg" > /dev/null
    sleep 1
    rs 30 "$n" "kill \$(cat $KL.pid) 2>/dev/null; awk '/$MARK\$/{f=1} f' $KL; rm -f $KL $KL.pid" > "$OUT/${n}_kmsg.txt"
    grep -aq "$MARK\$" "$OUT/${n}_kmsg.txt" && grep -aq "$MARK-END" "$OUT/${n}_kmsg.txt" \
        || unread="$unread $n's kernel log read holds $(wc -l < "$OUT/${n}_kmsg.txt") line(s) and not both marks;"
done
fault=$(grep -ah 'BUG:\|Oops\|hung_task\|blocked for more than\|Shutting down filesystem\|Corruption' "$OUT/${A}_kmsg.txt" "$OUT/${B}_kmsg.txt" | head -3)
fail=""
[ "$wrc" = 0 ] || fail="$fail tree-untar-rm rc=$wrc;"
[ -z "$fault" ] || fail="$fail fault signature: $(echo "$fault" | tr '\n' ' ' | cut -c1-200);"
[ -z "$unread" ] || fail="$fail the fault check read no whole kernel log:$unread"
if [ -n "$fail" ]; then
    echo "LAP tree_pace FAIL:$fail evidence=$OUT"; exit 1
fi
echo "LAP tree_pace PASS evidence=$OUT"
exit 0
