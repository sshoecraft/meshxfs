#!/bin/bash
# tests/chk_unrunnable_checker_check.sh — does the cold check ABORT, instead of
# handing its caller a verdict, when the checker could not be executed?
# (D-COLD-CHECK-TAKES-AN-UNRUNNABLE-CHECKER-RC-127-AS-THE-CHECKERS-VERDICT)
#
# WHY THIS EXISTS.  tests/lib/rig.sh mxfs_chk_on_node runs the offline checker
# on a node and hands its rc to the caller.  On 2026-10-10 a make clean in the
# tree the nodes run had removed tools/chk_mxfs, the shell's own rc 127 matched
# the capture shape '^CHK_RC=[0-9]+ ms=[0-9]+$', and crash_audit's cold check
# read it as the checker's verdict (tests/death/crash_audit.sh grades 127 as a
# structural FAIL nobody measured).  chk_mxfs itself exits only 0/1/2/4/8/9, so
# 126/127 are never its answer.  The guard: rc 126/127 ABORTs with
# stage=checker; MXFS_CHK_UNRUNNABLE_ABORT=0 passes it through as before (the
# same-build control).  MXFS_CHK_BIN names the checker on the node.
#
# SHAPE (two nodes, N the first):
#   0. both nodes up (lab_power, its own bound), the pair prepped (run.sh
#      prep_cluster): N mounted, its device resolved and bound.
#   1. guard: MXFS_CHK_BIN=<a path that does not exist on N> --geometry.
#      PASS when the call exits 2 printing 'stage=checker' and its capture
#      holds CHK_RC=127.
#   2. control: the same with MXFS_CHK_UNRUNNABLE_ABORT=0.  REPRODUCED when the
#      call returns 0 with CHK_RC=127 in its capture (the 2026-10-10 path: rc
#      127 reaches the caller as the checker's answer).
#   3. real: the real checker, --geometry (a point read a node holding the
#      device may make: chk_mxfs answers it before its exclusive-open check).
#      PASS when the call returns 0 with CHK_RC=0: the guard leaves a checker
#      that ran alone.
# Verdict: PASS when 1 and 3 PASS and 2 REPRODUCED; FAIL otherwise.
#
# the budget rule (derived): A and B up before the prep, bound 102 s (twice the
# 51 s worst group power-up of the 2026-10-24 lanes, as
# tests/boot_scan_kill_lap.sh) + the prep of two nodes, 43 s measured twice
# over, 86 s + the device resolution 20 s + three calls, each one ssh round and
# a geometry read (milliseconds) or a failed exec, bounded 60 s each, 180 s +
# slack for the evidence 30 s = about 420 s.
#
# Usage: tests/chk_unrunnable_checker_check.sh <label>
# Env:   MXFS_NODE_LIST (two nodes, N first), MXFS_CONFIG, MXFS_GROUP
# Leaves the pair prepped and mounted.
# Exit 0 PASS, 1 FAIL, 2 ABORT.
set -u
LABEL=${1:?label}
HERE="$(cd "$(dirname "$0")" && while { [ ! -f run.sh ] || [ ! -f tools/mxfs_lab.sh ]; } && [ "$(pwd)" != / ]; do cd ..; done; pwd)"
[ -f "$HERE/tools/mxfs_lab.sh" ] || { echo "ABORT: no tree root above $0"; exit 2; }
cd "$HERE" || exit 2
export MXFS_NODE_LIST=${MXFS_NODE_LIST:?MXFS_NODE_LIST (two nodes)}
export MXFS_CONFIG=${MXFS_CONFIG:-2/net/mesh/direct}
IFS=, read -r -a ALL <<<"$MXFS_NODE_LIST"
[ "${#ALL[@]}" = 2 ] || { echo "ABORT: MXFS_NODE_LIST names ${#ALL[@]} nodes, the check needs 2"; exit 2; }
N=${ALL[0]}; B=${ALL[1]}
OUT=/mxfs/evidence/$(date -u +%Y%m%dT%H%M%SZ)_chkunrun_$LABEL
mkdir -p "$OUT"
export LABEL OUT
fails=0
. "$HERE/tests/lib/rig.sh"
echo "=== chk_unrunnable_checker_check label=$LABEL config=$MXFS_CONFIG N=$N B=$B $(date -u +%FT%TZ) ==="
s0=$(date +%s)
el() { echo $(( $(date +%s) - s0 )); }
abort() { echo "ABORT: $2"; echo "RESULT: ABORT label=$LABEL stage=$1 evidence=$OUT"; exit 2; }

