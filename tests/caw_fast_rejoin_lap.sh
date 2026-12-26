#!/bin/bash
# caw_fast_rejoin_lap.sh -- tests/caw_fast_rejoin_in_recovery.sh on a rig group, LAPS times, each on
# a freshly formed 2/disk/caw/direct pair
# (D-CAW-FAST-REJOIN-IN-SURVIVOR-RECOVERY-WINDOW-ADMITTED-ON-RETIRED-ID-ALL-IO-EIO, GitHub issue #4).
#
# The reproducer power-cuts W and powers it back on inside H's recovery window.  It runs outside
# run.sh, so the VMs are held for the lap's life (the pool shuts an unheld VM off 600 s after the
# last run.sh); each lap's prep forms the pair again (run.sh --group, which power-cycles a node the
# lap before left down) and the reproducer is pointed at the group's nodes.
#
# Bound (derived, per lap): hold 15 + prep_cluster 34-84 s measured (+90 a power cycle) + the
# reproducer's own (W's write 30 + REJOIN_DELAY_S 30 + boot to ssh <= 48 + prep and mount 120 +
# write and read-back 120 + kernel logs 40) = ~580 s worst case.
#
# Usage: [GROUP=g2c] [CONFIG=2/disk/caw/direct] [REJOIN_DELAY_S=30] tests/caw_fast_rejoin_lap.sh <label> [laps]
# A lap whose W mounted after H's recovery completed (the reproducer's WINDOW line) is VACUOUS, not
# a PASS: it never met the window.
# Exit: 0 every lap PASS, 1 any FAIL or VACUOUS, 2 ABORT.
set -u
LABEL=${1:?label}; LAPS=${2:-1}
GROUP=${GROUP:-g2c}; CONFIG=${CONFIG:-2/disk/caw/direct}
cd "$(dirname "$0")/.." || exit 2
. tools/mxfs_lab.sh
. tests/lib/runlock.sh
read -r H W <<<"$(lab_group "$GROUP" | tr ',' ' ')"
[ -n "${H:-}" ] && [ -n "${W:-}" ] || { echo "ABORT: group $GROUP is not two nodes"; exit 2; }
export MXFS_NODE_LIST="$H,$W" MXFS_GROUP="$GROUP"
OUT=/mxfs/evidence/$(date -u +%Y%m%dT%H%M%SZ)_caw_fast_rejoin_lap_$LABEL
mkdir -p "$OUT"
echo "LAP caw_fast_rejoin $LABEL: $CONFIG group $GROUP (H=$H W=$W) laps=$LAPS delay=${REJOIN_DELAY_S:-30}s out=$OUT"
vmhold_take "caw_fast_rejoin_lap $LABEL" "$H" "$W" || { echo "ABORT: cannot hold $H $W"; exit 2; }
npass=0; nfail=0; nvac=0
for ((lap = 1; lap <= LAPS; lap++)); do
    MXFS_FORCE_PREP=1 ./run.sh "$CONFIG" --group "$GROUP" prep_cluster < /dev/null > "$OUT/prep$lap.log" 2>&1 \
        || { echo "lap $lap: ABORT prep_cluster failed: $(tail -2 "$OUT/prep$lap.log" | tr '\n' ' ' | cut -c1-240)"; exit 2; }
    tests/caw_fast_rejoin_in_recovery.sh "${LABEL}l$lap" "$H" "$W" > "$OUT/lap$lap.txt" 2>&1
    rc=$?
    echo "lap $lap: rc=$rc $(grep -a -E '^  (FAIL|INFO W|COUNT)|^ABORT|^===' "$OUT/lap$lap.txt" | tr '\n' ' ' | cut -c1-600)"
    case $rc in
        0) if grep -q '^  WINDOW inside' "$OUT/lap$lap.txt"; then npass=$((npass + 1)); else nvac=$((nvac + 1)); echo "lap $lap: VACUOUS -- $(grep -a '^  WINDOW' "$OUT/lap$lap.txt" | cut -c3-)"; fi ;;
        1) nfail=$((nfail + 1)) ;;
        *) echo "lap $lap: ABORT"; exit 2 ;;
    esac
done
echo "RESULT caw_fast_rejoin $LABEL: pass=$npass fail=$nfail vacuous=$nvac of $LAPS evidence=$OUT"
[ "$nfail" = 0 ] && [ "$nvac" = 0 ]
