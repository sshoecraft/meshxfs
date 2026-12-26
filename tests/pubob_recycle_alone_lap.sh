#!/bin/bash
# tests/pubob_recycle_alone_lap.sh <label>
#
# D-PUBOB-RECYCLE-ALONE-KEEPS-FREE-ENTRY-ON-NEW-LIFE, on two nodes sharing a CAW LUN: a free-publication entry the
# survivor still holds from before its peer left meets the same inode number allocated again while the survivor is
# alone, and the peer's rejoin then makes the survivor release the AG.
#
# WHY THIS SHAPE.  The release gate's FREE arm (xfs/xfs_mxfs_ag_lock.c, the FREE obligations at the AG handoff)
# publishes a committed free whose home dinode is LIVE only when the entry's chain is above 0 and its tenure is the
# one the release retires; otherwise it calls the home image FOREIGN and drops the entry (no harm).  So the number
# must be recycled while two nodes are up, inside one AG tenure, before its last free: a chained FREE.  Then
# mxfs_pubob_recycle (xfs/xfs_mxfs_pubob.c) on the survivor alone: with pubob_recycle_alone=0 (the control) it
# returns early and the FREE stays actionable against the new, live life; at the release the gate re-publishes, never
# reads mode 0 at home, and refuses (P-FREEOB-REFUSED, a shutdown).  With 1 (the fix) the entry becomes CHAIN_LIVE.
#
# WHY NOT REMOVE / SYNC / CREATE.  lapq_pra1 (4 laps, all VACUOUS): under two nodes mxfsaild writes the committed
# free image ~10 ms after the ifree commits (P55C-FREE-FLUSH, P-FREEPUB-WRITE) and that completion discharges and
# drops the FREE entry, so a create in a later ssh step (~400 ms on) recycles a number that has no entry: no chain.
# A remove and a create back to back do not reuse it either (lapq_pra3: 40 pairs, never the same number: the
# create allocates before the remove's inactivation has freed N).  What does: hold the remove's ifree between its
# commit (N free in the inobt) and its FREE commit with freeob_commit_delay_ms, and start the create inside the hold;
# its lookup of N retries on the inode still being inactivated and recycles it as the FREE commits, ahead of
# mxfsaild.  And a FREE committed under two nodes is published the same way before any departure, so the entry the
# survivor carries alone has to be committed ALONE: the ifree must begin under two nodes (FREE_PENDING, keeping the
# chain) and commit after the peer left (freeob_resolve_pending resolves it to FREE; alone, nothing discharges it).
# The same delay holds that ifree while B unmounts: the mechanism lapq_sol4 used.
#
# WHICH BUILD HAS THE PATH.  A mount that has had a peer answers "not single-node" after the peer leaves while
# sole_survivor_multi=1, the module's default (dlm/v5_mount.c mxfs_v5_dlm_is_single_node), so on the shipped build the
# recycle's single-node return never fires and the survivor's FREE commits and is published on the multi-node path
# (lapq_pra3 lap 1: freeob_resolved_alone_n did not move, mxfsaild wrote the free 12 ms after the commit).  The
# record's path needs sole_survivor_multi=0.  (lapq_pra4 then showed the chain itself is never built: the allocator
# refuses a number that holds a free-publication entry, P946-VALIDATE-PUBPEND, and the record was removed as
# disproved; pubob_recycle_alone left the module with it, so a build without it runs ARM=default only.)  ARMS: control = sole_survivor_multi 0, pubob_recycle_alone 0 (the
# defect as recorded); fix = 0 and 1 (the change); default = 1 and 1 (the shipped build, same choreography).
#
# STEPS.  Power up the two pool nodes; prep (format, module, mount).  On A, dynamic debug for xfs_mxfs_pubob.c and
#   xfs_mxfs_ag_lock.c, sole_survivor_multi and pubob_recycle_alone per the arm, freeob_commit_delay_ms 0.  A mark in
#   A's kernel log.  On A, in a directory of its own (B touches nothing there until step 6):
#     1. create f0 (inode N), sync;
#     2. freeob_commit_delay_ms=3000; remove f0 in the background; 1 s later create g0 (it recycles N as f0's FREE
#        commits: P-FREEOB-CHAIN-LIVE for N, chain 1); delay back to 0;
#     3. A: freeob_commit_delay_ms=25000; in the background remove g0 (its ifree begins under two nodes: FREE_PENDING)
#        and, when the remove returns, mark and create h0 at once (N again, the recycle on the survivor alone);
#        1 s later B unmounts cleanly, inside A's 25 s window.  A's freeob_resolved_alone_n read before and after;
#     4. A: freeob_commit_delay_ms back to 0;
#     6. B mounts again, removes h0 (inode N: its ifree needs N's AG, so A must release it and the gate runs) and
#        creates b0 in A's directory;
#     7. A's kernel log from the mark; a write on A (alive or shut down); both unmount; chk_mxfs -n; both mount.
# READ.
#   EXPOSED (the lap reached the state): g0 and h0 got inode N; A logged P-FREEOB-CHAIN-LIVE for N in step 2;
#     B's unmount returned before A's remove; with sole_survivor_multi 0, freeob_resolved_alone_n rose in step 3 (the
#     ifree's FREE committed alone); B's remove of h0 returned.  Otherwise RESULT: VACUOUS with which failed.
#   control PASS (exposed=1): A logged P-FREEOB-REFUSED (or a shutdown) at the release: the defect.
#   fix PASS: A logged P-FREEOB-CHAIN-LIVE for N while alone (step 3's create: the recycle retired the FREE), and the
#     checks below.  default PASS: the checks below.  Both: no P-FREEOB-REFUSED, no P-FREEOB-UNPUBLISHED for N, no
#     shutdown, the write on A after step 6 succeeds, B's remove and create returned 0, chk_mxfs -n clean, both mount,
#     no hard fault line.
# Env: ARM=control|fix|default (default fix), MXFS_CONFIG (default 2/disk/caw/direct), MXFS_NODE_LIST/MXFS_POOL_NODES.
# Bound (derived): power-up, prep_cluster and probe steps 234 (lapq_cgo1, 101 and 117 s doubled); step 1, 10; step 2,
#   the 3 s hold + ssh = 10 (the step's 30 s capture, bound 20); step 3, the 25 s window + 5 s for the create + ssh = 40,
#   B's unmount inside it (30); step 4, 10; B's mount 71 (the CAW mount, lapq_rx6); step 6's remove waits on A's
#   release: the gate's 8 x 2 s retries 16 + 22 = 38 (bound 60), the create 10; kernel log 40; the closing write 20,
#   unmounts 2 x 30, chk_mxfs -n 22, two mounts 2 x 71 = 244.  Sum 234 + 10 + 20 + 40 + 10 + 71 + 70 + 40 + 244 = 739 s.
#   Line bound 810 s.
set -u
LABEL=${1:?label}
HERE="$(cd "$(dirname "$0")/.." && pwd)"
cd "$HERE" || exit 2
TREE=$(basename "$PWD")
export MXFS_NODE_LIST=${MXFS_NODE_LIST:-${MXFS_POOL_NODES:-}}
A=${MXFS_NODE_LIST%%,*}
B=$(echo "$MXFS_NODE_LIST" | cut -d, -f2)
[ -n "$A" ] && [ -n "$B" ] && [ "$A" != "$B" ] || { echo "RESULT: ABORT label=$LABEL stage=nodes two pool nodes needed (got '$MXFS_NODE_LIST')"; exit 2; }
export MXFS_CONFIG=${MXFS_CONFIG:-2/disk/caw/direct}
case "$MXFS_CONFIG" in */disk/*) TRANSPORT=caw ;; *) TRANSPORT=tcp ;; esac
ARM=${ARM:-fix}
# SSM: sole_survivor_multi on A.  1 (the module's default) keeps a mount that has had a peer on the multi-node arms
# after the peer leaves, so mxfs_v5_dlm_is_single_node never answers yes for it and the recycle's single-node return
# cannot fire (lapq_pra3: the survivor's FREE committed and was published on the multi-node path).  The record's
# path exists only with 0, so the control and the fix run with 0 and the default arm checks the shipped build.
case "$ARM" in control) SW=0; SSM=0 ;; fix) SW=1; SSM=0 ;; default) SW=1; SSM=1 ;;
    *) echo "RESULT: ABORT label=$LABEL stage=args ARM must be control, fix or default (got '$ARM')"; exit 2 ;; esac
MNT=/mnt/shared
D=$MNT/pubob_$LABEL
OUT=/mxfs/evidence/$(date -u +%Y%m%dT%H%M%SZ)_pubobalone_$LABEL
mkdir -p "$OUT"
fails=0
. "$HERE/tests/lib/rig.sh"
. "$HERE/tests/lib/lap_wait_bound.sh"
s0=$(date +%s); el() { echo $(( $(date +%s) - s0 )); }
field() { grep -aoE "(^| )$2=[^ ]*" "$1" | head -1 | cut -d= -f2; }
abort() { echo "ABORT: $2"; echo "RESULT: ABORT label=$LABEL stage=$1 evidence=$OUT"; exit 2; }
KO=/src/$TREE/mxfs.ko; KO_MD5=$(md5sum mxfs.ko | awk '{print $1}')
if [ -n "${MXFS_KO:-}" ] && [ -r "$MXFS_KO" ]; then KO=$MXFS_KO; KO_MD5=$(md5sum "$MXFS_KO" | awk '{print $1}'); fi
HARDRX='shutting down filesystem|Shutting down filesystem|BUG:|Oops|[Cc]orruption|Metadata CRC error|Structure needs cleaning'
PARAMS=/sys/module/mxfs/parameters
echo "=== pubob_recycle_alone_lap label=$LABEL arm=$ARM config=$MXFS_CONFIG A=$A B=$B ko_md5=$KO_MD5 $(date -u +%FT%TZ) ==="

lap_wait_bounded 102 $((102 + 240)) "$OUT/power.waits" scripts/lab_power.sh up "$A" "$B" < /dev/null > "$OUT/power.log" 2>&1 || abort power "power-up of $A,$B"
ensure_src_or_abort "$A"
ensure_src_or_abort "$B"
MXFS_FORCE_PREP=1 ./run.sh "$MXFS_CONFIG" --pool prep_cluster < /dev/null > "$OUT/prep.log" 2>&1 || abort prep "prep_cluster failed"
lun_of() { rs 15 "$1" "awk '\$2 == \"$MNT\" && \$3 == \"mxfs\" {print \$1}' /proc/mounts | head -1" | tr -d '\r\n'; }
LA=$(lun_of "$A"); LB=$(lun_of "$B")
[ -n "$LA" ] && [ -n "$LB" ] || abort device "no mxfs mount after the prep (A '$LA', B '$LB')"
trap 'rs 20 "$A" "echo 0 > $PARAMS/freeob_commit_delay_ms; [ -e $PARAMS/pubob_recycle_alone ] && echo 1 > $PARAMS/pubob_recycle_alone; echo 1 > $PARAMS/sole_survivor_multi; echo \"file xfs_mxfs_pubob.c -p; file xfs_mxfs_ag_lock.c -p\" > /sys/kernel/debug/dynamic_debug/control" > /dev/null; true' EXIT

mk="PUBOB-$LABEL-$$"
measure "$A" 20 "$OUT/knobs.txt" '^SW_NOW=' "the switch and dynamic debug on A" \
    "echo 0 > $PARAMS/freeob_commit_delay_ms; echo $SSM > $PARAMS/sole_survivor_multi; echo SSM_NOW=\$(cat $PARAMS/sole_survivor_multi); if [ -e $PARAMS/pubob_recycle_alone ]; then echo $SW > $PARAMS/pubob_recycle_alone; echo SW_NOW=\$(cat $PARAMS/pubob_recycle_alone); else echo SW_NOW=absent; fi; echo 'file xfs_mxfs_pubob.c +p; file xfs_mxfs_ag_lock.c +p' > /sys/kernel/debug/dynamic_debug/control; echo DD_RC=\$?; echo '$mk' > /dev/kmsg"
[ "$(field "$OUT/knobs.txt" SW_NOW)" = "$SW" ] || { [ "$ARM" = default ] && [ "$(field "$OUT/knobs.txt" SW_NOW)" = absent ]; } || abort knobs "pubob_recycle_alone on A reads '$(field "$OUT/knobs.txt" SW_NOW)', not $SW (does the module carry it?)"
[ "$(field "$OUT/knobs.txt" DD_RC)" = 0 ] || abort knobs "dynamic debug could not be turned on for the two files on A"
[ "$(field "$OUT/knobs.txt" SSM_NOW)" = "$SSM" ] || abort knobs "sole_survivor_multi on A reads '$(field "$OUT/knobs.txt" SSM_NOW)', not $SSM"

# astep <tag> <cmd>: one step on A, its output and the inode number it prints (INO=)
astep() { measure "$A" 30 "$OUT/a_$1.txt" '^STEP_RC=[0-9]+$' "step $1 on A" "$2; echo STEP_RC=\$?"; }
astep 1 "mkdir -p $D && touch $D/f0 && sync && echo INO=\$(stat -c %i $D/f0)"
N=$(field "$OUT/a_1.txt" INO)
[ -n "$N" ] || abort step1 "no inode number for f0"
# 2. chain the number under two nodes: remove and create back to back, inside the ~10 ms before mxfsaild publishes
# 2. chain the number under two nodes: f0's ifree is held 3 s between its commit and the FREE commit
# (freeob_commit_delay_ms); g0's create, started 1 s in, finds N free in the inobt and its lookup retries on the
# inode still being inactivated, so it recycles N the moment the FREE commits -- before mxfsaild publishes it
astep 2 "echo 3000 > $PARAMS/freeob_commit_delay_ms; rm -f $D/f0 & sleep 1; touch $D/g0; wait; echo 0 > $PARAMS/freeob_commit_delay_ms; echo INO=\$(stat -c %i $D/g0)"
N3=$(field "$OUT/a_2.txt" INO)
window_into "$OUT/kmsg_a_mid.txt" "$A" 40 "$mk"
chain_multi=$(grep -ac "P-FREEOB-CHAIN-LIVE ino=$N " "$OUT/kmsg_a_mid.txt")
GOT=$( [ "$chain_multi" -ge 1 ] && echo 1 || echo 0 ); TRIES=1
echo "STAGE multi: f0=$N g0=$N3 chain_live_lines_for_N=$chain_multi"

# 3. the departure inside the ifree's commit window, then the create alone
mk5="PUBOB-$LABEL-alone-$$"
R0=$(rs 15 "$A" "cat $PARAMS/freeob_resolved_alone_n" | tr -dc 0-9)
measure "$A" 20 "$OUT/a_3start.txt" '^BG_STARTED=' "A's background remove under the commit delay" \
    "echo 25000 > $PARAMS/freeob_commit_delay_ms; rm -f /tmp/pubob_$LABEL.out; nohup sh -c \"s=\\\$(date +%s%3N); rm -f $D/g0; e=\\\$(date +%s%3N); echo '$mk5' > /dev/kmsg; touch $D/h0; echo RM_START=\\\$s RM_END=\\\$e INO=\\\$(stat -c %i $D/h0) DONE=1\" > /tmp/pubob_$LABEL.out 2>&1 < /dev/null & echo BG_STARTED=1"
sleep 1
measure "$B" 60 "$OUT/umount_b.txt" '^UMOUNT_RC=[0-9]+ END=[0-9]+$' "B's unmount inside A's window" \
    "timeout 40 umount $MNT; r=\$?; echo UMOUNT_RC=\$r END=\$(date +%s%3N)"
URC=$(field "$OUT/umount_b.txt" UMOUNT_RC); UEND=$(field "$OUT/umount_b.txt" END)
[ "$URC" = 0 ] || abort umount "B's unmount failed (rc '$URC')"
measure "$A" 45 "$OUT/a_3.txt" '^DONE=1' "A's remove and create to finish" \
    "for i in \$(seq 1 40); do grep -q DONE=1 /tmp/pubob_$LABEL.out 2>/dev/null && break; sleep 1; done; cat /tmp/pubob_$LABEL.out; echo 0 > $PARAMS/freeob_commit_delay_ms; echo DELAY_NOW=\$(cat $PARAMS/freeob_commit_delay_ms); echo R1=\$(cat $PARAMS/freeob_resolved_alone_n); grep -q DONE=1 /tmp/pubob_$LABEL.out && echo DONE=1"
N5=$(field "$OUT/a_3.txt" INO); REND=$(field "$OUT/a_3.txt" RM_END); R1=$(field "$OUT/a_3.txt" R1)
[ "$(field "$OUT/a_3.txt" DELAY_NOW)" = 0 ] || abort knobs "freeob_commit_delay_ms on A did not return to 0"
resolved=$(( ${R1:-0} - ${R0:-0} ))
b_left_first=0; [ -n "$UEND" ] && [ -n "$REND" ] && [ "$UEND" -lt "$REND" ] && b_left_first=1
window_into "$OUT/kmsg_a_alone.txt" "$A" 40 "$mk5"
chain_alone=$(grep -ac "P-FREEOB-CHAIN-LIVE ino=$N " "$OUT/kmsg_a_alone.txt")
broken_alone=$(grep -ac "P-FREEOB-CHAIN-BROKEN ino=$N " "$OUT/kmsg_a_alone.txt")
echo "STAGE alone: h0=$N5 resolved_alone=$resolved (R0=$R0 R1=$R1) b_unmount_end=$UEND a_rm_end=$REND b_left_first=$b_left_first chain_live_lines_for_N=$chain_alone chain_broken_lines_for_N=$broken_alone"

# 6. B back; its remove of h0 (inode N) needs N's AG, so A must release it and the gate runs
rsx 200 "$B" "MXFS_DEV='$LB' MXFS_KO='$KO' MXFS_KO_MD5='$KO_MD5' MXFS_REPO='/src/$TREE' MXFS_RETIRE_CONTRACT='' timeout 180 bash /src/$TREE/tests/setup/prep_node.sh $TRANSPORT 2>&1 | tail -3; echo PREP_RC=\${PIPESTATUS[0]}" > "$OUT/mount_b.txt" 2>&1
grep -qa '^NODE_PREP_OK' "$OUT/mount_b.txt" || abort remount "B did not mount again: $(grep -a 'NODE_PREP_FAIL' "$OUT/mount_b.txt" | head -1 | cut -c1-200)"
measure "$B" 70 "$OUT/b_rm.txt" '^BRM_RC=[0-9]+ ms=[0-9]+$' "B's remove of h0" \
    "s=\$(date +%s%3N); timeout 60 rm -f $D/h0; r=\$?; e=\$(date +%s%3N); echo BRM_RC=\$r ms=\$((e-s))"
BRM=$(field "$OUT/b_rm.txt" BRM_RC)
measure "$B" 70 "$OUT/b_create.txt" '^BCREATE_RC=[0-9]+ ms=[0-9]+$' "B's create in A's directory" \
    "s=\$(date +%s%3N); timeout 60 touch $D/b0; r=\$?; e=\$(date +%s%3N); echo BCREATE_RC=\$r ms=\$((e-s))"
BRC=$(field "$OUT/b_create.txt" BCREATE_RC)
measure "$A" 30 "$OUT/a_after.txt" '^AWRITE_RC=[0-9]+$' "a write on A after the hand-over" "timeout 20 sh -c 'echo x > $D/a_after && sync'; echo AWRITE_RC=\$?"
AWR=$(field "$OUT/a_after.txt" AWRITE_RC)
window_into "$OUT/kmsg_a.txt" "$A" 40 "$mk"
refused=$(cnt "$OUT/kmsg_a.txt" 'P-FREEOB-REFUSED')
unpub=$(grep -ac "P-FREEOB-UNPUBLISHED ag=[0-9]* ino=$N " "$OUT/kmsg_a.txt")
shut=$(grep -acE 'hutting down filesystem' "$OUT/kmsg_a.txt")
grep -aE "P-FREEOB-(REFUSED|UNPUBLISHED|CHAIN|FOREIGN|PUBLISHED)[^ ]* (ag=[0-9]* )?ino=$N |P-FREEOB-REFUSED|hutting down" "$OUT/kmsg_a.txt" | head -12 | sed 's/^/  A: /' | cut -c1-280
echo "STAGE release: b_rm_rc=$BRM [$(grep -a '^BRM_RC' "$OUT/b_rm.txt")] b_create_rc=$BRC [$(grep -a '^BCREATE_RC' "$OUT/b_create.txt")] a_write_rc=$AWR refused=$refused unpublished_N=$unpub shutdown_lines=$shut"

# 7. the volume
nm=0
for n in "$A" "$B"; do rs 100 "$n" "timeout 90 umount $MNT" > /dev/null; done
value_now_into r "$A" 60 "$OUT/chk_n.txt" '^CHK_RC=[0-9]+$' "the cold chk_mxfs -n on A" "timeout 50 /src/$TREE/tools/chk_mxfs -n $LA > /dev/null 2>&1; echo CHK_RC=\$?"
CN=${r#CHK_RC=}
for n in "$A" "$B"; do
    l=$LA; [ "$n" = "$B" ] && l=$LB
    rsx 200 "$n" "MXFS_DEV='$l' MXFS_KO='$KO' MXFS_KO_MD5='$KO_MD5' MXFS_REPO='/src/$TREE' MXFS_RETIRE_CONTRACT='' timeout 180 bash /src/$TREE/tests/setup/prep_node.sh $TRANSPORT 2>&1 | tail -3; echo PREP_RC=\${PIPESTATUS[0]}" > "$OUT/mount_end_$n.txt" 2>&1
    grep -qa '^NODE_PREP_OK' "$OUT/mount_end_$n.txt" && nm=$((nm + 1))
done
hard=0
for n in "$A" "$B"; do
    window_into "$OUT/kmsg_end_$n.txt" "$n" 40
    c=$(grep -acE "$HARDRX" "$OUT/kmsg_end_$n.txt"); hard=$((hard + c))
done
for n in "$A" "$B"; do rs 100 "$n" "timeout 90 umount $MNT" > /dev/null; done

common="arm=$ARM ino_f0=$N ino_loop=$N3 ino_h0=$N5 chain_tries=$TRIES chain_live_multi=$chain_multi resolved_alone=$resolved b_left_first=$b_left_first chain_live_alone=$chain_alone chain_broken_alone=$broken_alone b_rm_rc=$BRM b_create_rc=$BRC a_write_rc=$AWR refused=$refused unpublished_N=$unpub shutdown_lines=$shut chk_n=$CN mounted_end=$nm/2 hard_lines_end=$hard wall=$(el)s evidence=$OUT"
why=""
{ [ "$N3" = "$N" ] && [ "$N5" = "$N" ]; } || why=inode-not-reused
[ -n "$why" ] || { [ "$GOT" = 1 ] && [ "$chain_multi" -ge 1 ]; } || why=no-chained-entry-under-two-nodes
[ -n "$why" ] || [ "$b_left_first" = 1 ] || why=b-still-up-when-the-remove-returned
[ -n "$why" ] || [ "$SSM" = 1 ] || [ "$resolved" -ge 1 ] || why=free-not-committed-alone
[ -n "$why" ] || [ -n "$BRM" ] || why=b-remove-never-returned
if [ -n "$why" ]; then echo "RESULT: VACUOUS label=$LABEL why=$why $common"; exit 3; fi
if [ "$ARM" = control ]; then
    ck "control: A refused the release (P-FREEOB-REFUSED or a shutdown)" "$( [ "$refused" -ge 1 ] || [ "$shut" -ge 1 ] && echo 1 || echo 0)" 1
    echo "RESULT: $( [ $fails = 0 ] && echo PASS || echo FAIL ) label=$LABEL control exposed=$( [ $fails = 0 ] && echo 1 || echo 0 ) $common"
    exit $( [ $fails = 0 ] && echo 0 || echo 1 )
fi
[ "$ARM" = fix ] && ck "fix: the recycle alone retired the FREE (P-FREEOB-CHAIN-LIVE for N while alone)" "$( [ "$chain_alone" -ge 1 ] && echo 1 || echo 0)" 1
ck "fix: no P-FREEOB-REFUSED" "$refused" 0
ck "fix: no P-FREEOB-UNPUBLISHED for N" "$unpub" 0
ck "fix: no shutdown on A" "$shut" 0
ck "fix: B's remove of h0 returned 0" "$BRM" 0
ck "fix: B's create returned 0" "$BRC" 0
ck "fix: a write on A after the hand-over" "$AWR" 0
ck "fix: cold chk_mxfs -n" "$CN" 0
ck "fix: both nodes mount after" "$nm" 2
ck "fix: no hard fault line in either kernel log" "$hard" 0
echo "RESULT: $( [ $fails = 0 ] && echo PASS || echo FAIL ) label=$LABEL fix fails=$fails $common"
[ $fails = 0 ]
