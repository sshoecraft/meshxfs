#!/bin/bash
# tests/foreign_lsn_reclaim_lap.sh <configuration> pool
#
# Run from a lap queue with '#@pool 2'.  ARM=ctl|fix sets agmeta_undestaged_seq (0|1) at run time.
#
# THE DEFECT: D-16CAW-DEVTREE-AGF-FREEBLKS-ONE-MORE-THAN-THE-BNO-TREE.  Whether an AG-metadata buffer
# still holds changes that never left memory was decided by comparing its log item's LSN with the LSN in
# its header.  After a cold read the header carries the LSN of the node that wrote the block last, from
# that node's journal.  With that journal ahead of this node's, a committed, unwritten change reads as
# written, and a local task that takes the node's own cached grant over again discards it: the bnobt and
# cntbt lose a free or an allocation the AGF keeps.
#
# THE SCHEDULE: fresh prep; B alone churns for LEAD (20) seconds, which takes its journal ahead of A's;
# then both work for SECS (60) in the same DIRS (4) directories, 4 processes each, taking turns of SLOT (200)
# ms (tests/lib/shared_ag_churn.py): each creates and fsyncs files and removes the OTHER node's, so each
# frees blocks in the AG the other allocates from.  (Without the crossed removals each node keeps to its
# own AG and the case came up 9 times in 165,000 decisions, lapq_flr2.)  coldread_pta_window_us=1 on both nodes makes every adoption of the node's own cached
# AG grant run the discard the losing path runs (alone, that path needs two local tasks racing one fresh
# grant: once in a 45-minute 16-node run).  Then each node's files are read back on the other with cold
# caches, both unmount, chk_mxfs -n.
#
# VERDICTS:
#   asked    agmeta_unwritten_ail_n: decisions about an unwritten change that was past the log.
#   met      agmeta_lsn_false_clean_n moved: the header LSN called an unwritten change written.
#   lost     P-READ-OVER-UNDESTAGED lines on AG metadata: such a buffer was discarded and re-read.
#   ctl      REPRODUCED (exit 0): lost > 0 or chk_mxfs not clean.  NOT-REPRODUCED (exit 1) otherwise.
#   fix      PASS (exit 0): met > 0, lost = 0, no error, every file whole, chk_mxfs clean.
#            INCONCLUSIVE (exit 2): the case was never met.  FAIL (exit 1) otherwise.
#   CORRUPTION (exit 5): a file read back wrong or chk_mxfs not clean in the fix arm.
#
# Bound for a queue line: prep 300 s + switches 40 + directories 40 + lead 20 and its end 40 + churn 60 and
# its end 40 + counters 60 + read-back 2 x 60 + unmount 2 x 60 + chk 120 = 960 s.
set -u
CONFIG=${1:-}
ARM=${ARM:-} SECS=${SECS:-60} LEAD=${LEAD:-20} DIRS=${DIRS:-4} SLOT=${SLOT:-200}
case "$ARM" in ctl) SEQ=0 ;; fix) SEQ=1 ;; *) echo "FLR_FAIL ARM must be ctl or fix (got '$ARM')"; exit 2 ;; esac
[ -n "$CONFIG" ] && [ "${2:-}" = pool ] && [ -n "${MXFS_POOL_NODES:-}" ] \
    || { echo "FLR_FAIL usage: ARM=ctl|fix $0 <configuration> pool, from a lap queue with '#@pool 2'"; exit 2; }
