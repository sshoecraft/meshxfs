#!/bin/bash
# tests/lap_queue_wait_check.sh — check that tests/lap_queue.sh bounds a lap by
# its own work and not by the time the lap waited on a lock another lane held
# (D-LAP-QUEUE-BOUND-COUNTS-OTHER-LANES-LOCK-WAITS), and that a lap bounding its
# own prep the same way (tests/fenced_ledger_rig_lap.sh) passes the prep's waits
# up to the queue's bound.
#
# THE WAITS ARE THE REAL ONES.  Each waiting lap takes its lock with
# tests/lib/runlock.sh's runlock_take, the function run.sh's configuration lock
# goes through and the one that writes the wait to MXFS_LAP_WAIT_FILE, while a
# process the lap started holds that lock for HOLD seconds, as another lane's
# run.sh would.  Nothing touches the rig.  Each lap has its own lock file, so a
# lap killed with its holder still running cannot hold up the next one.
#
# Two queues, one after the other, every lap with the bound BOUND:
#   control (LAPQ_WAIT_BOUND=0, the bare timeout)
#     c1  waits HOLD, then works WORK            killed at BOUND, waited > 0
#     c2  waits 0, works OVER (> BOUND)          killed at BOUND, waited 0
#   fix (the default)
#     f1  waits HOLD, then works WORK            ends with its RESULT, waited ~ HOLD
#     f2  waits 0, works OVER                    killed at BOUND: its own work is bounded
#     f3  its prep (lap_wait_bounded, its own bound INNER) waits HOLD, then
#         it works WORK                          ends with its RESULT, waited ~ HOLD
#     f4  waits HOLD, then works OVER            killed at BOUND + HOLD
#     f5  f3 with LAP_WAIT_MIRROR=0, the prep's waits kept from the queue (the
#         control of that part)                  killed at BOUND, waited 0
# Each lap's QUEUE line is graded; RESULT: PASS only when every lap matches.
#
# BOUND.  The laps are sleeps: control 16 + 16 s, fix 30 + 16 + 30 + 40 + 16 s,
# 164 s, plus up to 5 s a lap for the queue's 1 s poll and the starts: 200 s.
#
# Usage: tests/lap_queue_wait_check.sh                (caller bound 200 s)
#        tests/lap_queue_wait_check.sh lap <lock> <hold s> <work s> <label>
#        tests/lap_queue_wait_check.sh nested <lock> <hold s> <work s> <label> <inner bound s>
set -u
cd "$(dirname "$0")/.." || exit 2
HOLD=25 WORK=5 OVER=40 BOUND=15 INNER=10 CAP=60

lap_body() {  # <lock> <hold s> <work s> <label>
    local lock=$1 hold=$2 work=$3 label=$4 i
    if [ "$hold" -gt 0 ]; then
        ( exec 9>>"$lock"; flock -x 9 && sleep "$hold" ) &
        # wait until the holder has it: a probe that still gets the lock means not yet
        for i in $(seq 1 100); do
            flock -n -x "$lock" true || break
            sleep 0.1
        done
        flock -n -x "$lock" true && { echo "RESULT: ABORT label=$label stage=holder (the holder never took $lock)"; exit 2; }
    fi
    . tests/lib/runlock.sh
    runlock_take "$lock" exclusive "lap_queue_wait_check $label" "$CAP" \
        || { echo "RESULT: ABORT label=$label stage=lock (not taken in ${CAP}s)"; exit 2; }
    sleep "$work"
    echo "RESULT: PASS label=$label hold=${hold}s work=${work}s"
}

case ${1:-} in
    lap)
        lap_body "$2" "$3" "$4" "$5"
        exit $? ;;
    nested)
        . tests/lib/lap_wait_bound.sh
        lap_wait_bounded "$6" $(( $6 + 600 )) "/mxfs/evidence/lqwc_${5}_prep.waits" \
            tests/lap_queue_wait_check.sh lap "$2" "$3" 0 "$5.prep" > "/mxfs/evidence/lqwc_${5}_prep.log" 2>&1
        prc=$?
        [ "$prc" = 0 ] || { echo "RESULT: ABORT label=$5 stage=prep rc=$prc"; exit 2; }
        echo "STAGE prep rc=0 waited=$(lap_wait_total "/mxfs/evidence/lqwc_${5}_prep.waits")s"
        sleep "$4"
        echo "RESULT: PASS label=$5 prep_hold=${3}s work=${4}s"
        exit 0 ;;
    '') ;;
    *) echo "usage: $0 [lap <lock> <hold> <work> <label> | nested <lock> <hold> <work> <label> <inner bound>]" >&2; exit 2 ;;
esac

