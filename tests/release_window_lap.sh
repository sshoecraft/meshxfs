#!/bin/bash
# tests/release_window_lap.sh <label> -- between a release's commit and its unlock, can a task of the same node take the
# grant that is on its way out?  On a prepared 2-node rig (a '#@pool 2' lap queue's prep_cluster first).
#
# A release sets the inode's mode to "none", drains once more, and unlocks.  Until the unlock the lock manager answers this
# node "already granted".  A local task let in there writes under a grant the unlock then takes away, beside the peer that
# asked for it: two writers.  mxfs.rel_late_run bits 8 and 64 (xfs/xfs_mxfs_bast.c) keep local tasks out until the unlock has
# returned; the lever dbg_rel_pause_* (stage 6, xfs/xfs_mxfs_debug.c) holds a release just before it:
#
#   st   the held release's state is taken off the inode, as a stale writer of that field would         (bit 64)
#   run  a second release run starts beside it, whose abort used to do the same by itself                (bits 8 and 64)
#
# Node V holds file F (or directory D) exclusive, node P asks for it, V's release is held 1.5 s, and a task on V goes on
# writing.  Both nodes write all the time: file arms append numbered lines to F, directory arms make numbered files in D.
# Every line and every name both nodes wrote must be there at the end, once, on both nodes.  Six arms, fixed ones first,
# because a control can damage the volume:
#   f_st_fix  f_run_fix  d_run_fix   rel_late_run as loaded (the default)
#   f_st_ctl  f_run_ctl  d_run_ctl   63, 55, 55 (bit 64 clear; bits 8 and 64 clear)
# A round is EXPOSED when the lever fired and, in a fixed arm, V's task met the release (acq_rel_wait_n rose) or the second
# run did (rel_overlap_n rose).  LOST: rel_lost_grant_n rose on V (P-REL-LOST-GRANT): the release ended with a mode installed
# that the lock manager does not hold for V.
#
# WHO MASTERS THE INODE DECIDES what a control can show on net/mesh.  When V is itself the inode's lock master, the second
# request is answered with the grant as it stands and the unlock takes it.  A remote master numbers it anew, and so does the
# on-disk lock manager; the unlock then names the old number and is refused.  The master follows from the inode number, so
# each arm goes on until ROUNDS of its rounds were on an inode V masters (own=, from the lever's own log line), at most
# four times ROUNDS.
#
# RESULT (one line):  PASS     every round exposed; every fixed round kept every line and name on both nodes, lost no grant
#                              and logged no fault; with NEED_LOSS=1 every control arm lost the grant at least once and
#                              every arm had its ROUNDS on an inode V masters
#                     FAIL     a fixed round lost a grant, a line or a name, or logged a fault, or a step failed in one
#                     VACUOUS  a round was not exposed, or NEED_LOSS=1 and an arm fell short as above
# NEED_LOSS (default 1): 0 for the on-disk lock manager: ROUNDS rounds an arm, and a control need not lose anything.
# Usage (inside a '#@pool 2' queue): [ROUNDS=2] [NEED_LOSS=0] tests/release_window_lap.sh <label>
# Bound (derived): a round is the 1.5 s hold, a second of writing after it, two syncs and three ssh round trips: ~5 s; an arm
# has 4 rounds on average on net/mesh, 8 at most: six arms 120 s, 240 s at most; logs 15 s.  A queue line bounds it at 280.
# Evidence: /mxfs/evidence/release_window/<UTC stamp>_<label>/
set -u
LABEL=${1:?usage: [ROUNDS=<n>] [NEED_LOSS=0] tests/release_window_lap.sh <label>}
cd "$(dirname "$0")/.." || exit 2
NL=${MXFS_NODE_LIST:?MXFS_NODE_LIST: the two pool nodes, from a lap queue with '#@pool 2' (tests/lap_queue.sh)}
case $NL in *,*) ;; *) echo "RESULT: FAIL label=$LABEL MXFS_NODE_LIST=[$NL] names one node; this lap needs two"; exit 2 ;; esac
V=${NL%%,*} PEER=${NL#*,} PEER=${PEER%%,*} ROUNDS=${ROUNDS:-2} NEED_LOSS=${NEED_LOSS:-1}
MNT=/mnt/shared TOP=/mnt/shared/rwl_$LABEL P=/sys/module/mxfs/parameters NV=45 NP=40
EVID=/mxfs/evidence/release_window/$(date -u +%Y%m%dT%H%M%SZ)_$LABEL
mkdir -p "$EVID" || exit 2
on() {  # <host> <seconds> <command>
    timeout "$2" tools/mxfs_sshpass.sh "$1" "timeout -k 2 $(($2 - 2)) bash -c $(printf '%q' "$3")" < /dev/null 2>&1 | grep --line-buffered -avE '^Warning:|^Unauthorized|^If you|^$'
    return "${PIPESTATUS[0]}"
}
say() { echo "[$(date -u +%H:%M:%S)] $*" | tee -a "$EVID/log"; }
die() { say "RESULT: FAIL label=$LABEL $* evidence=$EVID"; exit 2; }
fld() { sed -nE "s/.*(^| )$1=([0-9-]+).*/\2/p" <<<"$2" | tail -1; }   # <field> <line>: its number, or nothing
disarm="echo 0 > $P/dbg_rel_pause_ms; echo 0 > $P/dbg_rel_pause_stage; echo 0 > $P/dbg_rel_pause_trample; echo 0 > $P/dbg_rel_pause_ino"
trap 'on "$V" 12 "$disarm; ${DEF:+echo $DEF > $P/rel_late_run}" > /dev/null' EXIT

for h in "$V" "$PEER"; do
    [ "$(on "$h" 12 "grep -c ' $MNT mxfs ' /proc/mounts")" = 1 ] || die "$h has no mxfs mount on $MNT; prepare the rig first"
done
DEF=$(on "$V" 12 "[ -r $P/rel_lost_grant_n ] && cat $P/rel_late_run" | grep -aoE '^[0-9]+$')
[ $((${DEF:-0} & 72)) = 72 ] || die "rel_late_run=[$DEF] on $V: the fixed arms run the module's own setting, which must have bits 8 and 64"
say "label=$LABEL holder=$V peer=$PEER rounds=$ROUNDS need_loss=$NEED_LOSS rel_late_run=$DEF srcversion=$(on "$V" 12 'cat /sys/module/mxfs/srcversion') evidence=$EVID"
on "$V" 20 "rm -rf $TOP; mkdir -p $TOP && sync && echo OK" | grep -q OK || die "could not make $TOP on $V"
for h in "$V" "$PEER"; do on "$h" 12 "echo RWL-START-$LABEL > /dev/kmsg"; done
cnt="echo CNT lost=\$(cat $P/rel_lost_grant_n) waits=\$(cat $P/acq_rel_wait_n) overlaps=\$(cat $P/rel_overlap_n)"

round() {  # <arm> <rel_late_run> <round>
    local arm=$1 late=$2 d=$TOP/$1$3 kind=${1%%_*} tr=1 w wv wp log=$EVID/$1$3 want got h
    case $arm in *_run_*) tr=2 ;; esac
    if [ "$kind" = f ]; then w='printf "%s%03d\n" $T $j >> $D/F' ino="$d/F"; else w='echo $j > $D/$T$(printf %03d $j)' ino="$d"; fi
    # V holds the object exclusive, then the lever is armed on it; V writes on from 0.1 s into the hold
    on "$V" 45 "D=$d; mkdir \$D && : > \$D/F && sync; T=v; for j in 1 2 3; do $w; done; i=\$(stat -c %i $ino)
        echo $late > $P/rel_late_run; $cnt; echo 1500 > $P/dbg_rel_pause_ms; echo 6 > $P/dbg_rel_pause_stage
        echo \$i > $P/dbg_rel_pause_ino; echo $tr > $P/dbg_rel_pause_trample; echo ARMED ino=\$i
        for k in \$(seq 1 800); do [ \$(cat $P/dbg_rel_pause_trample) = 0 ] && break; sleep 0.01; done
        t0=\$(date +%s%N); sleep 0.1; e=0; in=0; for j in \$(seq 4 $NV); do $w || e=\$((e+1)); [ \$((\$(date +%s%N) - t0)) -lt 1400000000 ] && in=\$((in+1)); sleep 0.03; done
        echo HOLDER fired=\$((k < 800 ? 1 : 0)) in_hold=\$in errs=\$e; sync; $cnt; $disarm
        dmesg | grep -aE \"P-DBG-REL-(SECOND|TRAMPLE) ino=\$i \" | tail -1" > "$log.v" 2>&1 & wv=$!
    for k in $(seq 1 200); do grep -aq '^ARMED ' "$log.v" && break; sleep 0.1; done
    # P's first write is the recall that starts the release
    on "$PEER" 40 "D=$d; T=p; e=0; for j in \$(seq 1 $NP); do $w || e=\$((e+1)); sleep 0.03; done; echo PEER errs=\$e; sync" > "$log.p" 2>&1 & wp=$!
    wait "$wv"; wait "$wp"
    # what both nodes read once the caches are dropped, against what was written
    want=$( { seq -f 'v%03g' 1 $NV; seq -f 'p%03g' 1 $NP; } | sort | md5sum | cut -c1-12)
    BAD=""
    for h in "$V" "$PEER"; do
        if [ "$kind" = f ]; then on "$h" 20 "echo 1 > /proc/sys/vm/drop_caches; cat $d/F"; else on "$h" 20 "ls $d" | grep -vx F; fi > "$log.read_$h" &
    done
    wait
    for h in "$V" "$PEER"; do
        got=$(cat "$log.read_$h")
        [ "$(sort <<<"$got" | md5sum | cut -c1-12)" = "$want" ] || BAD="$BAD $h:$(grep -cE '^[vp][0-9]{3}$' <<<"$got")/$((NV + NP))"
    done
    A=$(grep -a '^CNT' "$log.v" | head -1) Z=$(grep -a '^CNT' "$log.v" | tail -1) SELF=$(grep -aoE 'master_self=-?[0-9]+' "$log.v" | tail -1 | cut -d= -f2) H=$(grep -a '^HOLDER' "$log.v" | tail -1) PE=$(grep -a '^PEER' "$log.p" | tail -1)
}
rose() { echo $(( $(fld "$1" "$Z") - $(fld "$1" "$A") )); }