cd "$(dirname "$0")/.." || exit 2
read -r A B _ <<< "${MXFS_POOL_NODES//,/ }"
MNT=${MXFS_MNT:-/mnt/shared}
P=/sys/module/mxfs/parameters
stamp=$(date -u +%Y%m%dT%H%M%SZ)
LABEL="flr-$stamp-$ARM"
OUT="/mxfs/evidence/foreign_lsn_reclaim/${stamp}_${CONFIG//\//-}_${ARM}"
mkdir -p "$OUT" || exit 2
. tests/lib/rig.sh
fails=0
MARK="FLR-MARK-$stamp" KFILE=/root/flr_kmsg.txt
CHURN=/src/mxfs/tests/lib/shared_ag_churn.py
say() { echo "[$(date -u +%T)] $*" | tee -a "$OUT/summary.txt"; }
result() { say "FLR config=$CONFIG arm=$ARM verdict=$1 ${3:-}"; echo "RESULT: $1 label=$LABEL ${3:-} evidence=$OUT"; exit "$2"; }

MXFS_FORCE_PREP=1 ./run.sh "$CONFIG" --pool prep_cluster < /dev/null > "$OUT/prep.log" 2>&1 \
    || result PREP-FAILED 3 "prep_rc=$?"
mxfs_dev_resolve "$A" > "$OUT/device.txt"; DEV=$MXFS_DEV_RESOLVED
for n in $A $B; do
    value_now_into armv "$n" 20 "$OUT/arm_$n.txt" '^ARMED ' "the arm's switches on $n" \
        "echo $SEQ > $P/agmeta_undestaged_seq; echo 1 > $P/coldread_pta_window_us; for c in agmeta_unwritten_ail_n agmeta_lsn_false_clean_n agmeta_lsn_false_owed_n coldread_pta_calls_n; do echo 0 > $P/\$c; done; echo ARMED seq=\$(cat $P/agmeta_undestaged_seq) win=\$(cat $P/coldread_pta_window_us) m=\$(grep -c ' $MNT mxfs ' /proc/mounts) sv=\$(cat /sys/module/mxfs/srcversion)"
    say "$n $armv"
    [[ "$armv" == "ARMED seq=$SEQ win=1 m=1 sv="* ]] || result ABORT 2 "stage=arm($n)"
    kmsg_follow_start "$n" "$MARK" "$KFILE"
done
measure "$A" 40 "$OUT/dirs.txt" '^DIRS_OK' "the directories" "for k in \$(seq 0 $((DIRS - 1))); do mkdir $MNT/d.\$k || exit 1; done; for n in A B; do mkdir $MNT/lead.\$n; done; echo DIRS_OK"

rsx $((LEAD + 40)) "$B" "mkdir -p $MNT/lead.B/x; for k in \$(seq 0 $((DIRS - 1))); do mkdir $MNT/lead.B/x/d.\$k; done; python3 $CHURN run B $MNT/lead.B/x $LEAD 8 $DIRS" > "$OUT/lead_$B.txt"
say "$B lead: $(grep -a '^CHURN' "$OUT/lead_$B.txt" || echo 'no result')"
rsx $((SECS + 40)) "$A" "python3 $CHURN run A $MNT $SECS $DIRS $DIRS $SLOT" > "$OUT/churn_$A.txt" & pa=$!
rsx $((SECS + 40)) "$B" "python3 $CHURN run B $MNT $SECS $DIRS $DIRS $SLOT" > "$OUT/churn_$B.txt" & pb=$!
wait $pa; wait $pb
asked=0 met=0 owed=0 walks=0 lost=0 downs=0
for n in $A $B; do
    say "$n $(grep -a '^CHURN' "$OUT/churn_$n.txt" || echo 'CHURN gave no result')"
    value_now_into v "$n" 30 "$OUT/count_$n.txt" '^COUNT ' "the counters on $n" \
        "sed -n '/$MARK/,\$p' $KFILE > $KFILE.end; echo COUNT head=\$(cat /sys/fs/*/*/log/log_head_lsn 2>/dev/null | head -1) asked=\$(cat $P/agmeta_unwritten_ail_n) met=\$(cat $P/agmeta_lsn_false_clean_n) owed=\$(cat $P/agmeta_lsn_false_owed_n) walks=\$(cat $P/coldread_pta_calls_n) lost=\$(grep -acE 'P-READ-OVER-UNDESTAGED .*ops=xfs_(agf|agi|agfl|bnobt|cntbt|inobt|finobt)' $KFILE.end) downs=\$(grep -acE 'Shutting down filesystem|P-SHUTDOWN-FENCE' $KFILE.end)"
    say "$n $v"
    for f in asked met owed walks lost downs; do
        x=$(sed -n "s/.* $f=\([0-9]*\).*/\1/p" <<< "$v"); printf -v "$f" %d $(( ${!f} + ${x:-0} ))
    done
    rs 30 "$n" "grep -aE 'P-AGMETA-|P121-|P-READ-OVER|P131-|P-SHUTDOWN|hutting down|orruption' $KFILE.end | head -300" > "$OUT/lines_$n.txt"
