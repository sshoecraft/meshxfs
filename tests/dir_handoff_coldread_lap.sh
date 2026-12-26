#!/bin/bash
# tests/dir_handoff_coldread_lap.sh <configuration> <group>
#
# Does a peer that forces a directory's holder to give the directory up see the holder's LAST
# deletes, with or without the per-modify directory flush (mxfs_dlm_dir_durable_signal,
# dir_persig_flush)?  The flush runs on every create, remove and rename of a directory on disk/caw
# once the directory's i_dlm_dir_gen is above 0, which its first multi-node read without EX makes
# it (xfs/libxfs/xfs_da_btree.c, the 0->1 engage), so a single writer pays a synchronous log force
# and directory block writes per create: D-SINGLE-WRITER-CREATE-PACE-6-TO-18MS-ON-2CAW-SO-THE-LMU-
# LAP-OVERRAN-360S's profile (the owner's create-cost directive).  The flush went in because a
# holder's committed final directory deletes were once not destaged at its EX->PR downgrade, so a
# peer's cold read listed files the holder had deleted (sess48, uv "none remain got=10"); the
# release drain has since been rebuilt around architectural invariant 1 (full drain before the
# on-disk unlock), and the design ruling of that time (sess487) made the flush's removal wait on
# this shape passing WITHOUT it, kill rounds included.  tests/sess487_handoff_coldread.sh was that
# test for the 32-node rig; this is the same rounds for any group of three or more nodes, as a
# lap-queue line.
#
# A fresh prep of <group> at <configuration>, with dir_persig_flush=$PERSIG at every node's insmod
# when PERSIG is set (0 never, 1 always: the default, 2 only when a peer wants EX), read back on
# every node.  Then ROUNDS normal rounds and KILL kill rounds:
#   1. P makes a fresh directory and syncs (so H's first create is a cross-node EX acquire);
#   2. H creates N files, syncs, deletes the last M, and does NOT sync: the deletes are committed,
#      and whether they reach the platter before a peer reads is the release drain's job alone;
#   3. P drops its caches and lists the directory: its PR acquire forces H's downgrade (drain, then
#      unlock), and its read is a cold read of the LUN.  Expected: exactly f1..f(N-M);
#   4. kill rounds only: H is destroyed (virsh) right after P's read returned, C (which never
#      touched the directory) drops its caches and lists it -- with H dead nothing but the platter
#      and the survivors' replay of H's slice can answer -- and H is started again and waited for.
# Normal rounds rotate H, P and C through the group; kill rounds take H from the top of the group
# (each kill round a different node) and P and C from its first two, so no later round picks a
# node that is down.  A round FAILS if any reader's listing differs from f1..f(N-M).  The
# loss-class probe lines (P-DIRSTALE, P17-CLOBBER, DURABLE-FAIL, P190-MODIFY-BASE-BEHIND,
# P61-ADOPT-DISK) are counted on H and P per round, from a mark written into each node's kernel log.
#
# Prints:
#   HCR_DEV node= srcversion= persig=<value read back>      (one per node)
#   HCR_ROUND r=<n> kill=<0|1> H= P= C= peer=<names seen> third=<names seen> want= probes_H= probes_P=
#       wall_s= -> PASS|FAIL [why]
#   HCR_LAP config= group= persig= persig_src=<set|module> rounds_pass= rounds_fail= rounds_notrun=
#       of= evidence=
#   RESULT: PASS        every round ran and every reader saw exactly the kept names
#   RESULT: FAIL        a reader saw a deleted name or missed a kept one (the names are kept)
#   RESULT: INCOMPLETE  no reader failed, but a round did not run (its setup or workload failed)
#   RESULT: ABORT       the prep failed, or the fleet did not come up at the asked PERSIG
# Exit: 0 PASS, 1 FAIL, 4 INCOMPLETE, 3 ABORT, 2 usage.
#
# Env: PERSIG (unset = the module's own value), N (200), M (50), ROUNDS (6), KILL (2; at most the
# group's size minus 3).
#
# Bound for a lap queue line (derived, from sess487's measured components): run.sh's prep_cluster
# budget 300 s + the read-backs and marks 3 x 30 s; a normal round's steps bounded at P's mkdir 25
# s, H's creates and deletes 60 s (200 creates at disk/caw's measured 6-18 ms a create = 1.2-3.6
# s, twice that and the deletes inside it), P's cold read 60 s and the two probe counts 2 x 30 s =
# 205 s; a kill round adds the destroy 60 s, C's read 60 s, the start 60 s and the wait for SSH
# 180 s (run.sh power_cycle_node measured 60-120 s) = 565 s.  ROUNDS=6 KILL=2: 390 + 1230 + 1130
# = 2750 s.
set -u
CONFIG=${1:-}
GROUP=${2:-}
[ -n "$CONFIG" ] && [ -n "$GROUP" ] || { echo "RESULT: ABORT usage: $0 <configuration> <group>"; exit 2; }
cd "$(dirname "$0")/.." || exit 2
NODES=$(tools/mxfs_lab.sh group "$GROUP" | tr '\n' ' ')
set -- $NODES
NN=$#
[ "$NN" -ge 3 ] || { echo "RESULT: ABORT group $GROUP has $NN node(s); the rounds need three"; exit 2; }
N=${N:-200}; M=${M:-50}; ROUNDS=${ROUNDS:-6}; KILL=${KILL:-2}
[ "$KILL" -le $((NN - 3)) ] || [ "$KILL" = 0 ] || { echo "RESULT: ABORT KILL=$KILL needs at least $((KILL + 3)) nodes; $GROUP has $NN"; exit 2; }
if [ -n "${PERSIG+x}" ]; then
    case $PERSIG in 0|1|2) ;; *) echo "RESULT: ABORT PERSIG must be 0, 1 or 2: $PERSIG"; exit 2 ;; esac
