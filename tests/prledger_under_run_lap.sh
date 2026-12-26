#!/bin/bash
# tests/prledger_under_run_lap.sh <label>
#
# D-MOUNT-READ-BEFORE-AN-OFFLINE-MARK-WRITES-ITS-PR-LEDGER-UNDER-THE-RUN, on two nodes and a shared SCSI LUN: a mount
# that read the superblock before an offline run marked it reaches its PR REGISTER while the run holds the LUN's
# reservation (Write Exclusive - Registrants Only under the run's MXOR key).  REGISTER is allowed under any
# reservation and a registrant may write under that one, so the mount's PR-ledger publish (a COMPARE AND WRITE into
# the region the envelope names at prkey_offset) lands inside the run, and only the RESERVE after it is refused.
#   ARM=control (prledger_tool_resv_check=0 on B): the publish lands -- the ledger region read from the platter
#     changes inside the run's hold (B's kernel log: P-PRKEY-PUBLISHED, then the refused RESERVE).
#   ARM=fix (the default, prledger_tool_resv_check=1): after its REGISTER B reads the reservation, finds the run's
#     key and refuses before writing anything (P-PRLEDGER-TOOL-RESV path=<tcp|caw>), and its unwind unregisters;
#     the ledger region is byte-for-byte what it was before B registered.
#
# STEPS.  Power up the two pool nodes; prep (format with the frozen tool set, module, mount); unmount both.  The frozen
#   tool set (TOOLSET) is copied to A's own disk and its md5 compared with this host's.  A settling chk_mxfs -y, then the
#   primary superblock's sb_fdblocks set off by 1000 (CRC refreshed): a repair chk_mxfs -y claims the volume for at its
#   first write.  B's mount is started with dbg_preclaim_delay_ms (held between its superblock read, which sees no
#   mark, and its DLM init: pal/linux/xfs_super.c P-DBG-PRECLAIM-DELAY).  Once B's kernel log shows the hold, A runs
#   chk_mxfs -y with MXFS_OFF_TEST_HOLD=claimed:<HOLD> (tools/mxfs_offline.h: the run has marked, looked twice, taken
#   its reservation, and stands before its first repair write).  With A standing there: the ledger region from A
#   (BEFORE), and B's kernel log must not yet carry P-PRKEY-REGISTERED.  B's hold ends; it registers and is refused.
#   Once B's mount has returned, and A still stands at its hold: the ledger region again (AFTER).  A's hold ends and its
#   repair finishes.  Then a cold chk_mxfs -n from A, both nodes mount and unmount, the kernel logs.
# READ.
#   EXPOSED (the lap entered the path): A stood at its hold (TEST HOLD at claimed), B's kernel log carries
#     P-PRKEY-REGISTERED after its hold, and B's mount returned while A still stood at its hold.  Otherwise
#     RESULT: VACUOUS with what happened instead.
#   control PASS (exposed=1): the ledger region changed between BEFORE and AFTER, B's own entry (found by the key of
#     its 'P-PRKEY-REGISTERED' line) changed on the platter between the two reads, B's kernel log carries no
#     P-PRLEDGER-TOOL-RESV, and B's mount failed.  (A publish that reuses this boot's entry logs only the entry's
#     transition, 'P-PRKEY-REGISTERED idx=', not P-PRKEY-PUBLISHED: the platter is what is graded.)
#   fix PASS: B's mount failed; B's kernel log carries P-PRLEDGER-TOOL-RESV path=<transport>, no P-PRKEY-PUBLISHED, and
#     'scsipr: unregistered key' (its key let go); the ledger region's sum is unchanged; A's chk_mxfs -y ends 0 or 1
#     with the mark clear; chk_mxfs -n is clean; both nodes mount; no hard fault line in either kernel log.
# Env: TOOLSET (required), ARM=control|fix (default fix), MXFS_CONFIG (default 2/net/mesh/direct), MXFS_NODE_LIST/
#   MXFS_POOL_NODES (two nodes), MXFS_KO, DELAY_MS (45000), HOLD (A's hold at claimed, s; default DELAY_MS/1000 + 120).
# Bound (derived, from tests/chk_restore_under_mount_lap.sh's measured numbers, which hold a mount the same way):
#   power-up, prep_cluster and probe steps 234 (lapq_cgo1 101 and 117 s, doubled); unmounts 4 + the tool copy 22 +
#   the geometry 10 + settle 22 + patch 22 = 80; the phase: B to its hold 30 + A to its claim 22 + the BEFORE read
#   and B's log check 20 + A's hold 165 (B's delay 45 and its mount attempt inside it, bounded 2 x 71 by the mount's
#   own timeout less the part of the delay already spent) + A's end 22 + the kernel window 40 + the AFTER read 10 =
#   309; chk -n 22 + two mounts 2 x 2 x 71 + two unmounts 4 + captures 60 = 370.  Sum 234 + 80 + 309 + 370 = 993 s.
#   Line bound 1000 s.
set -u
LABEL=${1:?label}
HERE="$(cd "$(dirname "$0")/.." && pwd)"
cd "$HERE" || exit 2
TREE=$(basename "$PWD")
export MXFS_NODE_LIST=${MXFS_NODE_LIST:-${MXFS_POOL_NODES:-}}
A=${MXFS_NODE_LIST%%,*}
B=$(echo "$MXFS_NODE_LIST" | cut -d, -f2)
[ -n "$A" ] && [ -n "$B" ] && [ "$A" != "$B" ] || { echo "RESULT: ABORT label=$LABEL stage=nodes two pool nodes needed (got '$MXFS_NODE_LIST')"; exit 2; }
export MXFS_CONFIG=${MXFS_CONFIG:-2/net/mesh/direct}
case "$MXFS_CONFIG" in */disk/*) TRANSPORT=caw ;; *) TRANSPORT=tcp ;; esac
TOOLSET=${TOOLSET:?TOOLSET: the frozen tool set (/mxfs/evidence/tools/<label>)}
ARM=${ARM:-fix}
case "$ARM" in control|fix) ;; *) echo "RESULT: ABORT label=$LABEL stage=args ARM must be control or fix (got '$ARM')"; exit 2 ;; esac
DELAY_MS=${DELAY_MS:-45000}
HOLD=${HOLD:-$(( DELAY_MS / 1000 + 120 ))}
MNT=/mnt/shared
NT=/var/tmp/prl_tools_$LABEL
OUT=/mxfs/evidence/$(date -u +%Y%m%dT%H%M%SZ)_prledger_$LABEL
mkdir -p "$OUT"
fails=0
. "$HERE/tests/lib/rig.sh"
. "$HERE/tests/lib/lap_wait_bound.sh"
s0=$(date +%s); el() { echo $(( $(date +%s) - s0 )); }
field() { grep -aoE "(^| )$2=[^ ]*" "$1" | head -1 | cut -d= -f2; }
abort() { echo "ABORT: $2"; echo "RESULT: ABORT label=$LABEL stage=$1 evidence=$OUT"; exit 2; }
KO=/src/$TREE/mxfs.ko; KO_MD5=$(md5sum mxfs.ko | awk '{print $1}')
if [ -n "${MXFS_KO:-}" ] && [ -r "$MXFS_KO" ]; then KO=$MXFS_KO; KO_MD5=$(md5sum "$MXFS_KO" | awk '{print $1}'); fi
READER="python3 /src/$TREE/tests/lib/offline_sector_read.py"
PATCH="python3 /src/$TREE/tools/xfs_block_patch.py"
HARDRX='shutting down filesystem|Shutting down filesystem|BUG:|Oops|[Cc]orruption|Metadata CRC error|Structure needs cleaning'
PARAMS=/sys/module/mxfs/parameters
RESV_CHECK=1; [ "$ARM" = control ] && RESV_CHECK=0
echo "=== prledger_under_run_lap label=$LABEL arm=$ARM config=$MXFS_CONFIG A=$A B=$B toolset=$TOOLSET ko_md5=$KO_MD5 delay_ms=$DELAY_MS hold=$HOLD $(date -u +%FT%TZ) ==="
( cd "$TOOLSET" && md5sum chk_mxfs resize_mxfs ) > "$OUT/tools.md5" 2>&1 || abort tools "no frozen tool set at $TOOLSET"

lap_wait_bounded 102 $((102 + 240)) "$OUT/power.waits" scripts/lab_power.sh up "$A" "$B" < /dev/null > "$OUT/power.log" 2>&1 || abort power "power-up of $A,$B"
ensure_src_or_abort "$A"
ensure_src_or_abort "$B"
# the volume is formatted by the frozen set too (run.sh: MXFS_TOOLS_DIR): an offline writer is only ever run here on a
# volume its own mkfs_mxfs made
MXFS_TOOLS_DIR="$TOOLSET" MXFS_FORCE_PREP=1 ./run.sh "$MXFS_CONFIG" --pool prep_cluster < /dev/null > "$OUT/prep.log" 2>&1 || abort prep "prep_cluster failed"
lun_of() { rs 15 "$1" "awk '\$2 == \"$MNT\" && \$3 == \"mxfs\" {print \$1}' /proc/mounts | head -1" | tr -d '\r\n'; }
LA=$(lun_of "$A"); LB=$(lun_of "$B")
[ -n "$LA" ] && [ -n "$LB" ] || abort device "no mxfs mount after the prep (A '$LA', B '$LB')"
umount_both() {  # <tag>
    local n urc
    for n in "$A" "$B"; do
        value_now_into urc "$n" 110 "$OUT/umount_$1_$n.txt" '^UMOUNT_RC=[0-9]+$' "the unmount ($1) on $n" "timeout 90 umount $MNT; echo UMOUNT_RC=\$?"
        [ "${urc#UMOUNT_RC=}" = 0 ] || abort umount "the unmount ($1) on $n failed"
    done
}
umount_both prep
measure "$A" 40 "$OUT/tools_$A.txt" '^PUSHED=' "the tool set's copy onto $A" \
    "mkdir -p $NT && cp -f $TOOLSET/chk_mxfs $TOOLSET/resize_mxfs $NT/ && cd $NT && md5sum chk_mxfs resize_mxfs | sed 's/^/  /'; echo PUSHED=\$?"
diff <(awk '{print $1, $2}' "$OUT/tools.md5") <(grep -a '^  ' "$OUT/tools_$A.txt" | awk '{print $1, $2}') > /dev/null || abort tools "$A does not hold the frozen tool set ($NT)"
trap 'rs 20 "$B" "echo 0 > $PARAMS/dbg_preclaim_delay_ms; echo 1 > $PARAMS/prledger_tool_resv_check; timeout 30 umount $MNT 2>/dev/null" > /dev/null; rs 40 "$A" "timeout 30 umount $MNT 2>/dev/null" > /dev/null; true' EXIT

# resize_mxfs -n exits 1 by design on a volume with nothing to grow: its exit code is printed, not taken as the
# capture's; the geometry lines are what is read
measure "$A" 40 "$OUT/geom.txt" 'xfs_data_offset=' "the dry run's geometry on A" "timeout 30 $NT/resize_mxfs -n -v $LA 2>&1; echo GEOM_RC=\$?"
OFF=$(sed -n 's/.*xfs_data_offset=\([0-9]*\).*/\1/p' "$OUT/geom.txt" | head -1)
LBSN=$(rs 15 "$A" "blockdev --getss $LA" | tr -dc '0-9')
[ -n "$OFF" ] && [ -n "$LBSN" ] || abort geom "no xfs_data_offset or sector size from $A"
value_now_into src "$A" 130 "$OUT/settle.txt" '^SETTLE_RC=[0-9]+$' "the settling chk_mxfs -y on A" "timeout 120 $NT/chk_mxfs -y $LA > /dev/null 2>&1; echo SETTLE_RC=\$?"
case "${src#SETTLE_RC=}" in 0|1) ;; *) abort settle "the settling chk_mxfs -y on $A ended ${src#SETTLE_RC=}" ;; esac
measure "$A" 60 "$OUT/spoil.txt" '^PATCHED' "the superblock patch on A" "timeout 50 $PATCH $LA $OFF $LBSN 224 144 8 -1000 2>&1"
sb() { measure "$2" 30 "$OUT/sb_$1_$2.txt" '^SB ip=[0-9]+ ' "the superblock sector ($1) from $2" "timeout 20 $READER sb $3 $OFF $LBSN"; }
led() { measure "$A" 30 "$OUT/ledger_$1.txt" '^LEDGER off=[0-9]+ ' "the PR ledger region ($1) from A" "timeout 20 $READER ledger $LA 0 $LBSN"; }
ledl() { grep -a '^LEDGER ' "$OUT/ledger_$1.txt" | head -1; }
led start

