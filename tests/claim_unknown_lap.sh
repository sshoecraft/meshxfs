#!/bin/bash
# tests/claim_unknown_lap.sh <label> -- D-DISKLOCK-CLAIM-LOST-ANSWER-TAKEN-AS-OWN-STAMP-RECLAIM
#
# A heartbeat-slot claim whose COMPARE AND WRITE landed but answered an error went to the non-CAW claim, whose first
# pass took the record this mount had just written as the node's own slot from an earlier mount: an own-stamp
# reclaim (slice_adopted false, the slot's slice replayed in full as this node's own log) where the claim was a fresh
# one (the adopted slice, whose prior image records are not applied again).  claim_unknown_resolve=1 (the fix, the
# default) reads the slot back on such an answer and keeps the claim fresh when its own record is there; 0 is the
# control.  dbg_claim_answer_lost=1 (TEST ONLY) at module load makes the first claim's landed swap answer -EIO.
#
# Runs after a lap queue's prep line that loaded the module on every pool node with
#   MXFS_EXTRA_MODARGS="dbg_claim_answer_lost=1 claim_unknown_resolve=<0|1>"
# so each node's prep mount made exactly such a claim (the first node in an empty table, the next beside a live peer).
# It reads, on every node: the switches' values now (dbg_claim_answer_lost must read 0: the injection fired in this
# module instance), and from the kernel ring the LAST P-DBG-CLAIM-ANSWER-LOST, P-CLAIM-UNKNOWN and 'claimed heartbeat
# slot' lines, which must be one claim (in that order, within 30 s), and whether an 'adopted log slice (fresh disklock
# claim)' notice follows the claim.
# Verdict, per node and then the lap:
#   EXPOSED = every node: the injection consumed, its line, a P-CLAIM-UNKNOWN line after it.  Else VACUOUS (exit 3).
#   resolve=1 (fix) PASS = every node: P-CLAIM-UNKNOWN 'landed' resolve=1, the claimed line a CAW 'fresh claim -- slice
#     ADOPTED' (no 'non-CAW'), the adopted-slice notice after it, still mounted.  Else FAIL (exit 1).
#   resolve=0 (control) PASS control=DEMONSTRATED = every node: P-CLAIM-UNKNOWN 'landed' resolve=0 and the claimed
#     line 'non-CAW verified ... own-stamp reclaim' (the misclassification), no adopted-slice notice after it.
#     Anything else: FAIL (the control did not show the defect's mechanism).
#   A tests/pool_volume_check.sh line after the lap gives chk_mxfs's verdict on the volume.
# Usage: tests/claim_unknown_lap.sh <label>    (MXFS_NODE_LIST from the lap queue)
# Bound (derived): per node at once, one 25 s read of the switches and one 30 s read of the ring, + 15 s for the
#   script = 70 s, a queue line of 90.
set -u
LABEL=${1:?label}
cd "$(dirname "$0")/.." || exit 2
export MXFS_NODE_LIST=${MXFS_NODE_LIST:-${MXFS_POOL_NODES:-}}
IFS=, read -r -a NODES <<<"$MXFS_NODE_LIST"
[ "${#NODES[@]}" -ge 1 ] && [ -n "${NODES[0]}" ] || { echo "RESULT: ABORT label=$LABEL stage=nodes no pool nodes"; exit 2; }
P=/sys/module/mxfs/parameters
MNT=${MNT:-/mnt/shared}
OUT=/mxfs/evidence/$(date -u +%Y%m%dT%H%M%SZ)_claimunknown_$LABEL
mkdir -p "$OUT"
. tests/lib/rig.sh
s0=$(date +%s)
echo "=== claim_unknown_lap label=$LABEL nodes=$MXFS_NODE_LIST $(date -u +%FT%TZ) ==="
for n in "${NODES[@]}"; do
    ( measure "$n" 25 "$OUT/sw_$n.txt" '^SW ' "the switches on $n" \
        "echo SW sv=\$(cat /sys/module/mxfs/srcversion 2>/dev/null) left=\$(cat $P/dbg_claim_answer_lost 2>/dev/null) resolve=\$(cat $P/claim_unknown_resolve 2>/dev/null) mounted=\$(grep -c ' $MNT mxfs ' /proc/mounts)"
      measure "$n" 30 "$OUT/ring_$n.txt" '^RING_END$' "the kernel ring on $n" \
        "dmesg | grep -a -E 'P-DBG-CLAIM-ANSWER-LOST|P-CLAIM-UNKNOWN|claimed heartbeat slot|adopted log slice'; echo RING_END" ) > "$OUT/read_$n.log" 2>&1 &