fi
MNT=${MXFS_MNT:-/mnt/shared}
SSH=tools/mxfs_sshpass.sh
stamp=$(date -u +%Y%m%dT%H%M%SZ)
EV="/mxfs/evidence/dir_handoff_coldread/${stamp}_${CONFIG//\//-}_${GROUP}"
mkdir -p "$EV" || { echo "RESULT: ABORT cannot make $EV"; exit 2; }
echo "HCR_LAP_START config=$CONFIG group=$GROUP nodes=[$NODES] persig=${PERSIG:-module} N=$N M=$M rounds=$ROUNDS kill=$KILL evidence=$EV $(date -u +%FT%TZ)"
node() { echo "$NODES" | awk -v i="$1" '{print $i}'; }  # the i-th node of the group, 1-based
addr() { tools/mxfs_lab.sh addr "$1"; }

if [ -n "${PERSIG+x}" ]; then
    MXFS_FORCE_PREP=1 MXFS_EXTRA_MODARGS="dir_persig_flush=$PERSIG" ./run.sh "$CONFIG" --group "$GROUP" prep_cluster < /dev/null > "$EV/prep.log" 2>&1
else
    MXFS_FORCE_PREP=1 ./run.sh "$CONFIG" --group "$GROUP" prep_cluster < /dev/null > "$EV/prep.log" 2>&1
fi
prc=$?
tail -3 "$EV/prep.log"
[ "$prc" = 0 ] || { echo "HCR_LAP config=$CONFIG group=$GROUP persig=${PERSIG:--} rounds_pass=0 rounds_fail=0 rounds_notrun=$((ROUNDS + KILL)) of=$((ROUNDS + KILL)) evidence=$EV"; echo "RESULT: ABORT prep failed (rc=$prc)"; exit 3; }

MARK0="HCR-$stamp-$$"
want_sv=""; bad=""; vals=""
for n in $NODES; do
    a=$(addr "$n")
    timeout 30 "$SSH" "$a" "cat /sys/module/mxfs/srcversion; cat /sys/module/mxfs/parameters/dir_persig_flush; echo $MARK0 > /dev/kmsg" < /dev/null > "$EV/dev_$n.txt" 2>&1
    sv=$(sed -n 1p "$EV/dev_$n.txt"); pv=$(sed -n 2p "$EV/dev_$n.txt" | tr -dc '0-9')
    echo "HCR_DEV node=$n srcversion=$sv persig=${pv:--}"
    vals="$vals $pv"
    [ -z "$want_sv" ] && want_sv=$sv
    [ "$sv" = "$want_sv" ] || bad="$bad $n:srcversion"
    if [ -n "${PERSIG+x}" ] && [ "$pv" != "$PERSIG" ]; then bad="$bad $n:persig=$pv"; fi
done
psrc=module; [ -n "${PERSIG+x}" ] && psrc=set
pval=$(echo $vals | awk '{print $1}')
[ -z "$bad" ] || { echo "HCR_LAP config=$CONFIG group=$GROUP persig=${pval:--} persig_src=$psrc rounds_pass=0 rounds_fail=0 rounds_notrun=$((ROUNDS + KILL)) of=$((ROUNDS + KILL)) evidence=$EV"; echo "RESULT: ABORT the fleet is not uniform:$bad"; exit 3; }

expected=$(seq 1 $((N - M)) | sed 's/^/f/' | sort | tr '\n' ' ' | sed 's/ $//')
coldread() {  # <addr> <dir>: drop caches, list, one line of sorted names
    timeout 60 "$SSH" "$1" "echo 3 > /proc/sys/vm/drop_caches 2>/dev/null; ls $2 2>/dev/null | sort | tr '\n' ' '" < /dev/null 2>/dev/null | sed 's/ $//'
}
probes() {  # <addr> <mark>: loss-class probe lines after the mark
    timeout 30 "$SSH" "$1" "dmesg | sed -n '/$2/,\$p' | grep -a -c -E 'P-DIRSTALE|P17-CLOBBER|DURABLE-FAIL|P190-MODIFY-BASE-BEHIND|P61-ADOPT-DISK'" < /dev/null 2>/dev/null | tr -dc '0-9'
}
wait_ssh() {  # <addr> <bound_s>
    local dl=$(( $(date +%s) + $2 ))
    while [ "$(date +%s)" -lt "$dl" ]; do
        [ "$(timeout 8 "$SSH" "$1" 'echo SSH_UP' < /dev/null 2>/dev/null | grep -c SSH_UP)" = 1 ] && return 0
        sleep 5
    done
    return 1
}