# ---- the phase
mk="PRL-$LABEL-$$"
measure "$B" 20 "$OUT/params.txt" '^PARAMS_SET=0$' "the mount hold and the arm's switch on B" \
    "echo $DELAY_MS > $PARAMS/dbg_preclaim_delay_ms && echo $RESV_CHECK > $PARAMS/prledger_tool_resv_check; echo PARAMS_SET=\$?; echo RESV_CHECK_NOW=\$(cat $PARAMS/prledger_tool_resv_check); echo '$mk' > /dev/kmsg"
[ "$(field "$OUT/params.txt" RESV_CHECK_NOW)" = "$RESV_CHECK" ] || abort params "B's prledger_tool_resv_check reads '$(field "$OUT/params.txt" RESV_CHECK_NOW)', not $RESV_CHECK (is the pinned module the one that carries the check?)"
measure "$B" 20 "$OUT/b_launch.txt" '^LAUNCHED$' "the launch of B's mount" \
    "rm -f /var/tmp/prl_mnt_$LABEL.out; nohup bash -c 'timeout $(( DELAY_MS / 1000 + 2 * 71 )) mount -t mxfs $LB $MNT; echo MOUNT_RC=\$?' > /var/tmp/prl_mnt_$LABEL.out 2>&1 < /dev/null & echo LAUNCHED"
