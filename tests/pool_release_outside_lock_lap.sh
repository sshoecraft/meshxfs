#!/bin/bash
# pool_release_outside_lock_lap.sh — does an allocation's release of a finished
# allocation hold the pool lock while its initiator-group write waits for a SAN
# fault to end?  (D-LUN-POOL-LOCK-WAIT-OVER-60S-REFUSES-A-PREP-WHILE-ANOTHER-LANE-HOLDS-IT,
# hypothesis H-LP2.)
#
# tools/lun_pool.sh release empties a LUN's initiator group through set_initiators,
# whose scst_quiet_begin waits until no guest is paused, no SAN link is down and
# no netem mute is in effect anywhere on the host.  This lap puts one such fault
# in effect for FAULT_S, starts an alloc X that must release a finished
# allocation (X's node holds one of the other block size, so it is not adopted),
# and while X's release waits, times a probe P that only takes the pool lock
# (`lun_pool.sh free --owner <a pid holding nothing>`, which prints 'pool lock
# waited N s').
#
# Usage: tests/pool_release_outside_lock_lap.sh <label> <control|fix> <release node> <fault node>
#   control  X runs with LUN_POOL_RELEASE_IN_LOCK=1 (the release's work under the lock)
#   fix      X runs with the release's work outside the lock (the tool's default)
#   <release node>  a running rig VM; it ends up holding one finished allocation, alone
#   <fault node>    a running rig VM in no allocation and running nothing; it is paused
#
# FAULT_S is 25: the control's hold stays under the 60 s every other lane's alloc
# waits for the lock, so the lap refuses no one while it measures.
#
# Verdict line:
#   RESULT arm= exposed= p_wait_s= p_rc= x_rc= x_release_where= x_group_s= verdict=
#   EXPOSED  X's release waited for the fault: its initiator group took >= FAULT_S - 8 s
#   control  REPRODUCED when P waited >= FAULT_S - 10 s (the lock held through X's wait)
#   fix      PASS when P waited <= 2 s
# Exit: 0 when the arm read as its rule expects (control reproduced, fix passed), 1 when
# it read otherwise, 2 when unexposed or the lap could not run.
set -u
REPO=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
POOL_SH="$REPO/tools/lun_pool.sh"
VIRSH="virsh -c qemu:///system"
LABEL=${1:?usage: $0 <label> <control|fix> <release node> <fault node>}
ARM=${2:?arm}; RN=${3:?release node}; FN=${4:?fault node}
case "$ARM" in control|fix) ;; *) echo "arm is control or fix"; exit 2 ;; esac
FAULT_S=25
# X: two ssh logouts and a guard read (~2 s) before its release waits, then
# after the fault its group write, a register, the initiator read and a login
# (~10 s); twice that over the fault
X_BOUND=$(( FAULT_S + 60 ))
OUT="/mxfs/evidence/$(date -u +%Y%m%dT%H%M%SZ)_poolrel_$LABEL"
mkdir -p "$OUT" || exit 2
say() { echo "[$(date -u +%H:%M:%S)] $*" | tee -a "$OUT/lap.log"; }
die2() { say "ABORT: $*"; echo "RESULT arm=$ARM exposed=0 verdict=ABORT" | tee -a "$OUT/lap.log"; exit 2; }
SLEEPERS=()
cleanup() {
    [ "$($VIRSH domstate "$FN" 2>/dev/null)" = paused ] && $VIRSH resume "$FN" >/dev/null 2>&1
    [ "${#SLEEPERS[@]}" -gt 0 ] && kill "${SLEEPERS[@]}" 2>/dev/null
    return 0
}
trap cleanup EXIT
# an owner for an allocation: a process that lives until the lap ends it (its
# output closed, so nothing waits on it)
new_owner() { sleep 900 >/dev/null 2>&1 & OWNER_PID=$!; SLEEPERS+=("$OWNER_PID"); }

for n in "$RN" "$FN"; do
    [ "$($VIRSH domstate "$n" 2>/dev/null)" = running ] || die2 "$n is not running"
done
"$POOL_SH" status > "$OUT/status_before.txt" 2>&1
[ -z "$("$POOL_SH" faults 2>/dev/null)" ] || die2 "a SAN fault is already in effect: $("$POOL_SH" faults | tr '\n' ' ')"

# The release node's finished allocation, alone: the block size it holds
# decides X's, the other one.  The setup bind releases whatever allocation held
# the release node before (and with it any other node that allocation held).
line=$(awk -v n="$RN" 'NR > 1 && $6 == n && $5 == "kept" {print}' "$OUT/status_before.txt" | head -1)
if [ -z "$line" ]; then
    new_owner; o=$OWNER_PID
    say "setup: binding $RN alone (512) so it holds a finished allocation"
    LUN_POOL_RELEASE_IN_LOCK=0 timeout 300 "$POOL_SH" alloc --owner "$o" --what "pool_release_outside_lock_lap $LABEL setup" --block-size 512 "$RN" > "$OUT/setup_alloc.txt" 2>&1 \
        || die2 "setup alloc of $RN failed: $(tail -2 "$OUT/setup_alloc.txt" | tr '\n' ' ')"
    kill "$o"; sleep 1
    "$POOL_SH" status > "$OUT/status_before.txt" 2>&1
    line=$(awk -v n="$RN" 'NR > 1 && $6 == n && $5 == "kept" {print}' "$OUT/status_before.txt" | head -1)
    [ -n "$line" ] || die2 "$RN holds no finished allocation after the setup bind"