done
wait
for n in "${NODES[@]}"; do
    if grep -aq 'RESULT: ABORT' "$OUT/read_$n.log"; then
        grep -a 'ABORT' "$OUT/read_$n.log" | head -2
        echo "RESULT: INFRA label=$LABEL a read on $n failed evidence=$OUT"; exit 2
    fi
done
# the dmesg timestamp of a line, in seconds
ts() { sed -n 's/^\[ *\([0-9]*\.[0-9]*\)\].*/\1/p' <<<"$1"; }
exposed=1; ok_fix=1; ok_ctl=1; nodes=""
for n in "${NODES[@]}"; do
    sw=$(grep -a '^SW ' "$OUT/sw_$n.txt" | head -1)
    left=$(sed -n 's/.* left=\([0-9-]*\).*/\1/p' <<<"$sw"); resolve=$(sed -n 's/.* resolve=\([0-9]*\).*/\1/p' <<<"$sw")
    mounted=$(sed -n 's/.* mounted=\([0-9]*\).*/\1/p' <<<"$sw")
    inj=$(grep -a 'P-DBG-CLAIM-ANSWER-LOST' "$OUT/ring_$n.txt" | tail -1)
    unk=$(grep -a 'P-CLAIM-UNKNOWN' "$OUT/ring_$n.txt" | tail -1)
    cl=$(grep -a 'claimed heartbeat slot' "$OUT/ring_$n.txt" | tail -1)
    t1=$(ts "$inj"); t2=$(ts "$unk"); t3=$(ts "$cl")
    one=0
    if [ -n "$t1" ] && [ -n "$t2" ] && [ -n "$t3" ]; then
        awk -v a="$t1" -v b="$t2" -v c="$t3" 'BEGIN { exit !(a <= b && b <= c && c - a < 30) }' && one=1
    fi
    notice=0
    if [ -n "$t3" ]; then
        notice=$(grep -a 'adopted log slice' "$OUT/ring_$n.txt" | while read -r l; do t=$(ts "$l"); awk -v t="$t" -v c="$t3" 'BEGIN { exit !(t >= c && t - c < 60) }' && echo y; done | grep -c y)
    fi
    verdict=$(sed -n 's/.* -- the claim.s COMPARE AND WRITE answered an outcome unknown; \([a-z ]*\):.*/\1/p' <<<"$unk")
    caw_fresh=0; noncaw_own=0
    grep -q 'fresh claim -- slice ADOPTED' <<<"$cl" && ! grep -q 'non-CAW' <<<"$cl" && caw_fresh=1
    grep -q 'non-CAW verified.*own-stamp reclaim' <<<"$cl" && noncaw_own=1
    echo "  $n switches: $sw"
    echo "  $n inject: ${inj:-<none>}" | cut -c1-260
    echo "  $n unknown: ${unk:-<none>}" | cut -c1-300
    echo "  $n claimed: ${cl:-<none>}" | cut -c1-260
    echo "  $n one_claim=$one verdict=${verdict:-?} caw_fresh=$caw_fresh noncaw_own_stamp=$noncaw_own adopted_notice=$notice mounted=${mounted:-?}"
    [ "$left" = 0 ] && [ -n "$inj" ] && [ -n "$unk" ] && [ "$one" = 1 ] || exposed=0
    { [ "$verdict" = landed ] && grep -q 'resolve=1 ' <<<"$unk" && [ "$caw_fresh" = 1 ] && [ "$notice" -ge 1 ] && [ "$mounted" = 1 ]; } || ok_fix=0
    { [ "$verdict" = landed ] && grep -q 'resolve=0 ' <<<"$unk" && [ "$noncaw_own" = 1 ] && [ "$notice" = 0 ]; } || ok_ctl=0
    nodes="$nodes $n:resolve=${resolve:-?},left=${left:-?},verdict=${verdict:-?},caw_fresh=$caw_fresh,own_stamp=$noncaw_own,notice=$notice,mounted=${mounted:-?}"
    arm=$([ "$resolve" = 1 ] && echo fix || echo control)
done
summary="arm=${arm:-?} exposed=$exposed nodes=[${nodes# }] wall=$(( $(date +%s) - s0 ))s evidence=$OUT"
if [ "$exposed" != 1 ]; then echo "RESULT: VACUOUS label=$LABEL $summary"; exit 3; fi
if [ "${arm:-}" = fix ]; then
    [ "$ok_fix" = 1 ] && { echo "RESULT: PASS label=$LABEL $summary"; exit 0; }
else
    [ "$ok_ctl" = 1 ] && { echo "RESULT: PASS label=$LABEL control=DEMONSTRATED $summary"; exit 0; }
fi
echo "RESULT: FAIL label=$LABEL $summary"; exit 1