declare -A exposed lost bad errs own ran
cap=$ROUNDS; [ "$NEED_LOSS" = 1 ] && cap=$((ROUNDS * 4))
for spec in "f_st_fix $DEF" "f_run_fix $DEF" "d_run_fix $DEF" "f_st_ctl 63" "f_run_ctl 55" "d_run_ctl 55"; do
    read -r arm late <<<"$spec"
    exposed[$arm]=0 lost[$arm]=0 bad[$arm]=0 errs[$arm]=0 own[$arm]=0 ran[$arm]=0
    [ "$arm" = f_st_ctl ] && for h in "$V" "$PEER"; do on "$h" 12 "echo RWL-CTL-$LABEL > /dev/kmsg"; done
    for r in $(seq 1 "$cap"); do
        [ "$NEED_LOSS" = 1 ] && [ "${own[$arm]}" -ge "$ROUNDS" ] && break
        round "$arm" "$late" "$r"
        [ -n "$A" ] && [ -n "$Z" ] && [ -n "$H" ] && [ -n "$PE" ] || die "$arm round $r did not finish: arm=[$A] end=[$Z] holder=[$H] peer=[$PE]"
        l=$(rose lost) q=$(rose waits) o=$(rose overlaps) ok=0
        if [ "$(fld fired "$H")" = 1 ]; then
            case $arm in
            *_st_fix) [ "$q" -gt 0 ] && ok=1 ;;
            *_run_fix) [ "$o" -gt 0 ] && ok=1 ;;
            *) ok=1 ;;
            esac
        fi
        ran[$arm]=$r; [ "$SELF" = 1 ] && own[$arm]=$((own[$arm] + 1))
        exposed[$arm]=$((exposed[$arm] + ok))
        [ "$l" -gt 0 ] && lost[$arm]=$((lost[$arm] + 1))
        [ -n "$BAD" ] && bad[$arm]=$((bad[$arm] + 1))
        errs[$arm]=$((errs[$arm] + $(fld errs "$H") + $(fld errs "$PE")))
        say "$arm $r rel_late_run=$late own=${SELF:-?} exposed=$ok lost=$l waits=$q overlaps=$o written_in_hold=$(fld in_hold "$H") errs=$(fld errs "$H")/$(fld errs "$PE") read=${BAD:-exact}"
    done
