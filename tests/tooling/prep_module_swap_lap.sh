#!/bin/bash
# tests/tooling/prep_module_swap_lap.sh — when MXFS_KO is replaced while a prep runs, does the cluster marker
# record the build the prep pushed to the nodes?
#
# WHY.  run.sh read MXFS_KO three times in one prep: at its start (WANT_SRCVER, which the marker records), at the
# module push, and at the readiness check.  The tree's mxfs.ko is replaced by any worker's build at any moment.
# lapq_palv1 lap 2 (2026-11-10): WANT_SRCVER read 3C8439CA..., a build landed during the prep, the nodes got
# CE50C68D..., the marker said 3C84, and the next row refused a cluster that was on the very build it asked for
# (D-PREP-MARKER-RECORDS-THE-BUILD-READ-AT-START-NOT-THE-ONE-PUSHED).  The fix: the push snapshots MXFS_KO once and
# that snapshot's srcversion is what the readiness check expects and the marker records.
#
# One lap (a lap queue's '#@pool N'): copy build A into a private directory as mxfs.ko; start
# 'run.sh <config> --pool prep_cluster' with MXFS_KO pointing there; once its console shows 'run lock taken'
# (WANT_SRCVER is read before that line), replace the file with build B by rename, as a build does; wait for the
# prep; read the marker's srcversion and every node's /sys/module/mxfs/srcversion.
#
# Grading (written before any lap):
#   HOLDS    the prep pushed B (its 'PREP module pushed ... srcversion=B' line), the marker records B and every
#            node runs B.
#   FAILS    the prep pushed B and every node runs B, but the marker records A (the defect).
#   VACUOUS  the swap landed after the push (it pushed A), or the prep failed: nothing was measured.
#   INVALID  A and B are the same build, or a node's srcversion could not be read.
#
# Bound (derived): a 2-node prep, 300 s (lapq_palv1 lap 2's 304 s was a stalled device; a healthy one is ~30 s),
# plus copies 10 s = 310 s; a queue line of 400 s.
#
# Usage (from a lap queue with '#@pool N'): tests/tooling/prep_module_swap_lap.sh <config> <ko_A> <ko_B>
set -u
CONFIG=${1:-}; KOA=${2:-}; KOB=${3:-}
[ -n "$CONFIG" ] && [ -f "$KOA" ] && [ -f "$KOB" ] || { echo "RESULT: INVALID usage: $0 <config> <ko_A> <ko_B>"; exit 2; }
[ -n "${MXFS_POOL_NODES:-}" ] || { echo "RESULT: INVALID MXFS_POOL_NODES is empty: run this from a lap queue with '#@pool N'"; exit 2; }
cd "$(dirname "$0")/../.." || exit 2
SSH=${SSH:-$PWD/tools/mxfs_sshpass.sh}
SA=$(modinfo -F srcversion "$KOA" 2>/dev/null); SB=$(modinfo -F srcversion "$KOB" 2>/dev/null)
[ -n "$SA" ] && [ -n "$SB" ] && [ "$SA" != "$SB" ] || { echo "RESULT: INVALID builds A=$SA B=$SB must be two different builds"; exit 4; }
stamp=$(date -u +%Y%m%dT%H%M%SZ)
OUT=/mxfs/evidence/prep_module_swap/$stamp
mkdir -p "$OUT/ko" || { echo "RESULT: INVALID cannot make $OUT"; exit 2; }
KO="$OUT/ko/mxfs.ko"
cp -- "$KOA" "$KO" || { echo "RESULT: INVALID cannot copy A"; exit 2; }
echo "SWAP_START config=$CONFIG A=$SA B=$SB ko=$KO nodes=$MXFS_POOL_NODES"
MXFS_KO="$KO" MXFS_FORCE_PREP=1 ./run.sh "$CONFIG" --pool prep_cluster < /dev/null > "$OUT/prep.log" 2>&1 &
rp=$!
swapped=""
for i in $(seq 1 600); do
    if grep -aq 'run lock taken' "$OUT/prep.log" 2>/dev/null; then
        cp -- "$KOB" "$KO.new" && mv -f -- "$KO.new" "$KO" && swapped=$(date -u +%T.%N)
        break
    fi
    kill -0 "$rp" 2>/dev/null || break
    sleep 0.5
done
wait "$rp"; prc=$?
echo "SWAP swapped_at=${swapped:-never} prep_rc=$prc prep_log=$OUT/prep.log"
pushed=$(grep -ao 'PREP module pushed by content.*srcversion=[0-9A-F]*' "$OUT/prep.log" | grep -ao 'srcversion=[0-9A-F]*' | tail -1); pushed=${pushed#srcversion=}
group=$(grep -ao 'run as group [^ ]*' "$OUT/prep.log" | head -1); group=${group#run as group }
marker=".cluster_marker${group:+.$group}.json"
msv=$(jq -r '.srcversion // empty' "$marker" 2>/dev/null)
nodes=""; bad=0
for n in ${MXFS_POOL_NODES//,/ }; do
    s=$(timeout 20 "$SSH" "$n" "cat /sys/module/mxfs/srcversion" < /dev/null 2>/dev/null | grep -aoE '^[0-9A-F]{20,}$' | tail -1)
    nodes="$nodes $n=${s:-none}"
    [ -n "$s" ] || bad=1
    [ "$s" = "$SB" ] || [ -z "$s" ] || bad=2
done
fields="A=$SA B=$SB pushed=${pushed:-none} marker=${msv:-none}($marker) nodes=[${nodes# }] swapped_at=${swapped:-never} evidence=$OUT"
rm -f -- "$KO" "$KO.new"   # the srcversions above are the record; the 96 MB copy is not kept
[ "$prc" = 0 ] && [ -n "$swapped" ] || { echo "RESULT: VACUOUS why=prep_rc_${prc}_swapped_${swapped:-never} $fields"; exit 1; }
[ "$pushed" = "$SB" ] || { echo "RESULT: VACUOUS why=the_push_preceded_the_swap $fields"; exit 1; }
[ "$bad" = 1 ] && { echo "RESULT: INVALID why=node_srcversion_unread $fields"; exit 4; }
[ "$bad" = 2 ] && { echo "RESULT: INVALID why=a_node_does_not_run_the_pushed_build $fields"; exit 4; }
[ "$msv" = "$SB" ] && { echo "RESULT: HOLDS $fields"; exit 0; }
echo "RESULT: FAILS $fields"; exit 5
