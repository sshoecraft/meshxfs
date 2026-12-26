#!/bin/bash
# buf_rdb_counters.sh <label> — per-node read-back of the bounded-read switch, the
# knobs it silently depends on, and its counters, on every pool node.
#
# Written for lapq_rdb2 (switch_review_1113c R3/R5/R8): a buf_read_bounded arm is
# only that arm when, on EVERY node,
#   buf_read_bounded     reads the arm's value (EXPECT_RDB=0|1),
#   fua_read_bound_ms    reads 1000 (0 = an unhedged single-path passthrough), and
#   path_avoid           reads 1    (0 = the resolver hands back the dead path),
# and the counters say what the reader did since the module was loaded (each
# lap's prep reloads it, so these are the arm's own):
#   buf_rdb_ok / buf_rdb_err                 bounded metadata reads served / failed
#   fua_rd_refused_first / fua_rd_refused_hedge   attempts the cap or memory refused
# plus, from the node's kernel ring, the path avoidance the bound triggered
# (P-PATH-AVOID ... read-unanswered; a ring that wrapped undercounts, so the
# ring's first timestamp is printed beside it).
#
# Run from a lap queue with '#@pool N' (MXFS_POOL_NODES).  Prints one NODE line
# per node, one TOTAL line, and a RESULT line.
# Exit: 0 PASS (every node read back and in its arm), 1 FAIL (a node is not in
# the arm), 2 ABORT (a node could not be read).
# Bound (derived): 16 nodes in parallel, one ssh each of < 10 s = 30 s.
set -u
LABEL=${1:?label}
EXPECT_RDB=${EXPECT_RDB:?EXPECT_RDB=0|1}
case "$EXPECT_RDB" in 0|1) ;; *) echo "RESULT: ABORT label=$LABEL EXPECT_RDB must be 0 or 1"; exit 2 ;; esac
[ -n "${MXFS_POOL_NODES:-}" ] || { echo "RESULT: ABORT label=$LABEL no pool nodes: run it from a lap queue with '#@pool N'"; exit 2; }
cd "$(dirname "$0")/.." || exit 2
OUT=/mxfs/evidence/$(date -u +%Y%m%dT%H%M%SZ)_rdbctr_$LABEL
mkdir -p "$OUT" || exit 2
. tests/lib/rig.sh
P=/sys/module/mxfs/parameters
IFS=, read -r -a NODES <<<"$MXFS_POOL_NODES"
CMD="echo RDB rdb=\$(cat $P/buf_read_bounded) bound=\$(cat $P/fua_read_bound_ms) avoid=\$(cat $P/path_avoid) ok=\$(cat $P/buf_rdb_ok) err=\$(cat $P/buf_rdb_err) ref_first=\$(cat $P/fua_rd_refused_first) ref_hedge=\$(cat $P/fua_rd_refused_hedge) avoid_lines=\$(dmesg | grep -c 'P-PATH-AVOID.*read-unanswered') ring_first=\$(dmesg | head -1 | sed -n 's/^\[ *\([0-9.]*\)\].*/\1/p') srcversion=\$(cat /sys/module/mxfs/srcversion)"
for n in "${NODES[@]}"; do
    ( rsx 10 "$n" "$CMD" > "$OUT/$n.txt" ) &
done
wait
failed=""
t_ok=0 t_err=0 t_rf=0 t_rh=0 t_av=0
for n in "${NODES[@]}"; do
    capture_require "$OUT/$n.txt" '^RDB rdb=[01] bound=[0-9]+ avoid=[01] ok=[0-9]+ err=[0-9]+ ref_first=[0-9]+ ref_hedge=[0-9]+ avoid_lines=[0-9]+ ' "the counters on $n"
    line=$(grep -a '^RDB ' "$OUT/$n.txt" | tail -1)
    echo "  NODE $n ${line#RDB }"
    v() { echo "$line" | sed -n "s/.* $1=\([0-9]*\).*/\1/p"; }
    [ "$(v rdb)" = "$EXPECT_RDB" ] || failed="$failed $n buf_read_bounded=$(v rdb) not $EXPECT_RDB;"
    [ "$(v bound)" = 1000 ] || failed="$failed $n fua_read_bound_ms=$(v bound) not 1000;"
    [ "$(v avoid)" = 1 ] || failed="$failed $n path_avoid=$(v avoid) not 1;"
    t_ok=$((t_ok + $(v ok))); t_err=$((t_err + $(v err)))
    t_rf=$((t_rf + $(v ref_first))); t_rh=$((t_rh + $(v ref_hedge)))
    t_av=$((t_av + $(v avoid_lines)))
done
echo "  TOTAL nodes=${#NODES[@]} expect_rdb=$EXPECT_RDB buf_rdb_ok=$t_ok buf_rdb_err=$t_err fua_rd_refused_first=$t_rf fua_rd_refused_hedge=$t_rh path_avoid_read_unanswered=$t_av"
if [ "$EXPECT_RDB" = 1 ] && [ "$t_ok" -lt 1 ]; then
    failed="$failed no bounded read served on any node (buf_rdb_ok=0): the fix arm never ran;"
fi
if [ "$EXPECT_RDB" = 0 ] && [ "$t_ok" -gt 0 ]; then
    failed="$failed buf_rdb_ok=$t_ok with the switch off;"
fi
if [ -n "$failed" ]; then echo "RESULT: FAIL label=$LABEL:$failed evidence=$OUT"; exit 1; fi
echo "RESULT: PASS label=$LABEL expect_rdb=$EXPECT_RDB ok=$t_ok err=$t_err ref_first=$t_rf ref_hedge=$t_rh avoid=$t_av evidence=$OUT"
exit 0