STAMP=$(date -u +%Y%m%dT%H%M%SZ)
CTL=lqwc${STAMP}c FIX=lqwc${STAMP}f
LK=/tmp/mxfs_lqwc.$STAMP
QC=/mxfs/evidence/lapq_$CTL.queue QF=/mxfs/evidence/lapq_$FIX.queue
S=tests/lap_queue_wait_check.sh
cat > "$QC" <<EOF
# tests/lap_queue_wait_check.sh, the control queue (LAPQ_WAIT_BOUND=0)
$BOUND $S lap $LK.c1.lock $HOLD $WORK ${CTL}1
$BOUND $S lap $LK.c2.lock 0 $OVER ${CTL}2
EOF
cat > "$QF" <<EOF
# tests/lap_queue_wait_check.sh, the fix queue
$BOUND $S lap $LK.f1.lock $HOLD $WORK ${FIX}1
$BOUND $S lap $LK.f2.lock 0 $OVER ${FIX}2
$BOUND $S nested $LK.f3.lock $HOLD $WORK ${FIX}3 $INNER
$BOUND $S lap $LK.f4.lock $HOLD $OVER ${FIX}4
$BOUND LAP_WAIT_MIRROR=0 $S nested $LK.f5.lock $HOLD $WORK ${FIX}5 $INNER
EOF
unset MXFS_CONFIG_LOCK_WAIT_S MXFS_LAP_WAIT_FILE LAP_WAIT_BOUND LAP_WAIT_MIRROR
echo "control queue $CTL, fix queue $FIX (bound ${BOUND}s, hold ${HOLD}s, work ${WORK}s, overrun ${OVER}s)"
LAPQ_WAIT_BOUND=0 LAPQ_VMHOLD=0 tests/lap_queue.sh "$CTL" "$QC"
LAPQ_VMHOLD=0 tests/lap_queue.sh "$FIX" "$QF"

bad=0
grade() {  # <label> <lap n> <want rc> <wall min> <wall max> <waited min> <waited max> <want RESULT 1|0> <what>
    local l line rc wall waited res=0 ok=1
    line=$(grep -a "^QUEUE lap=$2 rc=" "/mxfs/evidence/lapq_$1.log" | tail -1)
    # anchored: a lap's RESULT text later on the line may carry its own rc=
    rc=$(sed -nE 's/^QUEUE lap=[0-9]+ rc=([0-9]+) .*/\1/p' <<< "$line")
    wall=$(sed -nE 's/^QUEUE lap=[0-9]+ rc=[0-9]+ wall=([0-9]+)s .*/\1/p' <<< "$line")
    waited=$(sed -nE 's/^QUEUE lap=[0-9]+ rc=[0-9]+ wall=[0-9]+s waited=([0-9]+)s .*/\1/p' <<< "$line")
    case $line in *"RESULT: PASS"*) res=1 ;; esac
    [ "$rc" = "$3" ] || ok=0
    [ -n "$wall" ] && [ "$wall" -ge "$4" ] && [ "$wall" -le "$5" ] || ok=0
    [ -n "$waited" ] && [ "$waited" -ge "$6" ] && [ "$waited" -le "$7" ] || ok=0
    [ "$res" = "$8" ] || ok=0
    l=$1$2
    if [ "$ok" = 1 ]; then echo "  ok   $l rc=$rc wall=${wall}s waited=${waited}s result=$res: $9"
    else echo "  FAIL $l rc=$rc wall=${wall:-?}s waited=${waited:-?}s result=$res, wanted rc=$3 wall ${4}-${5}s waited ${6}-${7}s result=$8: $9"; bad=$((bad+1)); fi
}
echo "grades (from /mxfs/evidence/lapq_$CTL.log and lapq_$FIX.log):"
grade "$CTL" 1 124 $BOUND $((BOUND+5)) 10 $((BOUND+2)) 0 "control: the waiting lap is killed at its bound"
grade "$CTL" 2 124 $BOUND $((BOUND+5)) 0 0 0 "control: an overrun is killed at its bound"
grade "$FIX" 1 0 $((HOLD+WORK-2)) $((HOLD+WORK+5)) $((HOLD-3)) $((HOLD+2)) 1 "fix: the waiting lap ends with its verdict"
grade "$FIX" 2 124 $BOUND $((BOUND+5)) 0 0 0 "fix: an overrun with no wait is still killed at its bound"
grade "$FIX" 3 0 $((HOLD+WORK-2)) $((HOLD+WORK+5)) $((HOLD-3)) $((HOLD+2)) 1 "fix: a prep's own bounded wait reaches the queue's bound"
grade "$FIX" 4 124 $((BOUND+HOLD-3)) $((BOUND+HOLD+5)) $((HOLD-3)) $((HOLD+2)) 0 "fix: a waiting lap that overruns ends at bound + waits"
grade "$FIX" 5 124 $BOUND $((BOUND+5)) 0 0 0 "mirror control: the prep's waits kept from the queue, killed at its bound"
if [ "$bad" = 0 ]; then echo "RESULT: PASS lap_queue_wait_check control=$CTL fix=$FIX"
else echo "RESULT: FAIL lap_queue_wait_check failed=$bad control=$CTL fix=$FIX"; exit 1; fi