# ---- 0. the pair up, prepped, N's device bound
. "$HERE/tests/lib/lap_wait_bound.sh"
lap_wait_bounded 102 $((102 + 240)) "$OUT/power_up.waits" scripts/lab_power.sh up "$N" "$B" < /dev/null > "$OUT/power_up.log" 2>&1
urc=$?
echo "STAGE power-up rc=$urc wall=$(el)s waited=$(lap_wait_total "$OUT/power_up.waits")s $(tail -1 "$OUT/power_up.log" | cut -c1-140)"
[ $urc = 0 ] || abort power-up "power-up of $N $B rc=$urc ($OUT/power_up.log)"
GROUPARG=()
[ -n "${MXFS_GROUP:-}" ] && GROUPARG=(--group "$MXFS_GROUP")
MXFS_FORCE_PREP=1 timeout -k 10 86 ./run.sh "$MXFS_CONFIG" "${GROUPARG[@]}" prep_cluster < /dev/null > "$OUT/prep.log" 2>&1
prc=$?
echo "STAGE prep rc=$prc wall=$(el)s  $(grep -am1 'prep OK\|FAIL' "$OUT/prep.log" | cut -c1-140)"
[ $prc = 0 ] || abort prep "prep_cluster rc=$prc"
DEV=$(rs 15 "$N" "awk '\$2 == \"/mnt/shared\" && \$3 == \"mxfs\" {print \$1}' /proc/mounts | head -1" | tr -d '\r\n')
[ -n "$DEV" ] || abort device "$N has no mxfs mount at /mnt/shared after the prep"
export MXFS_DEV=$DEV
( mxfs_dev_resolve "$N" ) > "$OUT/resolve.txt" 2>&1 || abort device "the device of $N did not resolve: $(tail -2 "$OUT/resolve.txt" | tr '\n' ' ' | cut -c1-240)"
mxfs_dev_resolve "$N" > /dev/null 2>&1
export MXFS_DEV_RESOLVED MXFS_DEV_WWID MXFS_DEV_FSID MXFS_DEV_SOURCE
echo "STAGE $N device $MXFS_DEV_RESOLVED wwid=$MXFS_DEV_WWID fsid=$MXFS_DEV_FSID"

# one call of mxfs_chk_on_node in a child shell (its ABORT exits that shell),
# bounded; the call's stdout, and its capture file, kept per arm
arm() {
    local tag=$1; shift
    timeout -k 5 60 env "$@" bash -c '. tests/lib/rig.sh; mxfs_chk_on_node "$1" "$2" "$3" --geometry' arm "$N" "$OUT/$tag.cap" "the $tag arm's checker call" > "$OUT/$tag.out" 2>&1
    echo $?
}
MISSING=/src/mxfs/tools/chk_mxfs.absent-$LABEL

# ---- 1. guard on: a checker that cannot be executed ABORTs
rc1=$(arm guard MXFS_CHK_BIN="$MISSING")
c1=$(mxfs_chk_rc "$OUT/guard.cap" 2>/dev/null)
echo "STAGE guard: call rc=$rc1 capture CHK_RC=${c1:-none} $(grep -a -m1 '^ABORT:' "$OUT/guard.out" | cut -c1-200)"
ck "guard: the call ABORTed (exit 2)" "$rc1" 2
ck "guard: the ABORT names the checker stage" "$(grep -ac 'RESULT: ABORT .*stage=checker' "$OUT/guard.out")" 1
ck "guard: the capture holds the shell's rc 127" "${c1:-none}" 127

# ---- 2. guard off (the control): rc 127 reaches the caller as a verdict
rc2=$(arm control MXFS_CHK_BIN="$MISSING" MXFS_CHK_UNRUNNABLE_ABORT=0)
c2=$(mxfs_chk_rc "$OUT/control.cap" 2>/dev/null)
echo "STAGE control: call rc=$rc2 capture CHK_RC=${c2:-none}"
ctl=REPRODUCED
[ "$rc2" = 0 ] && [ "${c2:-none}" = 127 ] && [ "$(grep -ac 'stage=checker' "$OUT/control.out")" = 0 ] || ctl=NOT-REPRODUCED
echo "  $ctl the control handed rc ${c2:-none} to its caller (call rc=$rc2)"
[ $ctl = REPRODUCED ] || fails=$((fails+1))

# ---- 3. the real checker: left alone by the guard
rc3=$(arm real)
c3=$(mxfs_chk_rc "$OUT/real.cap" 2>/dev/null)
echo "STAGE real: call rc=$rc3 capture CHK_RC=${c3:-none} $(grep -a -m1 -E 'agcount|agblocks|blocksize' "$OUT/real.cap" | cut -c1-160)"
ck "real: the call returned (no ABORT)" "$rc3" 0
ck "real: the checker answered rc 0" "${c3:-none}" 0

echo "RESULT: $( [ $fails = 0 ] && echo PASS || echo FAIL ) label=$LABEL control=$ctl fails=$fails wall=$(el)s evidence=$OUT"
[ $fails = 0 ]
