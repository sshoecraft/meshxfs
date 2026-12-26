#!/bin/bash
# tests/noino_prep_lockwait_lap.sh — one lap of
# D-NOINO-LAP-OUTER-PREP-BOUND-COUNTS-LOCK-WAITS-AND-CONTENTION: does
# tests/noino_fence_efd_hold_lap.sh reach a verdict when its configuration's
# lock is held by another run as its prep starts?
#
# The noino lap used to wrap run.sh prep_cluster in an outer 'timeout -k 10 120',
# derived from an idle pair's prep (53-104 s).  That bound also counted the wait
# for the configuration lock behind another lane's prep of the same
# configuration, so a lap that measured nothing ended 'RESULT: ABORT
# stage=prep' (nr2's nrkc2b and nrkf2b).  The fix drops the outer bound and
# requires run.sh's own 'prep_cluster OK', whose budget counts the lock and boot
# waits; NOINO_PREP_OUTER_S=120 puts the old bound back.
#
# SHAPE.  tests/config_lock_hold.sh takes the lap's configuration lock through
# tests/lib/runlock.sh, exactly as another lane's run.sh does, and holds it
# HOLD_S seconds; once it reports the lock taken the noino lap starts with
# MXFS_CONFIG_LOCK_WAIT_S=300 (so its run.sh waits for the lock instead of
# refusing) and MXFS_LAP_WAIT_FILE set, so that run.sh records when it began
# and ended its wait for the lock.
#   ARM=ctl  NOINO_PREP_OUTER_S=120, the old bound.  Expected: the lap ends
#            'RESULT: ABORT ... stage=prep' with STAGE prep rc=124 (the bound
#            cut the wait), having reached no verdict.
#   ARM=fix  no outer bound.  Expected: its run.sh took the lock only after the
#            holder let go, prep_cluster OK, and the lap reached a verdict of its
#            own (RESULT PASS, FAIL or VACUOUS; its own grade is not this lap's).
#   EXPOSED  the lap's run.sh began waiting for the configuration lock after the
#            holder took it and before the holder let it go.
# HOLD_S defaults to 140: longer than the old 120 s bound, so the control cannot
# start its prep inside it, and short enough that the fix's run.sh wait plus an
# idle pair's prep (53-104 s) stays inside run.sh's 300 s prep_cluster budget.
#
# Env: ARM (ctl|fix, required), HOLD_S (140), MXFS_NODE_LIST, MXFS_CONFIG
#      (2/disk/caw/direct, the noino lap's default), MXFS_GROUP, and anything the
#      noino lap reads.
# Caller bound, derived: the holder's take (0 s on an idle configuration) plus
# the fixed noino lap's own bound (its old 530 s less the 120 s outer prep bound
# plus run.sh's 300 s prep budget = 710 s) plus 30 s for the holder's exit:
# 740 s.  The control ends at the holder's release, under 200 s.
# Usage: ARM=ctl|fix tests/noino_prep_lockwait_lap.sh <label>
# Exit: 0 the arm's expectation met; 1 not met; 2 could not measure (holder not
#       taken, unexposed, or the fix arm's lap aborted after its prep).
set -u
LABEL=${1:?label}
ARM=${ARM:?ARM=ctl or ARM=fix}
case $ARM in ctl|fix) ;; *) echo "ARM must be ctl or fix: [$ARM]" >&2; exit 2 ;; esac
cd "$(dirname "$0")/.." || exit 2
HOLD_S=${HOLD_S:-140}
export MXFS_CONFIG=${MXFS_CONFIG:-2/disk/caw/direct}
SLUG=$(python3 tools/configuration.py shell "$MXFS_CONFIG" | sed -n 's/^CFG_SLUG=//p')
[ -n "$SLUG" ] || { echo "RESULT: ABORT label=$LABEL arm=$ARM stage=config ($MXFS_CONFIG has no slug)"; exit 2; }
LOCKF=/tmp/mxfs_config.$SLUG.lock
OUT=/mxfs/evidence/$(date -u +%Y%m%dT%H%M%SZ)_noinoplw_$LABEL
mkdir -p "$OUT"
echo "=== noino_prep_lockwait_lap label=$LABEL arm=$ARM config=$MXFS_CONFIG slug=$SLUG hold_s=$HOLD_S nodes=${MXFS_NODE_LIST:-default} group=${MXFS_GROUP:-none} $(date -u +%FT%TZ) ==="

tests/config_lock_hold.sh "$SLUG" "$HOLD_S" "noino_prep_lockwait $LABEL" > "$OUT/holder.log" 2>&1 &
hpid=$!
# the holder waits up to 300 s for the lock itself; 310 s covers that wait
w=0
until grep -q '^HOLD taken' "$OUT/holder.log" 2>/dev/null; do
    if ! kill -0 "$hpid" 2>/dev/null || [ "$w" -ge 310 ]; then
        kill "$hpid" 2>/dev/null
        echo "holder: $(tail -2 "$OUT/holder.log" 2>/dev/null | tr '\n' ' ')"
        echo "RESULT: ABORT label=$LABEL arm=$ARM stage=holder (the configuration lock was not taken) evidence=$OUT"
        exit 2
    fi
    sleep 1
    w=$((w + 1))