done
for h in "$V" "$PEER"; do on "$h" 40 "dmesg | tac | sed '/RWL-START-$LABEL/q' | tac" > "$EVID/kmsg_$h.txt"; done
F='BUG:|Oops|blocked for more than|Filesystem has been shut down|Corruption of in-memory|P-ACQ-MODE-LOWERED|P-REL-LOST-GRANT|P247-AUTH-PHANTOM-LOSS'
fixfaults=0 ctlfaults=0
for h in "$V" "$PEER"; do
    grep -q "RWL-CTL-$LABEL" "$EVID/kmsg_$h.txt" || die "the kernel log of $h does not reach back to the fixed arms"
    fixfaults=$((fixfaults + $(sed "/RWL-CTL-$LABEL/q" "$EVID/kmsg_$h.txt" | grep -cE "$F")))
    ctlfaults=$((ctlfaults + $(sed "1,/RWL-CTL-$LABEL/d" "$EVID/kmsg_$h.txt" | grep -cE "$F")))
done
res=PASS rc=0 sum=""
for arm in f_st_fix f_run_fix d_run_fix f_st_ctl f_run_ctl d_run_ctl; do
    sum="$sum $arm=${ran[$arm]}/${own[$arm]}/${lost[$arm]}/${bad[$arm]}"
    [ "${ran[$arm]}" -gt 0 ] && [ "${exposed[$arm]}" = "${ran[$arm]}" ] || { res=VACUOUS; rc=1; }
    [ "$NEED_LOSS" = 1 ] && [ "${own[$arm]}" -lt "$ROUNDS" ] && { res=VACUOUS; rc=1; }
done
for arm in f_st_ctl f_run_ctl d_run_ctl; do [ "$NEED_LOSS" = 1 ] && [ "${lost[$arm]}" = 0 ] && { res=VACUOUS; rc=1; }; done
for arm in f_st_fix f_run_fix d_run_fix; do { [ "${lost[$arm]}" = 0 ] && [ "${bad[$arm]}" = 0 ] && [ "${errs[$arm]}" = 0 ]; } || { res=FAIL; rc=1; }; done
[ "$fixfaults" -gt 0 ] && { res=FAIL; rc=1; }
say "RESULT: $res label=$LABEL rounds=$ROUNDS (arm=rounds/own_master/lost_grant/wrong_reads)$sum faults_fix=$fixfaults faults_ctl=$ctlfaults evidence=$EVID"
exit $rc
