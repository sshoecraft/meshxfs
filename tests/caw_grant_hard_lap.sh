#!/bin/bash
# caw_grant_hard_lap.sh — one lap of tests/caw_grant_hard_untracked.sh on two pool nodes, for a lap queue.
# D-CAW-AMBIGUOUS-GRANT-CAS-LEAVES-AN-UNTRACKED-BIT-PAST-A-CLEAN-DEPARTURE.
#
# Powers up the two pool nodes (MXFS_POOL_NODES or MXFS_NODE_LIST: H first, R second), preps a fresh cluster at
# MXFS_CONFIG (default 2/disk/caw/direct) from this tree's module, then runs the reproducer with the arm's RESOLVE
# and SITE (the switch is set at run time on both nodes, so both arms run on one build).  Its output is kept in the
# lap's evidence directory and its RESULT line is repeated as this lap's.
# Usage: RESOLVE=0|1 SITE=1|2 tests/caw_grant_hard_lap.sh <label>
# Exit: the reproducer's (0 = the arm's expectation met, 1 = not met, 2 = vacuous/abort).
# Bound (derived): power-up 102 s (+240 ceiling for the host power lock, recorded) + prep_cluster 300 (as
#   tests/caw_kill_purge_lap.sh) + the reproducer: setup 10 + grant 5 + R unmount 40 + slot reads 3 x 60 + find 25 +
#   H acquire 40 + H unmount 40 + chk 130 + captures 6 x 30 = 650, + SITE=1's H remount 100 (unmount under the
#   30 s stall bar + a 60 s mount) -> 1392 s; bound 1400.  SITE=4 adds the mid-run acquire 40 + a slot read 60
#   -> 1492 s; bound 1500.
set -u
LABEL=${1:?label}
HERE="$(cd "$(dirname "$0")/.." && pwd)"
cd "$HERE" || exit 2
export MXFS_NODE_LIST=${MXFS_NODE_LIST:-${MXFS_POOL_NODES:-}}
H=${MXFS_NODE_LIST%%,*}; R=${MXFS_NODE_LIST#*,}; R=${R%%,*}
[ -n "$H" ] && [ -n "$R" ] && [ "$H" != "$R" ] || { echo "RESULT: ABORT label=$LABEL stage=nodes need two pool nodes"; exit 2; }
export MXFS_CONFIG=${MXFS_CONFIG:-2/disk/caw/direct}
MNT=/mnt/shared
OUT=/mxfs/evidence/$(date -u +%Y%m%dT%H%M%SZ)_cawgranthard_r${RESOLVE:-x}s${SITE:-x}_$LABEL
mkdir -p "$OUT"
. "$HERE/tests/lib/rig.sh"
. "$HERE/tests/lib/lap_wait_bound.sh"
abort() { echo "ABORT: $2"; echo "RESULT: ABORT label=$LABEL stage=$1 evidence=$OUT"; exit 2; }
echo "=== caw_grant_hard_lap label=$LABEL RESOLVE=${RESOLVE:-?} SITE=${SITE:-?} config=$MXFS_CONFIG H=$H R=$R module=$(modinfo -F srcversion ./mxfs.ko 2>/dev/null) $(date -u +%FT%TZ) ==="

lap_wait_bounded 102 $((102 + 240)) "$OUT/power.waits" scripts/lab_power.sh up "$H" "$R" < /dev/null > "$OUT/power.log" 2>&1 || abort power "power-up of $H $R"
ensure_src_or_abort "$H" "$R"
MXFS_FORCE_PREP=1 ./run.sh "$MXFS_CONFIG" --pool prep_cluster < /dev/null > "$OUT/prep.log" 2>&1 || abort prep "prep_cluster failed"
DEV=$(rs 15 "$H" "awk '\$2 == \"$MNT\" && \$3 == \"mxfs\" {print \$1}' /proc/mounts | head -1" | tr -d '\r\n')
[ -n "$DEV" ] || abort device "no mxfs mount on $H after the prep"
MXFS_DEV="$DEV" RESOLVE="${RESOLVE:-}" SITE="${SITE:-1}" tests/caw_grant_hard_untracked.sh "$H" "$R" < /dev/null > "$OUT/repro.txt" 2>&1
rc=$?
cat "$OUT/repro.txt"
res=$(grep -m1 '^RESULT ' "$OUT/repro.txt")
echo "RESULT: $([ $rc = 0 ] && echo PASS || { [ $rc = 2 ] && echo VACUOUS || echo FAIL; }) label=$LABEL rc=$rc ${res#RESULT } evidence=$OUT"
exit $rc