wait_for_into w "$B" 30 "$mk" 'P-DBG-PRECLAIM-DELAY'
[ "$w" != timeout ] || abort hold "B's mount never reached its hold before the DLM init (P-DBG-PRECLAIM-DELAY)"
measure "$A" 20 "$OUT/a_launch.txt" '^LAUNCHED$' "the launch of A's chk_mxfs -y" \
    "rm -f /var/tmp/prl_a_$LABEL.out; nohup bash -c 'MXFS_OFF_TEST_HOLD=claimed:$HOLD timeout $((HOLD + 120)) $NT/chk_mxfs -y $LA; echo CHK_RC=\$?' > /var/tmp/prl_a_$LABEL.out 2>&1 < /dev/null & echo LAUNCHED"
t=0; claimed=0
while [ "$t" -lt 22 ]; do
    c=$(rs 15 "$A" "grep -acE 'TEST HOLD at claimed for|^CHK_RC=' /var/tmp/prl_a_$LABEL.out" | tr -dc '0-9')
    [ "${c:-0}" -ge 1 ] 2>/dev/null && break
    sleep 2; t=$((t + 2))
done
measure "$A" 20 "$OUT/a_at_hold.txt" '^A_AT_HOLD$' "A's output at its hold" "cat /var/tmp/prl_a_$LABEL.out; echo A_AT_HOLD"
claimed=$(cnt "$OUT/a_at_hold.txt" 'TEST HOLD at claimed for')
a_ended_early=$(cnt "$OUT/a_at_hold.txt" '^CHK_RC=')
led before
sb before "$B" "$LB"
window_into "$OUT/kmsg_b_before.txt" "$B" 40 "$mk"
reg_before=$(cnt "$OUT/kmsg_b_before.txt" 'P-PRKEY-REGISTERED')
echo "STAGE before: a_claimed=$claimed a_ended_early=$a_ended_early b_registered_already=$reg_before ledger [$(ledl before)] sector [$(grep -a '^SB ' "$OUT/sb_before_$B.txt" | head -1)]"

