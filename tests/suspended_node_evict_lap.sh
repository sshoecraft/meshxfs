#!/bin/bash
# suspended_node_evict_lap.sh -- tests/suspended_node_evict.sh on a rig group, LAPS times, each on a
# freshly formed pair (D-FENCED-LIVE-NODE-MOUNT-STAYS-SHUT-DOWN-UNTIL-AN-OPERATOR-REMOUNTS, GitHub
# issue #4).
#
# The reproducer suspends W past the death window, lets H fence and recover it, resumes W and
# measures whether W's mount becomes usable again with no operator.  It runs outside run.sh, so the
# VMs are held for the lap's life (the pool shuts an unheld VM off 600 s after the last run.sh);
# each lap's prep forms the pair again (run.sh --group; a node the lap before left with a mount it
# cannot release is power-cycled by the prep) and the reproducer is pointed at the group's nodes.
#
# Bound (derived, per lap): hold 15 + prep_cluster 34-84 s measured (+90 a power cycle) = 174, + the
# reproducer's own timeouts: preconditions and markers 54, W's write 30, the rejoin pieces' install
# 30, writer start 15 + 3, RECOVERY_S 60, H's write 30, the rest of SUSPEND_S <= 18, EVICT_S 60,
# writer stop 12 and its log 15, read-backs and writes 30 + 30 + 30 + 15, kernel logs 40 + 2,
# mounts 15, the service journal 20, removing the pieces 20 and the knobs 20 = 579; 770 s a lap.
#
# Usage: [GROUP=g2d] [CONFIG=2/disk/caw/direct] tests/suspended_node_evict_lap.sh <label> [laps]
# Exit: 0 every lap PASS, 1 any FAIL, 2 ABORT.
set -u
LABEL=${1:?label}; LAPS=${2:-1}
GROUP=${GROUP:-g2d}; CONFIG=${CONFIG:-2/disk/caw/direct}
cd "$(dirname "$0")/.." || exit 2
. tools/mxfs_lab.sh
. tests/lib/runlock.sh
read -r H W <<<"$(lab_group "$GROUP" | tr ',' ' ')"
[ -n "${H:-}" ] && [ -n "${W:-}" ] || { echo "ABORT: group $GROUP is not two nodes"; exit 2; }
export MXFS_NODE_LIST="$H,$W" MXFS_GROUP="$GROUP"
OUT=/mxfs/evidence/$(date -u +%Y%m%dT%H%M%SZ)_suspended_node_evict_lap_$LABEL
mkdir -p "$OUT"
echo "LAP suspended_node_evict $LABEL: $CONFIG group $GROUP (H=$H W=$W) laps=$LAPS suspend=${SUSPEND_S:-30}s out=$OUT"
vmhold_take "suspended_node_evict_lap $LABEL" "$H" "$W" || { echo "ABORT: cannot hold $H $W"; exit 2; }
npass=0; nfail=0
for ((lap = 1; lap <= LAPS; lap++)); do
    MXFS_FORCE_PREP=1 ./run.sh "$CONFIG" --group "$GROUP" prep_cluster < /dev/null > "$OUT/prep$lap.log" 2>&1 \
        || { echo "lap $lap: ABORT prep_cluster failed: $(tail -2 "$OUT/prep$lap.log" | tr '\n' ' ' | cut -c1-240)"; exit 2; }
    tests/suspended_node_evict.sh "${LABEL}l$lap" "$H" "$W" > "$OUT/lap$lap.txt" 2>&1
    rc=$?
    echo "lap $lap: rc=$rc $(grep -a -E '^  (FAIL|HEAL|COUNT|INFO H completed|INFO W)|^ABORT|^===' "$OUT/lap$lap.txt" | tr '\n' ' ' | cut -c1-900)"
    case $rc in
        0) npass=$((npass + 1)) ;;
        1) nfail=$((nfail + 1)) ;;
        *) echo "lap $lap: ABORT"; exit 2 ;;
    esac
done
echo "RESULT suspended_node_evict $LABEL: pass=$npass fail=$nfail of $LAPS evidence=$OUT"
[ "$nfail" = 0 ]
