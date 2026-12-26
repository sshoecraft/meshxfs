#!/bin/bash
# tests/lab_power_lock_wait_check.sh — does a lap's power-up bound leave out the
# time scripts/lab_power.sh waits on another lane's host power lock?
# (D-LAB-POWER-HOST-LOCK-WAIT-COUNTED-AGAINST-LAP-POWER-UP-BOUNDS)
#
# WHY THIS EXISTS.  lab_power.sh holds /tmp/mxfs_host_powerup.lock exclusive for
# a whole power-up and waits for it (flock -x -w BOOT_S, 240 s).  Laps bounded
# their power-up with a bare `timeout 102 scripts/lab_power.sh up`, so another
# lane's power-up counted against the lap's own bound: lap bskf3 of lapq_bsk1
# (2026-11-05) was killed at 102 s with an empty log.  The fix: lab_power.sh
# writes its lock wait to MXFS_LAP_WAIT_FILE, and the laps bound the power-up
# with lap_wait_bounded (tests/lib/lap_wait_bound.sh), which takes the recorded
# waits out of the bound.  LAP_WAIT_BOUND=0 runs the bare timeout: the control.
#
# SHAPE (one node N that is already running: lab_power.sh up takes the lock for
# any up, then finds N running, so nothing is booted and nothing changes on N):
#   0. unlocked: lap_wait_bounded BOUND_S ... up N.  Its wall W0 is the up's own
#      time; ABORT unless it returned 0 inside BOUND_S.
#   1. control: a holder takes the lock exclusive for HOLD_S, then
#      LAP_WAIT_BOUND=0 lap_wait_bounded BOUND_S ... up N.  REPRODUCED when it
#      ended rc 124 near BOUND_S, still waiting on the lock.
#   2. fix: the holder again for HOLD_S, then lap_wait_bounded BOUND_S
#      BOUND_S+240 ... up N.  PASS when it returned 0, the wait file records at
#      least HOLD_S - 3 s, and its wall passed BOUND_S.
# Verdict: PASS when 2 PASS and 1 REPRODUCED; FAIL otherwise.
# BOUND_S (102, the laps' bound) and HOLD_S (150, the record's plan) may be
# scaled for a quick check (HOLD_S > BOUND_S + 5, BOUND_S > 2 x W0); the
# acceptance is the same.  Holding the lock delays any other lane's power-up or
# preflight by up to HOLD_S, which they record and leave out of their own bounds.
#
# the budget rule (derived): W0 (seconds: a state read and an ssh answer) bound
# BOUND_S + the control BOUND_S + 10 (its kill) + the fix HOLD_S + W0, each
# bounded by its own call, about 3 x BOUND_S + HOLD_S + 30 s.
#
# Usage: tests/lab_power_lock_wait_check.sh <label> <running node>
# Env:   BOUND_S (102), HOLD_S (150)
# Exit 0 PASS, 1 FAIL, 2 ABORT.
set -u
LABEL=${1:?label}
N=${2:?a node that is running}
BOUND_S=${BOUND_S:-102}
HOLD_S=${HOLD_S:-150}
cd "$(dirname "$0")/.." || exit 2
OUT=/mxfs/evidence/$(date -u +%Y%m%dT%H%M%SZ)_powerlockwait_$LABEL
mkdir -p "$OUT"
LOCK=/tmp/mxfs_host_powerup.lock
. tests/lib/lap_wait_bound.sh
fails=0
abort() { echo "ABORT: $1"; echo "RESULT: ABORT label=$LABEL evidence=$OUT"; exit 2; }
echo "=== lab_power_lock_wait_check label=$LABEL node=$N bound=${BOUND_S}s hold=${HOLD_S}s $(date -u +%FT%TZ) ==="
[ "$HOLD_S" -gt $((BOUND_S + 5)) ] || abort "HOLD_S ($HOLD_S) must exceed BOUND_S + 5 ($((BOUND_S + 5))) for the control to meet its bound"
st=$(timeout 15 virsh -c qemu:///system domstate "$N" 2>/dev/null | head -1)
[ "$st" = running ] || abort "$N is '$st', not running: this check must boot nothing"

# hold the lock exclusive for HOLD_S, as another lane's power-up would; the
# holder's own wait for the lock (a lane powering up now) is not timed.  The
# holder execs the sleep that owns the locked descriptor, so killing $HP
# releases the lock: a `flock <file> sleep` killed leaves its sleep child holding
# the inherited descriptor (check plw2: the fix arm waited 38 s on a 25 s hold)
hold() {
    ( exec 8>>"$LOCK"; flock -x 8; exec sleep "$HOLD_S" ) &
    HP=$!
    local i
    for i in $(seq 1 600); do
        flock -n -x "$LOCK" true 2>/dev/null || return 0   # held by the holder
        kill -0 "$HP" 2>/dev/null || abort "the lock holder exited before it held the lock"
        sleep 0.5
    done
    abort "the lock holder did not take the lock in 300 s"
}

# ---- 0. unlocked
t=$(date +%s.%N)
lap_wait_bounded "$BOUND_S" $((BOUND_S + 240)) "$OUT/unlocked.waits" scripts/lab_power.sh up "$N" < /dev/null > "$OUT/unlocked.log" 2>&1
rc0=$?
w0=$(python3 -c "import sys; print(round(float(sys.argv[2]) - float(sys.argv[1]), 1))" "$t" "$(date +%s.%N)")
echo "STAGE unlocked: rc=$rc0 wall=${w0}s waited=$(lap_wait_total "$OUT/unlocked.waits")s ($(tail -1 "$OUT/unlocked.log" | cut -c1-120))"
[ "$rc0" = 0 ] || abort "the unlocked power-up of the running $N returned $rc0"
python3 -c "import sys; sys.exit(0 if 2 * float(sys.argv[1]) < float(sys.argv[2]) else 1)" "$w0" "$BOUND_S" \
    || abort "the unlocked power-up took ${w0}s: BOUND_S ($BOUND_S) must exceed twice that"

# ---- 1. control: the bare bound, the lock held
hold
t=$(date +%s.%N)
LAP_WAIT_BOUND=0 lap_wait_bounded "$BOUND_S" $((BOUND_S + 240)) "$OUT/control.waits" scripts/lab_power.sh up "$N" < /dev/null > "$OUT/control.log" 2>&1
rc1=$?
w1=$(python3 -c "import sys; print(round(float(sys.argv[2]) - float(sys.argv[1]), 1))" "$t" "$(date +%s.%N)")
kill "$HP" 2>/dev/null; wait "$HP" 2>/dev/null
echo "STAGE control: rc=$rc1 wall=${w1}s waited=$(lap_wait_total "$OUT/control.waits")s log=[$(tr '\n' ' ' < "$OUT/control.log" | cut -c1-120)]"
ctl=NOT-REPRODUCED
[ "$rc1" = 124 ] && ctl=REPRODUCED
echo "  $ctl the bare ${BOUND_S} s bound ended the power-up while it waited on the lock (rc=$rc1)"
[ $ctl = REPRODUCED ] || fails=$((fails + 1))

# ---- 2. fix: the wait-aware bound, the lock held
hold
t=$(date +%s.%N)
lap_wait_bounded "$BOUND_S" $((BOUND_S + 240)) "$OUT/fix.waits" scripts/lab_power.sh up "$N" < /dev/null > "$OUT/fix.log" 2>&1
rc2=$?
w2=$(python3 -c "import sys; print(round(float(sys.argv[2]) - float(sys.argv[1]), 1))" "$t" "$(date +%s.%N)")
kill "$HP" 2>/dev/null; wait "$HP" 2>/dev/null
wt2=$(lap_wait_total "$OUT/fix.waits")
echo "STAGE fix: rc=$rc2 wall=${w2}s waited=${wt2}s ($(grep -a 'host power lock' "$OUT/fix.log" | tail -1 | cut -c1-120))"
if [ "$rc2" = 0 ]; then echo "  PASS the wait-aware bound let the power-up finish (rc 0)"; else echo "  FAIL the wait-aware bound let the power-up finish got rc=$rc2"; fails=$((fails + 1)); fi
if [ "$wt2" -ge $((HOLD_S - 3)) ] 2>/dev/null; then echo "  PASS lab_power.sh recorded its lock wait (${wt2}s >= $((HOLD_S - 3)))"; else echo "  FAIL lab_power.sh recorded its lock wait got=${wt2:-none} want>=$((HOLD_S - 3))"; fails=$((fails + 1)); fi
if python3 -c "import sys; sys.exit(0 if float(sys.argv[1]) > float(sys.argv[2]) else 1)" "$w2" "$BOUND_S"; then
    echo "  PASS the power-up ran past the bare bound (${w2}s > ${BOUND_S}s): the wait was left out of it"
else
    echo "  FAIL the power-up ran past the bare bound got=${w2}s want>${BOUND_S}s (the lock was not waited on: nothing tested)"; fails=$((fails + 1))
fi
echo "RESULT: $( [ $fails = 0 ] && echo PASS || echo FAIL ) label=$LABEL control=$ctl fails=$fails bound=${BOUND_S}s hold=${HOLD_S}s evidence=$OUT"
[ $fails = 0 ]
