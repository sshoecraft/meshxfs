#!/bin/bash
# tests/prep_timer_lap.sh — does run.sh's prep clock leave out the wait for the
# host lock? (D-PREP-CLUSTER-ELAPSED-COUNTS-THE-HOST-LOCK-WAIT-BEFORE-THE-PREP)
#
# THE HAZARD.  run.sh takes the host lock shared (host_share) before a prep, and
# a throughput row on another group holds it exclusive for its whole run.  The
# prep's clock started before that wait, so the wait was graded against the
# prep's own 300 s budget: an 8-node prep whose steps took 98 s was recorded
# FAIL at 340 s after waiting 242 s.  The fix starts the clock once the lock is
# held and records the wait beside it (host_lock_waited=);
# MXFS_PREP_T0_INCLUDES_HOST_LOCK=1 times from before the wait: the control.
#
# THE LAP.  It holds the host lock's turnstile exclusive for HOLD_S seconds, as
# a throughput row's host_exclusive holds it for its run (flock(1) on the same
# file, /tmp/mxfs_perf.turnstile), and starts a forced prep_cluster of CONFIG on
# GROUP one second into the hold.  run.sh takes its run lock and powers the
# group's nodes up before it asks for the host lock, so the prep waits for the
# rest of the hold, whatever that took.  The prep cannot hold the host lock
# before the hold ends, so everything after the lock lies between the hold's
# end and run.sh's exit (AFTER, measured here).  The lap reads what run.sh said
# about its clock -- '--- prep_cluster: host lock held after <w>s; the prep's
# clock starts at +<c>s ---' and '=== prep_cluster OK @ <config> (<e>s)':
#   ARM=fix  the prep's elapsed leaves the wait out: c = w and e <= AFTER + 1
#   ARM=ctl  (MXFS_PREP_T0_INCLUDES_HOST_LOCK=1) it counts it: c = 0 and
#            e > AFTER + 1 (more than the prep could take once the lock was held)
# EXPOSED only when w >= HOLD_S / 2 (the prep did wait on the hold); otherwise
# ABORT.  Both arms run with MXFS_TEST_ENV=MXFS_PREP_TIMER_LAP=1 (a variant;
# the value is spliced into node commands as VAR=value words), so neither
# prep's row grades a release.
#
# Derived bound: HOLD_S (default 60) + run.sh's prep_cluster budget (300 s; a
# 2-node prep took 29-36 s on this rig, 2026-11-04) + 30 s for run.sh's own
# start and the group's power-up = HOLD_S + 330; the caller bound is
# HOLD_S + 360.  A timeout IS a failure.
#
# Usage: ARM=fix|ctl [HOLD_S=60] tests/prep_timer_lap.sh <label> <config> <group>
# Exit 0 = the arm's expectation met, 1 = not met, 2 = ABORT.
set -u
LABEL=${1:?label}; CONFIG=${2:?config}; GROUP=${3:?group}
ARM=${ARM:-}
case "$ARM" in fix|ctl) ;; *) echo "RESULT: ABORT label=$LABEL stage=args (ARM must be fix or ctl, got '$ARM')"; exit 2 ;; esac
HOLD_S=${HOLD_S:-60}
case "$HOLD_S" in ''|*[!0-9]*) echo "RESULT: ABORT label=$LABEL stage=args (HOLD_S must be a number of seconds)"; exit 2 ;; esac
cd "$(dirname "$0")/.." || exit 2
TURNSTILE=/tmp/mxfs_perf.turnstile
OUT=/mxfs/evidence/$(date -u +%Y%m%dT%H%M%SZ)_preptimer_$LABEL
mkdir -p "$OUT"
echo "=== prep_timer label=$LABEL arm=$ARM config=$CONFIG group=$GROUP hold_s=$HOLD_S out=$OUT $(date -u +%FT%TZ) ==="