# B's hold ends by itself; its mount returns (refused in both arms: the RESERVE, or the fix's check before the publish)
t=0
while [ "$t" -lt $(( DELAY_MS / 1000 + 2 * 71 )) ]; do
    c=$(rs 15 "$B" "grep -ac '^MOUNT_RC=' /var/tmp/prl_mnt_$LABEL.out" | tr -dc '0-9')
    [ "${c:-0}" -ge 1 ] 2>/dev/null && break
    sleep 2; t=$((t + 2))
done
measure "$A" 20 "$OUT/a_at_b_end.txt" '^A_AT_B_END$' "A's output when B's mount returned" "cat /var/tmp/prl_a_$LABEL.out; echo A_AT_B_END"
a_held_through=$(( $(cnt "$OUT/a_at_b_end.txt" '^CHK_RC=') == 0 ? 1 : 0 ))
led after
measure "$B" 30 "$OUT/b_mount.txt" '^MOUNT_RC=[0-9]+$' "B's mount" "cat /var/tmp/prl_mnt_$LABEL.out"
BRC=$(field "$OUT/b_mount.txt" MOUNT_RC)
window_into "$OUT/kmsg_b.txt" "$B" 40 "$mk"
b_reg=$(cnt "$OUT/kmsg_b.txt" 'P-PRKEY-REGISTERED')
# the publish, as the kernel says it: P-PRKEY-PUBLISHED, or (a reused entry of this boot's key) the entry's
# transition line 'P-PRKEY-REGISTERED idx=' (dlm/prledger.c prl_own_transition); lapq_prl1's first two control laps
# logged only the second, so a count of the first alone read 0 under a publish the platter shows
b_pub=$(grep -acE 'P-PRKEY-PUBLISHED|P-PRKEY-REGISTERED idx=' "$OUT/kmsg_b.txt")
# and on the platter: B's key (its REGISTER line) and its ledger entry before and after, idx:state:node:key:seq
BKEY=$(sed -n "s/.*P-PRKEY-REGISTERED '[^']*' key=0x\([0-9a-f]*\).*/\1/p" "$OUT/kmsg_b.txt" | head -1)
bent() { [ -n "$BKEY" ] && grep -aoE "[0-9]+:[0-9]+:[0-9]+:$BKEY:[0-9]+" "$OUT/ledger_$1.txt" | head -1; }
BENT_BEFORE=$(bent before); BENT_AFTER=$(bent after)
b_entry_changed=0; [ "${BENT_BEFORE:-none}" != "${BENT_AFTER:-none}" ] && b_entry_changed=1
b_toolresv=$(grep -ac "P-PRLEDGER-TOOL-RESV path=$TRANSPORT " "$OUT/kmsg_b.txt")
b_unread=$(cnt "$OUT/kmsg_b.txt" 'P-PRLEDGER-RESV-UNREAD')
b_unreg=$(cnt "$OUT/kmsg_b.txt" 'scsipr: unregistered key')
b_resv_ok=$(cnt "$OUT/kmsg_b.txt" 'reservation acquired on')
grep -aE 'P-PRKEY-REGISTERED|P-PRKEY-PUBLISHED|P-PRLEDGER-|reservation|unregistered key|mount: SCSI PR|ledger publish' "$OUT/kmsg_b.txt" | head -12 | sed 's/^/  B: /' | cut -c1-260
LBEF=$(field "$OUT/ledger_before.txt" sum); LAFT=$(field "$OUT/ledger_after.txt" sum)
changed=0; [ "$LBEF" != "$LAFT" ] && changed=1
echo "STAGE b-end: b_mount_rc=$BRC a_held_through=$a_held_through b_registered=$b_reg b_published=$b_pub b_tool_resv=$b_toolresv b_resv_unread=$b_unread b_unregistered=$b_unreg b_reservation_acquired=$b_resv_ok ledger_changed=$changed after [$(ledl after)]"

