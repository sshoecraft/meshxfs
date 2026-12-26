#!/bin/bash
# fledger_follow_remove_lap.sh — one lap of D-LAP-FOLLOWER-FILES-NEVER-REMOVED-FILL-LAB-NODE-ROOTS-AND-ABORT-LAPS,
# the lap's part: does tests/fenced_ledger_rig_lap.sh remove its kernel-log follower files from the
# nodes when it exits, on its normal path and on an abort?
#
# The fenced-ledger lap follows each node's /dev/kmsg into /root/fledger.<label>.<pid>.kmsg and its exit
# removed only the .pid, so the files of completed laps stayed: test30's and test32's 6.1 GB roots
# filled (2.3-2.6 GB of fledger.* files each) and every prep there failed copying mxfs.ko into /root.
# Its exit now runs follow_remove: each node's file is removed once the lap holds a whole copy of it
# from the mark on (the end read <node>_kmsg.txt, or on an earlier exit a copy taken then,
# <node>_kmsg_at_exit.txt).  FLEDGER_KL_KEEP=1 leaves every file, as before: the control.
#
# SHAPE: the fenced-ledger lap at two nodes (GRADE=ledger INJECT=preempt, its defaults; at two nodes
# the preempt reaches no ledger request, so its own grade ends VACUOUS, which is not this lap's
# question), then each node's /root read for the lap's follower files.
#   MODE=normal  the lap runs to its end read.
#   MODE=abort   LAP_ABORT_AFTER_LOAD=1: the lap ABORTs after the warm-up with its loads running,
#                before any end read, so the removal must take its own copy first.
#   EXPOSED  the inner lap started its followers (its evidence holds <node>_follow.txt with FOLLOW=1 for
#            every node).
#   PASS     (KEEP unset) no node holds a /root/fledger.<label>.* file, and for every node the lap's
#            evidence holds a copy of the followed log with the lap's mark (<node>_kmsg.txt, or
#            <node>_kmsg_at_exit.txt on an abort).
#   FAIL     otherwise.
#   With FLEDGER_KL_KEEP=1 the expectation is the defect: every node still holds its follower file
#   (graded REPRODUCED when it does, NOT-REPRODUCED otherwise).
# Every follower file of the label is removed from every node at the end, in both arms.
#
# Bounds (derived): the inner lap's own caller bound at two nodes, 642 s (the queues that ran it on a
# pair, lapq_fharn1; it measured 116-170 s there); each node's read and its cleanup one ssh each, 30 s;
# caller bound 642 + 30 x 2 x 2 = 762 s.
#
# Usage: MXFS_GROUP=g2b MXFS_NODE_LIST=test15,test16 MODE=normal|abort tests/fledger_follow_remove_lap.sh <label>
#   Env: MXFS_CONFIG (2/net/mesh/direct), FLEDGER_KL_KEEP (unset: the fix; 1: the control),
#        MXFS_CONFIG_LOCK_WAIT_S (passed through to the inner lap's run.sh)
# Exit 0 = the arm's expectation met (PASS, or REPRODUCED for the control), 1 = not met, 2 = ABORT.
set -u
LABEL=${1:?label}
cd "$(dirname "$0")/.." || exit 2
. tools/mxfs_lab.sh
SSH=tools/mxfs_sshpass.sh
export MXFS_CONFIG=${MXFS_CONFIG:-2/net/mesh/direct}
: "${MXFS_GROUP:?MXFS_GROUP}"
IFS=, read -r -a NODES <<<"${MXFS_NODE_LIST:?MXFS_NODE_LIST}"
[ "${#NODES[@]}" = 2 ] || { echo "ABORT: this lap runs the inner lap on a pair"; exit 2; }
MODE=${MODE:-normal}
case $MODE in normal|abort) ;; *) echo "ABORT: MODE must be normal or abort"; exit 2;; esac
KEEP=${FLEDGER_KL_KEEP:-0}
OUT=/mxfs/evidence/$(date -u +%Y%m%dT%H%M%SZ)_fledgerkl_$LABEL
mkdir -p "$OUT"
on() { timeout "$3" "$SSH" "$(lab_addr "$1")" "$2" </dev/null 2>/dev/null | grep -avE '^Warning:|^Unauthorized|^If you|^$'; }
echo "=== fledger_follow_remove_lap label=$LABEL nodes=${NODES[*]} config=$MXFS_CONFIG mode=$MODE keep=$KEEP out=$OUT $(date -u +%FT%TZ) ==="
cleanup() {
    for n in "${NODES[@]}"; do
        on "$n" "for p in /root/fledger.$LABEL.*.kmsg.pid; do [ -e \"\$p\" ] && kill \$(cat \"\$p\") 2>/dev/null; done; rm -f /root/fledger.$LABEL.*; echo CLEANED" 30 > /dev/null
    done
}
trap cleanup EXIT

