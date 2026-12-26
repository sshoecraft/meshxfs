#!/bin/bash
# tests/fresh_walk_sibling_commit_lap.sh <configuration> pool
#
# Run from a lap queue with '#@pool 2'.  ARM=ctl|fix sets ag_walk_keep_tenure (0|1) at run time.
#
# THE DEFECT: D-FRESH-AG-GRANT-WALK-SHUTS-DOWN-OVER-OR-DISCARDS-A-SIBLING-TASKS-COMMIT.  A fresh AG
# grant is visible to the node's other tasks before the walks that drop the previous tenure's cached AG
# metadata.  A task that commits in that window has its pinned block taken for an earlier tenure's
# (P131-INVAL-REFUSED, the filesystem shuts down) or, once it is in the AIL, discarded
# (P121-COLDREAD-AIL-ARTIFACT with buf_tenure equal to tenure).
#
# THE SCHEDULE: fresh prep; dbg_fresh_walk_delay_ms=200 on both nodes holds the window open at every
# fresh grant; both nodes churn files for SECS (60) in directories whose AGs they share
# (tests/lib/shared_ag_churn.py), 8 processes each; each node's files read back on the other node with
# cold caches; both unmount; chk_mxfs -n.
#
# VERDICTS:
#   exposed  a grant slept in the window (dbg_fresh_walk_delay_n moved); that a sibling committed in it
#            is shown by the control's lines and by the fix arm's ag_walk_kept_tenure_n.
#   Only kernel lines after this lap's mark count: the follower replays the ring, which holds the
#   previous lap's lines when the VMs stay up between laps.
#   ctl      REPRODUCED (exit 0): a P131-INVAL-REFUSED, or a P121 line whose block carries the
#            grant's own tenure.  NOT-REPRODUCED (exit 1) otherwise.
#   fix      PASS (exit 0): neither line, ag_walk_kept_tenure_n moved (the case was met and kept),
#            no error, every file read back whole, chk_mxfs clean.  FAIL (exit 1) otherwise;
#            INCONCLUSIVE (exit 2) when the case was never met.
#   CORRUPTION (exit 5): a file read back wrong or chk_mxfs not clean in the fix arm.
#
# Bound for a queue line: prep 300 s + switches 40 + directories 40 + churn 60 + its end 40 + windows 40 +
# read-back 2 x 60 + unmount 2 x 60 + chk 120 = 880 s.
set -u
CONFIG=${1:-}
# IFB=0|1 sets ifree_unknown_bucket_find as well (default 1).  With ARM=fix IFB=0 the lap is the
# control of D-MID-LIST-UNLINKED-INODE-SKIPPED-AS-FREED-CUTS-THE-LIST: chk_mxfs finds orphans.
IFB=${IFB:-1}
ARM=${ARM:-} SECS=${SECS:-60} DIRS=${DIRS:-64}
case "$ARM" in ctl) KEEP=0 ;; fix) KEEP=1 ;; *) echo "FWS_FAIL ARM must be ctl or fix (got '$ARM')"; exit 2 ;; esac
[ -n "$CONFIG" ] && [ "${2:-}" = pool ] && [ -n "${MXFS_POOL_NODES:-}" ] \
    || { echo "FWS_FAIL usage: ARM=ctl|fix $0 <configuration> pool, from a lap queue with '#@pool 2'"; exit 2; }
cd "$(dirname "$0")/.." || exit 2
read -r A B _ <<< "${MXFS_POOL_NODES//,/ }"
MNT=${MXFS_MNT:-/mnt/shared}
P=/sys/module/mxfs/parameters
stamp=$(date -u +%Y%m%dT%H%M%SZ)
LABEL="fws-$stamp-$ARM-ifb$IFB"
OUT="/mxfs/evidence/fresh_walk_sibling/${stamp}_${CONFIG//\//-}_${ARM}_ifb$IFB"
mkdir -p "$OUT" || exit 2
. tests/lib/rig.sh
fails=0
MARK="FWS-MARK-$stamp" KFILE=/root/fws_kmsg.txt
CHURN=/src/mxfs/tests/lib/shared_ag_churn.py
say() { echo "[$(date -u +%T)] $*" | tee -a "$OUT/summary.txt"; }
result() { say "FWS config=$CONFIG arm=$ARM ifb=$IFB verdict=$1 ${3:-}"; echo "RESULT: $1 label=$LABEL ${3:-} evidence=$OUT"; exit "$2"; }

MXFS_FORCE_PREP=1 ./run.sh "$CONFIG" --pool prep_cluster < /dev/null > "$OUT/prep.log" 2>&1 \
    || result PREP-FAILED 3 "prep_rc=$?"
mxfs_dev_resolve "$A" > "$OUT/device.txt"; DEV=$MXFS_DEV_RESOLVED
for n in $A $B; do
    value_now_into armv "$n" 20 "$OUT/arm_$n.txt" '^ARMED ' "the arm's switches on $n" \
        "echo $IFB > $P/ifree_unknown_bucket_find; echo $KEEP > $P/ag_walk_keep_tenure; echo 200 > $P/dbg_fresh_walk_delay_ms; echo ARMED keep=\$(cat $P/ag_walk_keep_tenure) delay=\$(cat $P/dbg_fresh_walk_delay_ms) m=\$(grep -c ' $MNT mxfs ' /proc/mounts) sv=\$(cat /sys/module/mxfs/srcversion)"
    say "$n $armv"
    [[ "$armv" == "ARMED keep=$KEEP delay=200 m=1 sv="* ]] || result ABORT 2 "stage=arm($n)"
    kmsg_follow_start "$n" "$MARK" "$KFILE"