fi
# the fault node must hold nothing: a release's logout of it would wait on a paused guest
awk -v n="$FN" 'NR > 1 && ("," $6 ",") ~ ("," n ",") {print}' "$OUT/status_before.txt" | grep -q . \
    && die2 "$FN is in an allocation: $(awk -v n="$FN" 'NR > 1 && ("," $6 ",") ~ ("," n ",")' "$OUT/status_before.txt")"
held_bs=$(awk '{print $4}' <<<"$line"); held_lun=$(awk '{print $1}' <<<"$line")
case "$held_bs" in 512) xbs=4096 ;; 4096) xbs=512 ;; *) die2 "unreadable block size in: $line" ;; esac
say "lap $LABEL arm $ARM: $RN holds $held_lun ($held_bs, finished); X binds $RN at $xbs and must release it; fault: $FN paused ${FAULT_S} s"

lock_lines0=$(wc -l < /home/steve/disks/pool/lock.log 2>/dev/null || echo 0)
"$POOL_SH" fault $VIRSH suspend "$FN" > "$OUT/fault.txt" 2>&1 || die2 "could not pause $FN: $(tail -1 "$OUT/fault.txt")"
tp=$SECONDS
say "$FN paused; faults now: $("$POOL_SH" faults | tr '\n' ' ')"
new_owner; xo=$OWNER_PID
inlock=0; [ "$ARM" = control ] && inlock=1
( LUN_POOL_RELEASE_IN_LOCK=$inlock timeout "$X_BOUND" "$POOL_SH" alloc --owner "$xo" --what "pool_release_outside_lock_lap $LABEL X" --block-size "$xbs" "$RN" > "$OUT/x_alloc.txt" 2>&1; echo $? > "$OUT/x_rc" ) &
xp=$!
# P once X's release is waiting: the logouts and the guard read take ~2 s.  P
# runs beside the fault, so the fault ends FAULT_S after the pause whatever P
# does: a P that waited in the foreground kept the fault, and with it the
# control's hold, past 60 s (66 s in the first plc laps).
sleep 5
say "probe P: free --owner of a pid that holds nothing (takes the pool lock, frees nothing)"
( s=$(date +%s.%N); timeout 90 "$POOL_SH" free --owner 4000000000 > "$OUT/p_free.txt" 2>&1; echo "$? $s $(date +%s.%N)" > "$OUT/p_rc" ) &
pp=$!
left=$(( FAULT_S - (SECONDS - tp) )); [ "$left" -gt 0 ] && sleep "$left"
$VIRSH resume "$FN" > "$OUT/resume.txt" 2>&1 || say "resume of $FN said: $(tail -1 "$OUT/resume.txt")"
say "$FN resumed $(( SECONDS - tp )) s after the pause"
wait "$pp"
read -r prc ps pe < "$OUT/p_rc"
pwall=$(awk -v a="$ps" -v b="$pe" 'BEGIN {printf "%d", b - a + 0.5}')
# how long P waited for the lock: its own 'waited N s', or the whole bound when
# it gave up ('pool lock not taken in N s'), which is the record's symptom
pwait=$(sed -n 's/^lun_pool: pool lock waited \([0-9]*\) s$/\1/p' "$OUT/p_free.txt" | tail -1)
refused=$(sed -n 's/.*pool lock not taken in \([0-9]*\) s.*/\1/p' "$OUT/p_free.txt" | tail -1)
[ -n "$refused" ] && pwait=$refused
pwait=${pwait:-0}
say "P rc=$prc wall=${pwall}s pool lock waited ${pwait}s${refused:+ and gave up}: $(tr '\n' ' ' < "$OUT/p_free.txt" | cut -c1-200)"
wait "$xp"
xrc=$(cat "$OUT/x_rc" 2>/dev/null || echo none)
say "X rc=$xrc: $(grep -a -E 'release of|POOL_LUN|lun_pool:' "$OUT/x_alloc.txt" | tr '\n' ' ' | cut -c1-400)"
kill "$xo" 2>/dev/null
sed -n "$((lock_lines0 + 1)),\$p" /home/steve/disks/pool/lock.log > "$OUT/lock_log_lap.txt" 2>/dev/null
rel=$(grep -a -E "release of $held_lun took" "$OUT/x_alloc.txt" | tail -1)
where=$(grep -a -o -E "(inside|outside) the pool lock \(pid [0-9]+\): release of $held_lun" "$OUT/lock_log_lap.txt" | tail -1 | awk '{print $1}')
group_s=$(sed -n 's/.*initiator group \([0-9]*\) s.*/\1/p' <<<"$rel")
exposed=0; [ -n "$group_s" ] && [ "$group_s" -ge $(( FAULT_S - 8 )) ] && exposed=1
verdict=UNEXPOSED
if [ "$exposed" = 1 ]; then
    if [ "$ARM" = control ]; then
        [ "$pwait" -ge $(( FAULT_S - 10 )) ] && verdict=REPRODUCED || verdict=NOT_REPRODUCED
    else
        [ "$pwait" -le 2 ] && [ "$prc" = 0 ] && verdict=PASS || verdict=FAIL
    fi
fi
"$POOL_SH" status > "$OUT/status_after.txt" 2>&1
say "RESULT arm=$ARM exposed=$exposed p_wait_s=$pwait p_wall_s=$pwall p_refused=${refused:-0} p_rc=$prc x_rc=$xrc x_release_where=${where:-none} x_group_s=${group_s:-none} verdict=$verdict"
case "$verdict" in REPRODUCED|PASS) exit 0 ;; UNEXPOSED) exit 2 ;; *) exit 1 ;; esac