# 1. the inner lap, under its own bound (the queue's caller bound covers it)
ABORTARG=()
[ "$MODE" = abort ] && ABORTARG=(LAP_ABORT_AFTER_LOAD=1)
env FLEDGER_KL_KEEP="$KEEP" "${ABORTARG[@]}" tests/fenced_ledger_rig_lap.sh "$LABEL" > "$OUT/fledger.txt" 2>&1
irc=$?
IRES=$(grep -a '^RESULT:' "$OUT/fledger.txt" | tail -1)
IOUT=$(echo "$IRES" | grep -o 'evidence=[^ ]*' | cut -d= -f2)
echo "  MEASURED inner lap rc=$irc: ${IRES:-no RESULT line}"
grep -a 'INFO every node.s follower\|INFO follower file\|INFO follower files left' "$OUT/fledger.txt" | sed 's/^/  inner: /'
[ -n "$IOUT" ] && [ -d "$IOUT" ] || { echo "ABORT: the inner lap named no evidence directory"; echo "RESULT: label=$LABEL mode=$MODE keep=$KEEP ABORT stage=inner evidence=$OUT"; exit 2; }
if [ "$MODE" = abort ]; then
    echo "$IRES" | grep -q 'ABORT.*stage=forced' || { echo "ABORT: MODE=abort, but the inner lap did not end at its forced abort"; echo "RESULT: label=$LABEL mode=$MODE keep=$KEEP ABORT stage=inner evidence=$OUT"; exit 2; }
fi
exposed=1
for n in "${NODES[@]}"; do
    grep -aq 'FOLLOW=1' "$IOUT/${n}_follow.txt" 2>/dev/null || exposed=0
done
[ "$exposed" = 1 ] || { echo "ABORT: the inner lap did not start a follower on every node"; echo "RESULT: label=$LABEL mode=$MODE keep=$KEEP ABORT stage=follow evidence=$OUT"; exit 2; }
echo "EXPOSED: the inner lap followed every node's kernel log into /root/fledger.$LABEL.*.kmsg"

# 2. what each node holds afterwards, and what copy the lap kept
MARKRE="FLEDGER-MARK-$LABEL-"
ok=1; kept=1
for n in "${NODES[@]}"; do
    on "$n" "n=0; for f in /root/fledger.$LABEL.*; do [ -e \"\$f\" ] && { n=\$((n+1)); echo \"FILE \$f \$(stat -c %s \"\$f\")\"; }; done; echo LEFT=\$n" 30 > "$OUT/${n}_after.txt"
    left=$(grep -o '^LEFT=[0-9]*' "$OUT/${n}_after.txt" | cut -d= -f2)
    copy=none
    for c in "$IOUT/${n}_kmsg.txt" "$IOUT/${n}_kmsg_at_exit.txt"; do
        [ -f "$c" ] && grep -aq "$MARKRE" "$c" && { copy=$(basename "$c"); break; }
    done
    echo "  $n: follower files left=${left:-unread} copy_with_mark=$copy $(grep '^FILE ' "$OUT/${n}_after.txt" | tr '\n' ' ' | cut -c1-160)"
    [ "${left:-x}" = 0 ] && [ "$copy" != none ] || ok=0
    [ -n "$left" ] && [ "$left" -ge 1 ] || kept=0
done
if [ "$KEEP" = 1 ]; then
    if [ "$kept" = 1 ]; then
        echo "LAP fledger_follow_remove REPRODUCED: with the removal off every node kept the lap's follower file"
        echo "RESULT: label=$LABEL mode=$MODE keep=1 REPRODUCED evidence=$OUT"; exit 0
    fi
    echo "LAP fledger_follow_remove NOT-REPRODUCED: with the removal off a node held no follower file of the lap"
    echo "RESULT: label=$LABEL mode=$MODE keep=1 NOT-REPRODUCED evidence=$OUT"; exit 1
fi
if [ "$ok" = 1 ]; then
    echo "LAP fledger_follow_remove PASS: no node holds a follower file of the lap, and the lap kept every node's followed log"
    echo "RESULT: label=$LABEL mode=$MODE keep=0 PASS evidence=$OUT"; exit 0
fi
echo "LAP fledger_follow_remove FAIL: a node still holds a follower file of the lap, or the lap kept no copy of a node's followed log"
echo "RESULT: label=$LABEL mode=$MODE keep=0 FAIL evidence=$OUT"; exit 1
