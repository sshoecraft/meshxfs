#!/bin/bash
# tests/caw_claim_dup_lap.sh <configuration>
#
# D-CAW-TWO-NODES-CLAIM-ONE-INODE-IN-TWO-LOCK-SLOTS-AND-BOTH-KEEP-IT: nodes that look up an unlocked inode at once
# can choose different free slots of the on-disk lock table, and both claims land.  All pool nodes give their
# cached locks back and then create the same names, in the same directories, at the same moment
# (tests/caw_claim_dup_load.py), with dbg_caw_claim_skew making half the claims pass over the first free slot and
# dbg_caw_claim_delay_ms spreading them.  One prepared cluster, two arms, switched at run time on every node:
#   fix      caw_claim_confirm=1, then a clean unmount and chk_mxfs
#   control  caw_claim_confirm=0, the same load on a second set of directories, then the same check (reported only)
#
# RESULT: PASS     control granted duplicates (dup > 0) and the fix arm granted none while it took claims back
#                  (backouts > 0), with one winner per name, no shutdown, no operation over 20 s and chk rc 0
# RESULT: FAIL     the fix arm broke one of those; the parts are named
# RESULT: VACUOUS  the control granted no duplicate, or the fix arm never took a claim back
# RESULT: INVALID  prep, mount or a load's output missing
#
# FILL=1 starts from the lock table of a volume in long use: formatted again after the prep, with a released record
# in every slot (tests/caw/caw_tomb_fill).  On a fresh table nearly every claim lands on a never-used slot, which
# the skew cannot pass over: at 16 nodes 40 and 100 of about 1,000 and 2,860 claims needed confirming, and neither
# lap met a duplicate in one arm and a claim taken back in the other (lapq_ccd6n16, lapq_ccd7n16, 2026-12-23).
#
# Bound for a queue line: prep 300 + 2 arms x (load 60 + collection 30 + unmount 40 + chk 60) + remount 60 = 740 s;
# FILL=1 adds unmount 40 + format and fill 120 + mount 60 = 960 s.
set -u
CONFIG=${1:?usage: caw_claim_dup_lap.sh <configuration>}
cd "$(dirname "$0")/.." || exit 2
IFS=, read -r -a NODES <<<"${MXFS_POOL_NODES:-}"
[ "${#NODES[@]}" -ge 2 ] || { echo "RESULT: INVALID needs pool nodes (a lap queue with '#@pool <n>')"; exit 2; }
ADDR=(); for n in "${NODES[@]}"; do ADDR+=("$(tools/mxfs_lab.sh addr "$n")") || { echo "RESULT: INVALID no address for $n"; exit 2; }; done
DIRS=${DIRS:-40} ROUNDS=${ROUNDS:-15} PERIOD=${PERIOD:-3} DELAY_MS=${DELAY_MS:-20}
MNT=${MXFS_MNT:-/mnt/shared} SSH=tools/mxfs_sshpass.sh PY=/src/mxfs/tests/caw_claim_dup_load.py
P=/sys/module/mxfs/parameters
EV=/mxfs/evidence/caw_claim_dup/$(date -u +%Y%m%dT%H%M%SZ)_${CONFIG//\//-}_${#NODES[@]}n
mkdir -p "$EV" || { echo "RESULT: INVALID cannot make $EV"; exit 2; }
echo "CCD_START config=$CONFIG nodes=${NODES[*]} dirs=$DIRS rounds=$ROUNDS period=$PERIOD delay_ms=$DELAY_MS modargs=[${MXFS_EXTRA_MODARGS:-}] evidence=$EV"
on() { timeout "$2" "$SSH" "$1" "$3" < /dev/null; }            # <addr> <seconds> <command>
all() {                                                         # <seconds> <name> <command, RANK is the node's number>
    local i pids=()
    for i in "${!ADDR[@]}"; do on "${ADDR[$i]}" "$1" "RANK=$i; $3" > "$EV/$2_$i.txt" 2>&1 & pids+=($!); done
    wait "${pids[@]}"
}
sum() { cat "$EV/$1"_*.txt | sed -n "s/^$2=//p" | awk '{ s += $1 } END { print s + 0 }'; }

MXFS_FORCE_PREP=1 ./run.sh "$CONFIG" --pool prep_cluster < /dev/null > "$EV/prep.log" 2>&1 || { tail -3 "$EV/prep.log"; echo "RESULT: INVALID prep failed"; exit 3; }
all 15 dev "echo DEV=\$(findmnt -n -o SOURCE $MNT)"
DEV=$(sed -n 's/^DEV=//p' "$EV/dev_0.txt")
[ "$(grep -l '^DEV=/' "$EV"/dev_*.txt | wc -l)" = "${#NODES[@]}" ] || { echo "RESULT: INVALID not mounted everywhere"; exit 4; }

if [ "${FILL:-0}" = 1 ]; then
    all 40 fill.umount "timeout 35 umount $MNT; echo UMOUNT rc=\$?"
    [ "$(grep -l 'UMOUNT rc=0' "$EV"/fill.umount_*.txt | wc -l)" = "${#NODES[@]}" ] || { echo "RESULT: INVALID unmount before the fill failed"; exit 4; }
    on "${ADDR[0]}" 120 "timeout 60 /src/mxfs/tools/mkfs_mxfs -f -n 32 $DEV > /dev/null 2>&1; echo MKFS_RC=\$?; timeout 55 /src/mxfs/tests/caw/caw_tomb_fill $DEV; echo FILL_RC=\$?" > "$EV/fill.txt" 2>&1
    { grep -q '^MKFS_RC=0' "$EV/fill.txt" && grep -q '^FILL_RC=0' "$EV/fill.txt"; } || { tail -3 "$EV/fill.txt"; echo "RESULT: INVALID format or fill failed"; exit 4; }
    all 60 fill.mount "timeout 55 mount -t mxfs $DEV $MNT; echo MOUNT rc=\$?"
    [ "$(grep -l 'MOUNT rc=0' "$EV"/fill.mount_*.txt | wc -l)" = "${#NODES[@]}" ] || { echo "RESULT: INVALID mount after the fill failed"; exit 4; }
    echo "CCD_FILL $(grep -v _RC= "$EV/fill.txt" | tail -1)"
fi

arm() {  # <name> <caw_claim_confirm>: prints its CCD_ARM line and sets dup, backouts, waits, bad, chk, broken
    local a=$1 start
    all 15 "$a.set" "echo $2 > $P/caw_claim_confirm; echo 1 > $P/dbg_caw_dup_verify; echo 1 > $P/dbg_caw_claim_skew; echo $DELAY_MS > $P/dbg_caw_claim_delay_ms; for p in caw_dup_slots caw_claim_backouts caw_claim_pend_waits caw_claim_confirmed caw_claim_single; do echo \$p=\$(cat $P/\$p); done; echo CCD-$a > /dev/kmsg"
    on "${ADDR[0]}" 30 "python3 $PY $MNT/$a make $DIRS" > "$EV/$a.make.txt" 2>&1
    grep -q MAKE_DONE "$EV/$a.make.txt" || { echo "RESULT: INVALID $a make: $(tail -1 "$EV/$a.make.txt")"; exit 4; }
    start=$(( $(date +%s) + 5 ))
    all $((ROUNDS * PERIOD + 45)) "$a.load" "python3 $PY $MNT/$a run \$RANK $DIRS $ROUNDS $start $PERIOD"
    all 30 "$a.end" "for p in caw_dup_slots caw_claim_backouts caw_claim_pend_waits caw_claim_confirmed caw_claim_single caw_claim_voids; do echo \$p=\$(cat $P/\$p); done; echo 0 > $P/dbg_caw_claim_skew; echo 0 > $P/dbg_caw_claim_delay_ms; dmesg | sed -n '/CCD-$a\$/,\$p' > /tmp/ccd.txt; cat /tmp/ccd.txt; echo SHUTDOWNS=\$(grep -c 'Shutting down' /tmp/ccd.txt); echo KMSG_END"
    dup=$(( $(sum "$a.end" caw_dup_slots) - $(sum "$a.set" caw_dup_slots) ))
    backouts=$(( $(sum "$a.end" caw_claim_backouts) - $(sum "$a.set" caw_claim_backouts) ))
    waits=$(( $(sum "$a.end" caw_claim_pend_waits) - $(sum "$a.set" caw_claim_pend_waits) ))
    # a name with no winner or more than one, where every load ran to its end
    bad=$(grep -h '^WIN ' "$EV/$a".load_*.txt | sort | uniq -c | awk -v want=$((DIRS * ROUNDS)) '{ n++; if ($1 > 1) m++ } END { print (m + 0) "/" (want - n) }')
    broken=""
    [ "$(grep -h '^LOAD ' "$EV/$a".load_*.txt | wc -l)" = "${#NODES[@]}" ] || broken="$broken load-unfinished"
    [ "$(grep -l KMSG_END "$EV/$a".end_*.txt | wc -l)" = "${#NODES[@]}" ] || broken="$broken log-missing"
    [ "$(sum "$a.end" SHUTDOWNS)" = 0 ] || broken="$broken shutdown"
    grep -h '^LOAD ' "$EV/$a".load_*.txt | grep -qv 'errs=none' && broken="$broken errors"
    grep -h '^LOAD ' "$EV/$a".load_*.txt | sed 's/.*max_op_s=\([0-9]*\).*/\1/' | awk '$1 >= 20 { x = 1 } END { exit !x }' && broken="$broken slow"
    all 40 "$a.umount" "timeout 35 umount $MNT; echo UMOUNT rc=\$?"
    grep -qL 'UMOUNT rc=0' "$EV/$a".umount_*.txt && [ "$(grep -l 'UMOUNT rc=0' "$EV/$a".umount_*.txt | wc -l)" != "${#NODES[@]}" ] && broken="$broken unmount"
    on "${ADDR[0]}" 60 "timeout 55 /src/mxfs/tools/chk_mxfs -n $DEV; echo CHK_RC=\$?" > "$EV/$a.chk.txt" 2>&1
    chk=$(sed -n 's/^CHK_RC=//p' "$EV/$a.chk.txt")
    grep -h '^LOAD ' "$EV/$a".load_*.txt | sed "s/^/  $a /"
    echo "CCD_ARM $a dup_granted=$dup backouts=$backouts pend_waits=$waits confirmed=$(sum "$a.end" caw_claim_confirmed) single=$(sum "$a.end" caw_claim_single) voids=$(sum "$a.end" caw_claim_voids) names_two_winners/none=$bad chk_rc=${chk:-none} broken=[${broken# }]"
}

arm fix 1
f_dup=$dup f_back=$backouts f_bad=$bad f_chk=${chk:-none} f_broken=$broken
all 60 remount "timeout 55 mount -t mxfs $DEV $MNT; echo MOUNT rc=\$?"
if [ "$(grep -l 'MOUNT rc=0' "$EV"/remount_*.txt | wc -l)" = "${#NODES[@]}" ]; then arm control 0; else echo "CCD_ARM control not run: remount failed"; dup=0; bad=none; fi

why=""
[ "$f_dup" = 0 ] || why="$why fix:dup=$f_dup"
[ "$f_bad" = 0/0 ] || why="$why fix:winners=$f_bad"
[ "$f_chk" = 0 ] || why="$why fix:chk=$f_chk"
[ -z "$f_broken" ] || why="$why fix:$f_broken"
T="fix(dup=$f_dup backouts=$f_back winners=$f_bad chk=$f_chk) control(dup=$dup winners=$bad chk=${chk:-none}) evidence=$EV"
[ -z "$why" ] || { echo "RESULT: FAIL$why $T"; exit 1; }
[ "$dup" -gt 0 ] && [ "$f_back" -gt 0 ] || { echo "RESULT: VACUOUS $T"; exit 3; }
echo "RESULT: PASS $T"