done
t_taken=$(sed -n 's/^HOLD taken .* t=//p' "$OUT/holder.log")
echo "HOLDER took $LOCKF at t=$t_taken (pid $hpid, held ${HOLD_S}s)"

export MXFS_LAP_WAIT_FILE=$OUT/waits.txt
: > "$MXFS_LAP_WAIT_FILE"
export MXFS_CONFIG_LOCK_WAIT_S=300
if [ "$ARM" = ctl ]; then export NOINO_PREP_OUTER_S=120; else unset NOINO_PREP_OUTER_S; fi
t_lap0=$(date +%s.%N)
tests/noino_fence_efd_hold_lap.sh "$LABEL" > "$OUT/lap.log" 2>&1
lrc=$?
t_lap1=$(date +%s.%N)

# the holder exits on its own HOLD_S after the take; 30 s more is a hang
w=0
while kill -0 "$hpid" 2>/dev/null; do
    [ "$w" -ge $((HOLD_S + 30)) ] && { kill "$hpid" 2>/dev/null; echo "holder still alive past its hold; killed"; break; }
    sleep 1
    w=$((w + 1))
done
t_rel=$(sed -n 's/^HOLD released .* t=//p' "$OUT/holder.log")
[ -n "$t_rel" ] || { echo "RESULT: ABORT label=$LABEL arm=$ARM stage=holder (no release line) evidence=$OUT"; exit 2; }

# run.sh's wait for this configuration's lock, from its own record
wb=$(awk -v f="$LOCKF" '$1 == "begin" && $NF == f {print $2, $3; exit}' "$MXFS_LAP_WAIT_FILE")
wpid=${wb%% *}; t_wb=${wb#* }
t_we=""
[ -n "$wpid" ] && t_we=$(awk -v p="$wpid" '$1 == "end" && $2 == p {print $3; exit}' "$MXFS_LAP_WAIT_FILE")
stage=$(grep -a -m1 '^STAGE prep ' "$OUT/lap.log")
result=$(grep -a -m1 '^RESULT:' "$OUT/lap.log")
prep_ok=0
pdir=$(sed -n 's/.*evidence=\([^ ]*\).*/\1/p' <<<"$result")
[ -n "$pdir" ] && grep -aq 'prep_cluster OK' "$pdir/prep.log" 2>/dev/null && prep_ok=1
echo "LAP rc=$lrc wall=$(awk -v a="$t_lap0" -v b="$t_lap1" 'BEGIN{printf "%.0f", b-a}')s $stage"
echo "LAP $result"
echo "WAIT pid=${wpid:-none} begin=${t_wb:-none} end=${t_we:-none} holder_taken=$t_taken holder_released=$t_rel prep_ok=$prep_ok"

if [ -z "$wpid" ] || ! awk -v b="$t_wb" -v t="$t_taken" -v r="$t_rel" 'BEGIN{exit !(b > t && b < r)}'; then
    echo "UNEXPOSED: the lap's run.sh did not begin waiting for $LOCKF while the holder held it"
    echo "RESULT: VACUOUS label=$LABEL arm=$ARM evidence=$OUT"
    exit 2
fi
held_ms=$(awk -v b="$t_wb" -v r="$t_rel" 'BEGIN{printf "%.0f", (r-b)*1000}')
echo "EXPOSED: the lap's run.sh waited on $LOCKF from t=$t_wb, ${held_ms} ms before the holder let go"

fails=0
if [ "$ARM" = ctl ]; then
    # the old bound must have cut the wait: an ABORT at prep, rc 124, no verdict
    grep -q 'stage=prep' <<<"$result" && grep -q '^RESULT: ABORT' <<<"$result" \
        || { echo "NOT MET: the control reached [$result], not an ABORT at prep"; fails=$((fails+1)); }
    grep -q 'rc=124' <<<"$stage" \
        || { echo "NOT MET: the control's prep stage was [$stage], not the outer bound's rc=124"; fails=$((fails+1)); }
else
    case $result in
        'RESULT: PASS'*|'RESULT: FAIL'*|'RESULT: VACUOUS'*) ;;
        'RESULT: ABORT'*stage=prep*)
            echo "NOT MET: the fix still ABORTed at prep: [$result] [$stage]"; fails=$((fails+1)) ;;
        *)
            echo "the fix's lap ended [$result] after its prep, which is not this lap's measurement"
            echo "RESULT: ABORT label=$LABEL arm=$ARM stage=lap evidence=$OUT"
            exit 2 ;;
    esac
    [ "$prep_ok" = 1 ] || { echo "NOT MET: no 'prep_cluster OK' in the lap's prep.log"; fails=$((fails+1)); }
    if [ -z "$t_we" ] || ! awk -v e="$t_we" -v r="$t_rel" 'BEGIN{exit !(e >= r - 1)}'; then
        echo "NOT MET: run.sh's wait ended at [${t_we:-never}], not after the holder let go at $t_rel"
        fails=$((fails+1))
    fi
fi
if [ "$fails" = 0 ]; then
    echo "RESULT: PASS label=$LABEL arm=$ARM fails=0 evidence=$OUT"
    exit 0
fi
echo "RESULT: FAIL label=$LABEL arm=$ARM fails=$fails evidence=$OUT"
exit 1