pass=0; fail=0; notrun=0
round() {  # <r> <kill 0|1> <H> <P> <C>
    local r=$1 k=$2 hn=$3 pn=$4 cn=$5 ha pa ca dir mark out names cnt names2="" cnt2=- verdict=PASS why="" t0 hp pp
    ha=$(addr "$hn"); pa=$(addr "$pn"); ca=$(addr "$cn")
    dir="$MNT/hcr_${stamp}_r${r}"; mark="HCR-$stamp-r$r"; t0=$(date +%s)
    for a in "$ha" "$pa"; do timeout 10 "$SSH" "$a" "echo $mark > /dev/kmsg" < /dev/null > /dev/null 2>&1; done
    if ! timeout 25 "$SSH" "$pa" "rm -rf $dir; mkdir -p $dir && sync && echo MKDIR_OK" < /dev/null 2>/dev/null | grep -q MKDIR_OK; then
        echo "HCR_ROUND r=$r kill=$k H=$hn P=$pn C=$cn -> NOTRUN (P's mkdir failed)"; notrun=$((notrun + 1)); return
    fi
    out=$(timeout 60 "$SSH" "$ha" "cd $dir || exit 1; n=0; for i in \$(seq 1 $N); do echo x > f\$i && n=\$((n+1)); done; sync; d=0; for i in \$(seq $((N - M + 1)) $N); do rm -f f\$i && d=\$((d+1)); done; echo MADE=\$n DELETED=\$d" < /dev/null 2>/dev/null | grep MADE=)
    if [ "$out" != "MADE=$N DELETED=$M" ]; then
        echo "HCR_ROUND r=$r kill=$k H=$hn P=$pn C=$cn -> NOTRUN (H's workload: ${out:-no answer})"; notrun=$((notrun + 1)); return
    fi
    names=$(coldread "$pa" "$dir"); cnt=$(echo "$names" | wc -w)
    if [ "$names" != "$expected" ]; then
        verdict=FAIL; why="peer $pn saw $cnt (want $((N - M)))"
        echo "$names" > "$EV/r${r}_peer_names.txt"
    fi
    if [ "$k" = 1 ]; then
        timeout 60 sudo virsh -c qemu:///system destroy "$hn" > "$EV/r${r}_destroy.txt" 2>&1
        names2=$(coldread "$ca" "$dir"); cnt2=$(echo "$names2" | wc -w)
        if [ "$names2" != "$expected" ]; then
            verdict=FAIL; why="${why:+$why; }third $cn after killing $hn saw $cnt2 (want $((N - M)))"
            echo "$names2" > "$EV/r${r}_third_names.txt"
        fi
        timeout 60 sudo virsh -c qemu:///system start "$hn" > "$EV/r${r}_start.txt" 2>&1
        wait_ssh "$ha" 180 && why="${why:+$why; }holder back up" || why="${why:+$why; }holder NOT back within 180 s"
    fi
    hp=-; [ "$k" = 0 ] && hp=$(probes "$ha" "$mark")
    pp=$(probes "$pa" "$mark")
    echo "HCR_ROUND r=$r kill=$k H=$hn P=$pn C=$cn peer=$cnt third=$cnt2 want=$((N - M)) probes_H=${hp:--} probes_P=${pp:--} wall_s=$(( $(date +%s) - t0 )) -> $verdict${why:+ ($why)}"
    [ "$verdict" = PASS ] && pass=$((pass + 1)) || fail=$((fail + 1))
}

for r in $(seq 1 "$ROUNDS"); do
    h=$(( (r - 1) % NN + 1 )); p=$(( h % NN + 1 )); c=$(( (h + 1) % NN + 1 ))
    round "$r" 0 "$(node $h)" "$(node $p)" "$(node $c)"
done
for k in $(seq 1 "$KILL"); do
    round "$((ROUNDS + k))" 1 "$(node $((NN - k + 1)))" "$(node 1)" "$(node 2)"
done

for n in $NODES; do
    timeout 20 "$SSH" "$(addr "$n")" "dmesg | sed -n '/$MARK0/,\$p'" < /dev/null > "$EV/kmsg_$n.txt" 2>/dev/null
done
echo "HCR_LAP config=$CONFIG group=$GROUP persig=${pval:--} persig_src=$psrc rounds_pass=$pass rounds_fail=$fail rounds_notrun=$notrun of=$((ROUNDS + KILL)) evidence=$EV $(date -u +%FT%TZ)"
if [ "$fail" -gt 0 ]; then echo "RESULT: FAIL $fail round(s) of $((ROUNDS + KILL)) saw the wrong names (kept in $EV)"; exit 1; fi
if [ "$notrun" -gt 0 ]; then echo "RESULT: INCOMPLETE $notrun round(s) did not run; $pass passed"; exit 4; fi
echo "RESULT: PASS $pass of $((ROUNDS + KILL)) rounds saw exactly the kept names"
exit 0