# A's hold ends; its repair finishes
t=0
while [ "$t" -lt $((HOLD + 22)) ]; do
    c=$(rs 15 "$A" "grep -ac '^CHK_RC=' /var/tmp/prl_a_$LABEL.out" | tr -dc '0-9')
    [ "${c:-0}" -ge 1 ] 2>/dev/null && break
    sleep 2; t=$((t + 2))
done
measure "$A" 30 "$OUT/a.txt" '^CHK_RC=[0-9]+$' "A's chk_mxfs -y" "cat /var/tmp/prl_a_$LABEL.out"
ARC=$(field "$OUT/a.txt" CHK_RC)
grep -aE 'refused|claimed|repair|CHK_RC' "$OUT/a.txt" | tail -4 | sed 's/^/  A: /' | cut -c1-260
sb end "$A" "$LA"
led end
value_now_into r "$A" 60 "$OUT/chk_n.txt" '^CHK_RC=[0-9]+$' "the cold chk_mxfs -n on A" "timeout 50 $NT/chk_mxfs -n $LA > /dev/null 2>&1; echo CHK_RC=\$?"
CN=${r#CHK_RC=}
rs 20 "$B" "echo 1 > $PARAMS/prledger_tool_resv_check" > /dev/null
nm=0
for n in "$A" "$B"; do
    l=$LA; [ "$n" = "$B" ] && l=$LB
    rsx 200 "$n" "MXFS_DEV='$l' MXFS_KO='$KO' MXFS_KO_MD5='$KO_MD5' MXFS_REPO='/src/$TREE' MXFS_RETIRE_CONTRACT='' timeout 180 bash /src/$TREE/tests/setup/prep_node.sh $TRANSPORT 2>&1 | tail -3; echo PREP_RC=\${PIPESTATUS[0]}" > "$OUT/mount_$n.txt" 2>&1
    grep -qa '^NODE_PREP_OK' "$OUT/mount_$n.txt" && nm=$((nm + 1))
done
[ "$nm" = 2 ] && umount_both after
hard=0
for n in "$A" "$B"; do
    window_into "$OUT/kmsg_end_$n.txt" "$n" 40
    c=$(grep -acE "$HARDRX" "$OUT/kmsg_end_$n.txt"); hard=$((hard + c))
    [ "$c" = 0 ] || grep -aE "$HARDRX" "$OUT/kmsg_end_$n.txt" | head -3 | sed "s/^/  $n: /" | cut -c1-240
done

common="arm=$ARM transport=$TRANSPORT a_claimed=$claimed b_registered_before_a_claimed=$reg_before a_held_through_b=$a_held_through b_mount_rc=$BRC b_registered=$b_reg b_published=$b_pub b_key=${BKEY:-none} b_entry_before=[${BENT_BEFORE:-none}] b_entry_after=[${BENT_AFTER:-none}] b_entry_changed=$b_entry_changed b_tool_resv=$b_toolresv b_resv_unread=$b_unread b_unregistered=$b_unreg b_reservation_acquired=$b_resv_ok ledger_before=$LBEF ledger_after=$LAFT ledger_changed=$changed ledger_end=[$(ledl end | cut -d' ' -f2-)] a_rc=$ARC sb_end_ip=$(field "$OUT/sb_end_$A.txt" ip) chk_n=$CN mounted=$nm/2 hard_faults=$hard wall=$(el)s evidence=$OUT"
if [ "$claimed" -lt 1 ] || [ "$a_ended_early" != 0 ] || [ "$reg_before" != 0 ] || [ "$b_reg" -lt 1 ] || [ "$a_held_through" != 1 ]; then
    why=other
    [ "$claimed" -lt 1 ] && why=a-never-stood-at-its-claim
    [ "$reg_before" != 0 ] && why=b-registered-before-a-claimed
    [ "$b_reg" -lt 1 ] && why=b-never-registered
    [ "$a_held_through" != 1 ] && why=a-ended-before-b-returned
    echo "RESULT: VACUOUS label=$LABEL why=$why $common"
    exit 3
fi
if [ "$ARM" = control ]; then
    ck "control: the ledger region changed inside the run's hold" "$changed" 1
    ck "control: B's own ledger entry changed on the platter inside the hold (key $BKEY: [${BENT_BEFORE:-none}] -> [${BENT_AFTER:-none}])" "$b_entry_changed" 1
    ck "control: B never checked the reservation before the publish" "$b_toolresv" 0
    ck "control: B's mount failed" "$( [ "$BRC" != 0 ] && echo 1 || echo 0)" 1
    echo "RESULT: $( [ $fails = 0 ] && echo PASS || echo FAIL ) label=$LABEL control exposed=$( [ $fails = 0 ] && echo 1 || echo 0 ) $common"
    exit $( [ $fails = 0 ] && echo 0 || echo 1 )
fi
ck "fix: B's mount failed" "$( [ "$BRC" != 0 ] && echo 1 || echo 0)" 1
ck "fix: B refused on the run's reservation before the publish (P-PRLEDGER-TOOL-RESV path=$TRANSPORT)" "$( [ "$b_toolresv" -ge 1 ] && echo 1 || echo 0)" 1
ck "fix: B published nothing" "$b_pub" 0
ck "fix: B let its key go" "$( [ "$b_unreg" -ge 1 ] && echo 1 || echo 0)" 1
ck "fix: the ledger region is unchanged" "$changed" 0
ck "fix: B's own ledger entry is unchanged (key $BKEY: [${BENT_BEFORE:-none}])" "$b_entry_changed" 0
ck "fix: A's chk_mxfs -y finishes the run (rc 0 or 1)" "$( { [ "$ARC" = 0 ] || [ "$ARC" = 1 ]; } && echo 1 || echo 0)" 1
ck "fix: the mark is clear after it" "$(field "$OUT/sb_end_$A.txt" ip)" 0
ck "fix: cold chk_mxfs -n" "$CN" 0
ck "fix: both nodes mount after" "$nm" 2
ck "fix: no hard fault line in either node's kernel log" "$hard" 0
echo "RESULT: $( [ $fails = 0 ] && echo PASS || echo FAIL ) label=$LABEL fix fails=$fails $common"
[ $fails = 0 ]