done
tot="asked=$asked met=$met owed=$owed walks=$walks lost=$lost shutdown_lines=$downs"
[ "$walks" -gt 0 ] || result INCONCLUSIVE 2 "stage=discard_never_ran $tot"

bad=0
for pair in "$A A $B" "$B B $A"; do
    read -r w id r <<< "$pair"
    rs 30 "$r" "sync; echo 3 > /proc/sys/vm/drop_caches" > /dev/null
    rsx 60 "$r" "python3 $CHURN verify $id $MNT $DIRS" > "$OUT/verify_$w.txt"
    say "$(grep -a '^VERIFY' "$OUT/verify_$w.txt" || echo "VERIFY $w gave no result")"
    grep -aq '^VERIFY .* bad=0$' "$OUT/verify_$w.txt" || bad=1
    made=$(sed -n 's/^CHURN .* files=\([0-9]*\) .*/\1/p' "$OUT/churn_$w.txt")
    gone=$(sed -n 's/^CHURN .* removed=\([0-9]*\).*/\1/p' "$OUT/churn_$r.txt")
    want=${made:+${gone:+$((made - gone))}}
    # the control's workload dies of the damage: its counts decide nothing
    [ "$ARM" = fix ] || continue
    ck "$w: every live file is there" "$(sed -n 's/^VERIFY .* files=\([0-9]*\) .*/\1/p' "$OUT/verify_$w.txt")" "${want:-none}"
    ck "$w: no operation failed" "$(sed -n 's/^CHURN .* errors=\([0-9]*\) .*/\1/p' "$OUT/churn_$w.txt")" 0
done
um=0
for n in $A $B; do
    rsx 60 "$n" "timeout 55 umount $MNT; echo UMOUNT rc=\$?" > "$OUT/umount_$n.txt"
    grep -aq '^UMOUNT rc=0' "$OUT/umount_$n.txt" || um=1
done
[ "$um" = 0 ] || say "an unmount did not end with rc 0: $(cat "$OUT"/umount_*.txt | tr '\n' ' ')"
rsx 120 "$A" "timeout 110 /src/mxfs/tools/chk_mxfs -n $DEV; echo CHK rc=\$?" > "$OUT/chk.txt"
chk=$(sed -n 's/^CHK rc=//p' "$OUT/chk.txt" | tr -d '\r')
say "CHK rc=${chk:-none} $(grep -aE 'ERROR' "$OUT/chk.txt" | head -5 | tr '\n' ';')"
tot="$tot chk=${chk:-none}"
if [ "$ARM" = ctl ]; then
    { [ "$lost" -gt 0 ] || [ "${chk:-0}" != 0 ]; } && result REPRODUCED 0 "$tot"
    result NOT-REPRODUCED 1 "$tot"
fi
{ [ "$bad" = 0 ] && [ "$chk" = 0 ]; } || result CORRUPTION 5 "$tot"
ck "no unwritten AG metadata was read over, no shutdown, clean unmounts" "$lost/$downs/$um" 0/0/0
[ "$fails" = 0 ] || result FAIL 1 "$tot"
[ "$met" -gt 0 ] || result INCONCLUSIVE 2 "stage=case_never_met $tot"
result PASS 0 "$tot"
