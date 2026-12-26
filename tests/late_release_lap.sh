#!/bin/bash
# tests/late_release_lap.sh <label> -- does a release run that comes late give away a grant this node has just been
# given?  On a prepared 2-node rig (a '#@pool 2' lap queue's prep_cluster first).
#
# Two release runs of one inode can overlap: the first gives the grant up, this node asks for a new one, and the second
# unlocks the new one before its acquirer has installed the mode.  The acquirer installs it all the same, and the node
# uses the inode under a grant the lock manager no longer counts.  mxfs.rel_late_run (xfs/xfs_mxfs_bast.c) closes the two
# shapes that got past the release's own tests; the levers dbg_grant_hold_* and dbg_rel_entry_hold_*
# (xfs/xfs_mxfs_debug.c) make each of them on demand:
#
#   up    node V holds directory D shared and asks for it exclusive; the lock manager has granted it, the acquirer is
#         held before it installs the mode, and a release run starts.                               (rel_late_run bit 2)
#   mode  V holds D exclusive and node P asks for it; V's release run is held after it has read "exclusive"; a second run
#         gives the grant up and P gets D; V asks for D again and is granted; now the first run goes on.          (bit 1)
#
# Every round has a directory of its own.  Four arms, the fixed ones first, because a control can damage the volume:
#   up_fix  mode_fix   as loaded (the default)    the grant is still held when the acquirer installs its mode
#   mode_ctl           rel_late_run=6             it is gone
#   up_ctl             rel_late_run=5             it is gone
# (the controls clear the later bits too, which would keep the acquirer from using the grant it lost)
# A round is EXPOSED when the levers met in the shape meant: for up the acquirer wanted EX over an installed PR, for mode
# the release run had read a mode, a grant waited for its acquirer when it went on (met=1), and the acquirer had none.
# Then the round goes on as a user would: up has P and V each make a file in D, mode has P make one that V must see.  The
# names both nodes list at the end are compared with the names made; a control that lists wrong ones shows the harm.
#
# RESULT (one line):  PASS     every round of every arm exposed; every fixed round kept the grant and listed every name on
#                              both nodes, with no fault line; every control round lost the grant
#                     FAIL     a fixed round lost the grant, listed wrong names or logged a fault, or a step failed in one
#                     VACUOUS  a round was not exposed, or a control kept the grant (the levers did not make the shape)
# Usage (inside a '#@pool 2' queue): [ROUNDS=6] tests/late_release_lap.sh <label>
# Bound (derived): a round is five or six short ssh commands (~0.7 s each), two syncs and, in a fixed arm, the 1.5 s hold:
# ~7.5 s; four arms of six rounds 180 s; knobs and logs 30 s.  A queue line bounds it at 300.
# Evidence: /mxfs/evidence/late_release/<UTC stamp>_<label>/
set -u
LABEL=${1:?usage: [ROUNDS=<n>] tests/late_release_lap.sh <label>}
cd "$(dirname "$0")/.." || exit 2
NL=${MXFS_NODE_LIST:?MXFS_NODE_LIST: the two pool nodes, from a lap queue with '#@pool 2' (tests/lap_queue.sh)}
case $NL in *,*) ;; *) echo "RESULT: FAIL label=$LABEL MXFS_NODE_LIST=[$NL] names one node; this lap needs two"; exit 2 ;; esac
V=${NL%%,*} PEER=${NL#*,} PEER=${PEER%%,*} ROUNDS=${ROUNDS:-6}
MNT=/mnt/shared TOP=/mnt/shared/lrl_$LABEL P=/sys/module/mxfs/parameters
EVID=/mxfs/evidence/late_release/$(date -u +%Y%m%dT%H%M%SZ)_$LABEL
mkdir -p "$EVID" || exit 2
on() {  # <host> <seconds> <command>
    timeout "$2" tools/mxfs_sshpass.sh "$1" "timeout -k 2 $(($2 - 2)) bash -c $(printf '%q' "$3")" < /dev/null 2>&1 | grep -avE '^Warning:|^Unauthorized|^If you|^$'
    return "${PIPESTATUS[0]}"
}
say() { echo "[$(date -u +%H:%M:%S)] $*" | tee -a "$EVID/log"; }
die() { say "RESULT: FAIL label=$LABEL $* evidence=$EVID"; exit 2; }
fld() { sed -nE "s/.* $1=([0-9-]+).*/\1/p" <<<"$2" | head -1; }   # <field> <line>: its number, or nothing
disarm="echo 0 > $P/dbg_grant_hold_ino; echo 0 > $P/dbg_rel_entry_hold_ino; echo 0 > $P/dbg_grant_hold_mode; echo 0 > $P/dbg_grant_hold_rel"
trap 'on "$V" 12 "$disarm; ${DEF:+echo $DEF > $P/rel_late_run}" > /dev/null' EXIT

for h in "$V" "$PEER"; do
    [ "$(on "$h" 12 "grep -c ' $MNT mxfs ' /proc/mounts")" = 1 ] || die "$h has no mxfs mount on $MNT; prepare the rig first"
done
on "$V" 12 "[ -w $P/dbg_rel_entry_hold_ino ] && [ -w $P/rel_late_run ] && echo HAVE" | grep -q HAVE || die "the module on $V lacks rel_late_run or its levers"
DEF=$(on "$V" 12 "cat $P/rel_late_run" | grep -aoE '^[0-9]+$')
[ $((${DEF:-0} & 3)) = 3 ] || die "rel_late_run=[$DEF] on $V: the fixed arms run the module's own setting, which must have bits 1 and 2"
say "label=$LABEL holder=$V peer=$PEER rounds=$ROUNDS srcversion=$(on "$V" 12 'cat /sys/module/mxfs/srcversion') evidence=$EVID"
on "$V" 20 "rm -rf $TOP; mkdir -p $TOP && sync && echo OK" | grep -q OK || die "could not make $TOP on $V"
for h in "$V" "$PEER"; do on "$h" 12 "echo LRL-START-$LABEL > /dev/kmsg"; done

# a directory of V's own, on the platter, that V holds in no mode: four passes, as one leaves the names just used
fresh="mkdir \$D && echo k > \$D/keep && sync || exit 1; for i in 1 2 3 4; do echo 2 > /proc/sys/vm/drop_caches; done"
lines="dmesg | grep -aE \"P-DBG-(GRANT|REL-ENTRY)-HOLD ino=\$i \" | grep -aoE 'P-DBG.*ms=[0-9]+'"

up_round() {  # <arm> <rel_late_run> <round>: sets GH (the grant hold's line), RH, ABORTS, WANT and NAMES
    local d=$TOP/$1$3 out
    out=$(on "$V" 30 "D=$d; $fresh; ls \$D > /dev/null; i=\$(stat -c %i \$D)
        echo $2 > $P/rel_late_run; echo 5 > $P/dbg_grant_hold_mode; echo 1 > $P/dbg_grant_hold_rel; echo 1500 > $P/dbg_grant_hold_ms
        a=\$(cat $P/rel_acq_inflight_abort); echo \$i > $P/dbg_grant_hold_ino
        echo x > \$D/x; echo \"DONE rc=\$? unfired=\$(cat $P/dbg_grant_hold_ino) aborts=\$((\$(cat $P/rel_acq_inflight_abort) - a)) ino=\$i\"
        $disarm; $lines")
    echo "$out" >> "$EVID/$1.txt"
    GH=$(grep -a 'P-DBG-GRANT-HOLD' <<<"$out" | tail -1) RH="" STEP=$(grep -a '^DONE' <<<"$out") ABORTS=$(fld aborts "$STEP") WANT="keep p x y"
    on "$PEER" 30 "echo p > $d/p; echo PEER rc=\$?; sync" >> "$EVID/$1.txt"
    on "$V" 30 "echo y > $d/y; echo HOLDER rc=\$?; sync" >> "$EVID/$1.txt"
    NAMES="$(on "$V" 20 "echo \$(ls $d 2>&1)")|$(on "$PEER" 20 "echo \$(ls $d 2>&1)")"
}

mode_round() {  # <arm> <rel_late_run> <round>
    local d=$TOP/$1$3 out
    out=$(on "$V" 30 "D=$d; $fresh; echo v > \$D/v; i=\$(stat -c %i \$D)
        echo $2 > $P/rel_late_run; echo 0 > $P/dbg_grant_hold_mode; echo 0 > $P/dbg_grant_hold_rel; echo 1500 > $P/dbg_grant_hold_ms
        echo 10000 > $P/dbg_rel_entry_hold_ms; echo \$i > $P/dbg_grant_hold_ino; echo \$i > $P/dbg_rel_entry_hold_ino; echo ARMED ino=\$i")
    echo "$out" >> "$EVID/$1.txt"
    on "$PEER" 30 "echo p > $d/p; echo PEER rc=\$?" >> "$EVID/$1.txt"
    out=$(on "$V" 30 "D=$d; e=\$(cat $P/dbg_rel_entry_hold_ino); a=\$(cat $P/rel_entry_mode_moved_n)
        ls \$D > /dev/null; rc=\$?; i=\$(stat -c %i \$D)
        echo \"DONE rc=\$rc unfired=\$e aborts=\$((\$(cat $P/rel_entry_mode_moved_n) - a)) ino=\$i\"; $disarm; $lines")
    echo "$out" >> "$EVID/$1.txt"
    GH=$(grep -a 'P-DBG-GRANT-HOLD' <<<"$out" | tail -1) RH=$(grep -a 'P-DBG-REL-ENTRY-HOLD' <<<"$out" | tail -1)
    STEP=$(grep -a '^DONE' <<<"$out") ABORTS=$(fld aborts "$STEP") WANT="keep late p v"
    on "$PEER" 30 "echo l > $d/late; echo PEER2 rc=\$?; sync" >> "$EVID/$1.txt"
    NAMES="$(on "$V" 20 "echo \$(ls $d 2>&1)")|$(on "$PEER" 20 "echo \$(ls $d 2>&1)")"
}

declare -A exposed kept lost wrong moved masters
fixfaults=0
for spec in "up_fix $DEF" "mode_fix $DEF" "mode_ctl 6" "up_ctl 5"; do
    read -r arm late <<<"$spec"
    exposed[$arm]=0 kept[$arm]=0 lost[$arm]=0 wrong[$arm]=0 moved[$arm]=0 masters[$arm]=""
    if [ "$arm" = mode_ctl ]; then
        for h in "$V" "$PEER"; do on "$h" 12 "echo LRL-CTL-$LABEL > /dev/kmsg"; done
    fi
    for r in $(seq 1 "$ROUNDS"); do
        "${arm%_*}_round" "$arm" "$late" "$r"
        want=$(fld want "$GH") before=$(fld mode_before "$GH") held=$(fld held "$GH")
        ok=0
        if [ "${arm%_*}" = up ]; then { [ "$want" = 5 ] && [ "$before" = 3 ]; } && ok=1
        else { [ "$(fld met "$RH")" = 1 ] && [ "$(fld found "$RH")" -gt 0 ] && [ "$before" = 0 ]; } 2> /dev/null && ok=1; fi
        n=ok; [ "$NAMES" = "$WANT|$WANT" ] || { n="WRONG want=[$WANT] holder|peer=[$NAMES]"; wrong[$arm]=$((wrong[$arm] + 1)); }
        exposed[$arm]=$((exposed[$arm] + ok))
        [ "$held" = 1 ] && kept[$arm]=$((kept[$arm] + 1))
        [ "$held" = 0 ] && lost[$arm]=$((lost[$arm] + 1))
        [ "${ABORTS:-0}" -gt 0 ] && moved[$arm]=$((moved[$arm] + 1))
        masters[$arm]="${masters[$arm]}${masters[$arm]:+,}$(fld master_self "$GH")"
        say "$arm $r rel_late_run=$late exposed=$ok held=${held:-none} want=$want mode_before=$before raw=$(fld raw_mode "$GH") committed=$(fld committed "$GH") found=$(fld found "$RH") met=$(fld met "$RH") stopped=${ABORTS:-none} $(sed -E 's/^DONE //; s/ aborts=.*//' <<<"$STEP") names=$n"
    done
done
for h in "$V" "$PEER"; do on "$h" 40 "dmesg | tac | sed '/LRL-START-$LABEL/q' | tac" > "$EVID/kmsg_$h.txt"; done
F='BUG:|Oops|blocked for more than|Filesystem has been shut down|Corruption of in-memory|P-ACQ-MODE-LOWERED'
for h in "$V" "$PEER"; do
    grep -q "LRL-CTL-$LABEL" "$EVID/kmsg_$h.txt" || die "the kernel log of $h does not reach back to the fixed arms"
    fixfaults=$((fixfaults + $(sed "/LRL-CTL-$LABEL/q" "$EVID/kmsg_$h.txt" | grep -cE "$F")))
done
ctlfaults=$(for h in "$V" "$PEER"; do sed "1,/LRL-CTL-$LABEL/d" "$EVID/kmsg_$h.txt"; done | grep -cE "$F")
res=PASS rc=0
for arm in up_fix mode_fix mode_ctl up_ctl; do
    say "ARM $arm rounds=$ROUNDS exposed=${exposed[$arm]} kept=${kept[$arm]} lost=${lost[$arm]} stopped=${moved[$arm]} wrong_names=${wrong[$arm]} master_self=[${masters[$arm]}]"
    [ "${exposed[$arm]}" = "$ROUNDS" ] || { res=VACUOUS; rc=1; }
done
{ [ "${lost[up_ctl]}" = "$ROUNDS" ] && [ "${lost[mode_ctl]}" = "$ROUNDS" ]; } || { res=VACUOUS; rc=1; }
for arm in up_fix mode_fix; do
    { [ "${lost[$arm]}" = 0 ] && [ "${wrong[$arm]}" = 0 ] && [ "${kept[$arm]}" = "$ROUNDS" ]; } || { res=FAIL; rc=1; }
done
[ "$fixfaults" -gt 0 ] && { res=FAIL; rc=1; }
say "RESULT: $res label=$LABEL rounds=$ROUNDS up_fix_kept=${kept[up_fix]} mode_fix_kept=${kept[mode_fix]} up_ctl_lost=${lost[up_ctl]} mode_ctl_lost=${lost[mode_ctl]} wrong_names_fix=$((wrong[up_fix] + wrong[mode_fix])) wrong_names_ctl=$((wrong[up_ctl] + wrong[mode_ctl])) faults_fix=$fixfaults faults_ctl=$ctlfaults evidence=$EVID"
exit $rc