done
measure "$A" 40 "$OUT/dirs.txt" '^DIRS_OK' "the directories" "for k in \$(seq 0 $((DIRS - 1))); do mkdir $MNT/d.\$k || exit 1; done; echo DIRS_OK"

rsx $((SECS + 60)) "$A" "python3 $CHURN run A $MNT $SECS 8 $DIRS" > "$OUT/churn_$A.txt" & pa=$!
rsx $((SECS + 60)) "$B" "python3 $CHURN run B $MNT $SECS 8 $DIRS" > "$OUT/churn_$B.txt" & pb=$!
wait $pa; wait $pb
slept=0 kept=0 refused=0 stolen=0 downs=0
for n in $A $B; do
    say "$n $(grep -a '^CHURN' "$OUT/churn_$n.txt" || echo 'CHURN gave no result')"
    value_now_into v "$n" 30 "$OUT/count_$n.txt" '^COUNT ' "the counters on $n" \
        "sed -n '/$MARK/,\$p' $KFILE > $KFILE.end; echo COUNT unknown=\$(cat $P/ifree_unknown_bucket_n) skipped=\$(grep -ac 'why=bucket-empty' $KFILE.end) notfound=\$(grep -ac 'P-UNLPRE-NOTFOUND' $KFILE.end) nobucket=\$(grep -ac 'P-UNLPRE-NOBUCKET' $KFILE.end) slept=\$(cat $P/dbg_fresh_walk_delay_n) kept=\$(cat $P/ag_walk_kept_tenure_n) refused=\$(grep -ac 'P131-INVAL-REFUSED' $KFILE.end) stolen=\$(grep -aE 'P121-COLDREAD-AIL-ARTIFACT' $KFILE.end | awk '{b=\"\";t=\"\";for(i=1;i<=NF;i++){if(\$i~/^buf_tenure=/)b=substr(\$i,12);if(\$i~/^tenure=/)t=substr(\$i,8)}if(b!=\"\"&&b==t)c++}END{print c+0}') downs=\$(grep -acE 'Shutting down filesystem|P-SHUTDOWN-FENCE' $KFILE.end)"
    say "$n $v"
    for f in slept kept refused stolen downs; do
        x=$(sed -n "s/.* $f=\([0-9]*\).*/\1/p" <<< "$v"); printf -v "$f" %d $(( ${!f} + ${x:-0} ))
    done
    rs 30 "$n" "grep -aE 'P131-|P121-|P-SHUTDOWN|hutting down|P-AGFL-READ-PREWALK' $KFILE.end | head -200" > "$OUT/lines_$n.txt"
done
tot="slept=$slept kept=$kept refused=$refused stolen=$stolen shutdown_lines=$downs"
[ "$slept" -gt 0 ] || result INCONCLUSIVE 2 "stage=window_never_opened $tot"
if [ "$ARM" = ctl ]; then
    [ $((refused + stolen)) -gt 0 ] && result REPRODUCED 0 "$tot"
    result NOT-REPRODUCED 1 "$tot"
fi

bad=0
for pair in "$A A $B" "$B B $A"; do
    read -r w id r <<< "$pair"
    rs 30 "$r" "sync; echo 3 > /proc/sys/vm/drop_caches" > /dev/null
    measure "$r" 60 "$OUT/verify_$w.txt" '^VERIFY ' "$w's files read on $r" "python3 $CHURN verify $id $MNT $DIRS"
    say "$(grep -a '^VERIFY' "$OUT/verify_$w.txt")"
    grep -aq '^VERIFY .* bad=0$' "$OUT/verify_$w.txt" || bad=1
    want=$(sed -n 's/^CHURN .* files=\([0-9]*\) .*/\1/p' "$OUT/churn_$w.txt")
    ck "$w: every live file is there" "$(sed -n 's/^VERIFY .* files=\([0-9]*\) .*/\1/p' "$OUT/verify_$w.txt")" "${want:-none}"
    ck "$w: no operation failed" "$(sed -n 's/^CHURN .* errors=\([0-9]*\) .*/\1/p' "$OUT/churn_$w.txt")" 0
done
for n in $A $B; do
    measure "$n" 60 "$OUT/umount_$n.txt" '^UMOUNT rc=0' "the unmount on $n" "timeout 55 umount $MNT; echo UMOUNT rc=\$?"
done
rsx 120 "$A" "timeout 110 /src/mxfs/tools/chk_mxfs -n $DEV; echo CHK rc=\$?" > "$OUT/chk.txt"
say "$(grep -a -A200 '^Orphan inode audit' "$OUT/chk.txt" | grep -aoE '\([0-9]+ allocated.*\)' | head -1)"
say "$(grep -a '^CHK' "$OUT/chk.txt")"
grep -aq '^CHK rc=0' "$OUT/chk.txt" || bad=1
[ "$bad" = 0 ] || result CORRUPTION 5 "$tot"
ck "no walk refused or took a sibling's commit, no shutdown" "$refused/$stolen/$downs" 0/0/0
[ "$fails" = 0 ] || result FAIL 1 "$tot"
[ "$kept" -gt 0 ] || result INCONCLUSIVE 2 "stage=case_never_met $tot"
result PASS 0 "$tot"