# the hold: exclusive on the turnstile, as host_exclusive takes it; its own
# timeout bounds it whatever happens to this script.  Its end is when flock's
# sleep returns: the lap times it from just before the hold is taken.
touch "$TURNSTILE" 2>/dev/null
th0=$(date +%s)
timeout $((HOLD_S + 5)) flock -x "$TURNSTILE" sleep "$HOLD_S" &
hold=$!
sleep 1
kill -0 "$hold" 2>/dev/null || { echo "RESULT: ABORT label=$LABEL stage=hold (the turnstile hold did not start) evidence=$OUT"; exit 2; }

ctl=""; [ "$ARM" = ctl ] && ctl="MXFS_PREP_T0_INCLUDES_HOST_LOCK=1"
t0=$(date +%s)
# a lap's run.sh is the top-level one: no inherited run-lock owner may make it
# skip the host lock
env -u MXFS_RUNLOCK_OWNER $ctl MXFS_TEST_ENV=MXFS_PREP_TIMER_LAP=1 MXFS_FORCE_PREP=1 \
    ./run.sh "$CONFIG" --group "$GROUP" prep_cluster > "$OUT/prep.log" 2>&1
prc=$?
t1=$(date +%s)
wall=$(( t1 - t0 ))
wait "$hold" 2>/dev/null
after=$(( t1 - (th0 + HOLD_S) ))

clock=$(grep -a "^--- prep_cluster: host lock held after" "$OUT/prep.log" | tail -1)
okl=$(grep -a "^=== prep_cluster OK @ " "$OUT/prep.log" | tail -1)
w=$(printf '%s' "$clock" | sed -n 's/.*held after \([0-9]*\)s;.*/\1/p')
c=$(printf '%s' "$clock" | sed -n 's/.*clock starts at +\([0-9]*\)s.*/\1/p')
e=$(printf '%s' "$okl" | sed -n 's/.*(\([0-9]*\)s).*/\1/p')
echo "  MEASURED prep rc=$prc wall=${wall}s waited=${w:-?}s clock_start=+${c:-?}s elapsed=${e:-?}s after_hold_end=${after}s"
echo "  $clock"
echo "  $okl"
[ "$prc" = 0 ] && [ -n "$okl" ] || { echo "RESULT: ABORT label=$LABEL arm=$ARM stage=prep (rc=$prc, no 'prep_cluster OK' line) evidence=$OUT"; exit 2; }
[ -n "$w" ] && [ -n "$c" ] && [ -n "$e" ] || { echo "RESULT: ABORT label=$LABEL arm=$ARM stage=parse (no clock line: is run.sh the tree's?) evidence=$OUT"; exit 2; }
if [ "$w" -lt $((HOLD_S / 2)) ]; then
    echo "RESULT: ABORT label=$LABEL arm=$ARM stage=exposure (the prep waited ${w}s on a ${HOLD_S}s hold) evidence=$OUT"
    exit 2
fi
fails=0
if [ "$ARM" = fix ]; then
    if [ "$c" = "$w" ] && [ "$e" -le $((after + 1)) ]; then echo "  PASS the prep's elapsed leaves the wait out (${e}s <= ${after}s from the hold's end to run.sh's exit + 1; clock from +${c}s of ${w}s waited)"
    else echo "  FAIL the prep's elapsed counts the wait (${e}s against ${after}s after the hold's end; clock from +${c}s of ${w}s waited)"; fails=1; fi
else
    if [ "$c" = 0 ] && [ "$e" -gt $((after + 1)) ]; then echo "  PASS (control) the prep's elapsed counts the wait (${e}s > ${after}s from the hold's end to run.sh's exit + 1; clock from +${c}s)"
    else echo "  FAIL (control) the prep's elapsed left the wait out (${e}s against ${after}s after the hold's end; clock from +${c}s)"; fails=1; fi
fi
echo "RESULT: $([ "$fails" = 0 ] && echo PASS || echo FAIL) label=$LABEL arm=$ARM config=$CONFIG group=$GROUP hold_s=$HOLD_S wall_s=$wall waited_s=$w clock_start_s=$c elapsed_s=$e after_hold_end_s=$after evidence=$OUT"
[ "$fails" = 0 ]
