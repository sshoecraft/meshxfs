#!/bin/bash
# tests/chk_resv_cleared_lap.sh <label>
#
# D-OFFLINE-RUN-RESERVATION-DROPPED-BY-THE-TARGET-UNTIL-THE-NEXT-CHECK, the tool half for chk_mxfs / mxfs_admin (the
# shared claim, tools/mxfs_offline.h mxfs_off_claim_release), on two nodes and a shared SCSI LUN: an offline run's
# reservation removed by a PR CLEAR from another initiator AFTER the run's last write and before its release.  Each of
# the run's writes found the reservation held before it wrote; nothing asked afterwards, so the release cleared the
# mark over a run that had excluded nobody since.  The fix asks once more before the key is let go and keeps the mark.
#
# STEPS.  Power up the two pool nodes; prep with the frozen tool set (format, module, mount); unmount both -- nothing
#   mounts again.  The frozen set (TOOLSET) is copied to A's own disk and md5-checked.  A settling chk_mxfs -y, then
#   the primary superblock's sb_fdblocks set off by 1000 (CRC refreshed).
#   1. A: chk_mxfs -y with MXFS_OFF_TEST_HOLD=prerelease:<HOLD> -- its repair written, its reservation and mark held.
#      ARM=control adds MXFS_OFF_RELEASE_RESV_CHECK=0 (the release as before).
#   2. from B: the LUN's keys and reservation (before); then the PR CLEAR tests/setup/prep_fs.sh issues before a
#      format (REGISTER AND IGNORE under 0x5eed, then CLEAR); the keys and reservation again (after).
#   3. A's hold ends.  Its exit code and last lines, the superblock sector off the platter.
#   4. chk_mxfs -y -r on A (the way on), the sector, a cold chk_mxfs -n.
# READ.
#   EXPOSED (the lap entered the path): A stood at prerelease before and after the CLEAR (its output shows the hold
#     and no exit code), the reservation read 'registrants only' before it and 'NO reservation held' after it.
#     Otherwise RESULT: VACUOUS with the field that failed.
#   control PASS (exposed=1): A exits 1 (repaired) and the sector reads UNMARKED: the run ended as a clean repair
#     although its reservation was gone before its end.  A control in which A kept its mark for another reason is
#     RESULT: VACUOUS why=control-kept-the-mark, with A's last lines.
#   fix PASS: A exits 4, says its reservation is gone and that the volume stays marked; the sector is still A's mark;
#     chk_mxfs -y -r on A then ends 0 or 1 with the mark clear, and chk_mxfs -n is clean.
#   ABORT: an instrument failed (a capture, the tool copy).
# TOOL=mkfs: the same lap with mkfs_mxfs's own release (tools/mkfs_mxfs.c mkfs_release_mark), which asks the
#   reservation once more the same way since 2026-11-28.  Step 1 is 'mkfs_mxfs -f' held at prerelease (the format
#   written, its new primary superblock marked under its key); the way on is a second 'mkfs_mxfs -f' (the remedy
#   mkfs names).  control PASS: mkfs exits 0 and the sector reads unmarked; fix PASS: mkfs exits 1, says its
#   reservation is gone and that the volume stays marked, the sector is still its mark, the second format ends 0
#   with the mark clear, chk_mxfs -n clean.
# Env: TOOLSET (required), ARM=control|fix (default fix), TOOL=chk|mkfs (default chk), MXFS_CONFIG (default
#   2/disk/caw/direct), MXFS_NODE_LIST/MXFS_POOL_NODES (two nodes), HOLD (default 40).
# TOOL=mkfs bound: as below with a format in place of the repair at both runs (the prep's own mkfs, inside the
#   measured 101-117 s, doubled: 22 s each, the same as the repair's), so the same 471 s.
# Bound (derived): power-up, prep_cluster and a handful of probe steps measured 101 and 117 s (lapq_cgo1's two laps),
#   doubled 234; an offline writer's run under 11 s (lapq_rx6), doubled per run; an ssh read 5 s.  Unmounts 4 + the
#   tool copy 22 + geometry 5 + settle 22 + the patch 11 + A to its hold 22 + the hold 40 (inside it: two state reads,
#   a sector read, two key reads and the CLEAR, 6 x 5 = 30) + A's end 22 + chk -y -r 22 + chk -n 22 + nine more ssh
#   reads 45.  Sum 234 + 4 + 22 + 5 + 22 + 11 + 22 + 40 + 22 + 22 + 22 + 45 = 471 s.  Line bound 471 s.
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
TOOLSET=${TOOLSET:?TOOLSET: the frozen tool set (/mxfs/evidence/tools/<label>)}
ARM=${ARM:-fix}
case "$ARM" in control|fix) ;; *) echo "RESULT: ABORT label=$LABEL stage=args ARM must be control or fix (got '$ARM')"; exit 2 ;; esac
TOOL=${TOOL:-chk}
case "$TOOL" in
    chk)  BINS="chk_mxfs resize_mxfs"; RC_CONTROL=1; RC_FIX=4 ;;
    mkfs) BINS="chk_mxfs resize_mxfs mkfs_mxfs"; RC_CONTROL=0; RC_FIX=1 ;;
    *) echo "RESULT: ABORT label=$LABEL stage=args TOOL must be chk or mkfs (got '$TOOL')"; exit 2 ;;
esac
HOLD=${HOLD:-40}
MNT=/mnt/shared
NT=/var/tmp/crc_tools_$LABEL            # the tool set's copy on A's own disk
AOUT=/var/tmp/crc_a_$LABEL.out          # the held run's output, on A
OUT=/mxfs/evidence/$(date -u +%Y%m%dT%H%M%SZ)_chkresvcleared_$LABEL
mkdir -p "$OUT"
fails=0
. "$HERE/tests/lib/rig.sh"
. "$HERE/tests/lib/lap_wait_bound.sh"
s0=$(date +%s); el() { echo $(( $(date +%s) - s0 )); }
field() { grep -aoE "(^| )$2=[^ ]*" "$1" | head -1 | cut -d= -f2; }
abort() { echo "ABORT: $2"; echo "RESULT: ABORT label=$LABEL stage=$1 evidence=$OUT"; exit 2; }
READER="python3 /src/$TREE/tests/lib/offline_sector_read.py"
PATCH="python3 /src/$TREE/tools/xfs_block_patch.py"
echo "=== chk_resv_cleared_lap label=$LABEL arm=$ARM tool=$TOOL config=$MXFS_CONFIG A=$A B=$B toolset=$TOOLSET hold=$HOLD $(date -u +%FT%TZ) ==="
( cd "$TOOLSET" && md5sum $BINS ) > "$OUT/tools.md5" 2>&1 || abort tools "no frozen tool set at $TOOLSET"

lap_wait_bounded 102 $((102 + 240)) "$OUT/power.waits" scripts/lab_power.sh up "$A" "$B" < /dev/null > "$OUT/power.log" 2>&1 || abort power "power-up of $A,$B"
ensure_src_or_abort "$A"
ensure_src_or_abort "$B"
# formatted and checked by the frozen set too: an offline writer is only ever run here on a volume its own mkfs made
MXFS_TOOLS_DIR="$TOOLSET" MXFS_FORCE_PREP=1 ./run.sh "$MXFS_CONFIG" --pool prep_cluster < /dev/null > "$OUT/prep.log" 2>&1 || abort prep "prep_cluster failed"
lun_of() { rs 15 "$1" "awk '\$2 == \"$MNT\" && \$3 == \"mxfs\" {print \$1}' /proc/mounts | head -1" | tr -d '\r\n'; }
LA=$(lun_of "$A"); LB=$(lun_of "$B")
[ -n "$LA" ] && [ -n "$LB" ] || abort device "no mxfs mount after the prep (A '$LA', B '$LB')"
for n in "$A" "$B"; do
    value_now_into urc "$n" 110 "$OUT/umount_$n.txt" '^UMOUNT_RC=[0-9]+$' "the unmount on $n" "timeout 90 umount $MNT; echo UMOUNT_RC=\$?"
    [ "${urc#UMOUNT_RC=}" = 0 ] || abort umount "the unmount on $n failed"
done
measure "$A" 40 "$OUT/tools_$A.txt" '^PUSHED=' "the tool set's copy onto $A" \
    "mkdir -p $NT && cd $TOOLSET && cp -f $BINS $NT/ && cd $NT && md5sum $BINS | sed 's/^/  /'; echo PUSHED=\$?"
diff <(awk '{print $1, $2}' "$OUT/tools.md5") <(grep -a '^  ' "$OUT/tools_$A.txt" | awk '{print $1, $2}') > /dev/null || abort tools "$A does not hold the frozen tool set ($NT)"
trap 'rs 20 "$A" "rm -f $AOUT" > /dev/null; true' EXIT

# resize_mxfs -n exits 1 by design on a volume with nothing to grow: its exit code is printed, not returned
measure "$A" 40 "$OUT/geom.txt" 'xfs_data_offset=' "the dry run's geometry on A" "timeout 30 $NT/resize_mxfs -n -v $LA 2>&1; echo GEOM_RC=\$?"
OFF=$(sed -n 's/.*xfs_data_offset=\([0-9]*\).*/\1/p' "$OUT/geom.txt" | head -1)
LBSN=$(rs 15 "$A" "blockdev --getss $LA" | tr -dc '0-9')
[ -n "$OFF" ] && [ -n "$LBSN" ] || abort geom "no xfs_data_offset or sector size from $A"
value_now_into src "$A" 130 "$OUT/settle.txt" '^SETTLE_RC=[0-9]+$' "the settling chk_mxfs -y on A" "timeout 120 $NT/chk_mxfs -y $LA > /dev/null 2>&1; echo SETTLE_RC=\$?"
case "${src#SETTLE_RC=}" in 0|1) ;; *) abort settle "the settling chk_mxfs -y on $A ended ${src#SETTLE_RC=}" ;; esac
measure "$A" 60 "$OUT/spoil_sb.txt" '^PATCHED' "the superblock patch on A" "timeout 50 $PATCH $LA $OFF $LBSN 224 144 8 -1000 2>&1"

sb() { measure "$2" 30 "$OUT/sb_$1_$2.txt" '^SB ip=[0-9]+ ' "the superblock sector ($1) from $2" "timeout 20 $READER sb $3 $OFF $LBSN"; }
sbl() { grep -a '^SB ' "$OUT/sb_$1_$2.txt" | head -1; }
# keys <tag>: the LUN's registered keys and its reservation as B reads them, each on one line
keys() { measure "$B" 30 "$OUT/keys_$1.txt" '^RESV ' "the LUN's keys and reservation ($1) from B" "echo KEYS \$(sg_persist --in -k $LB 2>&1 | tail -n +3 | tr '\n' ' '); echo RESV \$(sg_persist --in -r $LB 2>&1 | tail -n +3 | tr '\n' ' ')"; }
astate() { measure "$A" 20 "$OUT/a_state_$1.txt" '^A_STATE ' "A's run state ($1)" "echo A_STATE pre=\$(grep -ac 'TEST HOLD at prerelease for' $AOUT) over=\$(grep -ac 'TEST HOLD at prerelease over' $AOUT) ended=\$(grep -ac '^CHK_RC=' $AOUT)"; }

# 1. A, held after its writes with its reservation and its mark
cenv=""; [ "$ARM" = control ] && cenv="MXFS_OFF_RELEASE_RESV_CHECK=0"
RUN="$NT/chk_mxfs -y $LA"; [ "$TOOL" = mkfs ] && RUN="$NT/mkfs_mxfs -f $LA"
measure "$A" 30 "$OUT/a_launch.txt" '^LAUNCHED$' "the launch of A's $TOOL run" \
    "rm -f $AOUT; nohup bash -c 'env $cenv MXFS_OFF_TEST_HOLD=prerelease:$HOLD timeout $((HOLD + 120)) $RUN; echo CHK_RC=\$?' > $AOUT 2>&1 < /dev/null & echo LAUNCHED"
t=0
while [ "$t" -lt 22 ]; do
    c=$(rs 15 "$A" "grep -acE 'TEST HOLD at prerelease for|^CHK_RC=' $AOUT" | tr -dc '0-9')
    [ "${c:-0}" -ge 1 ] 2>/dev/null && break
    sleep 2; t=$((t + 2))
done
astate hold
sb hold "$A" "$LA"
S0=$(sbl hold "$A"); APID=$(field "$OUT/sb_hold_$A.txt" pid)
keys before
# 2. the PR CLEAR, from the other initiator
measure "$B" 30 "$OUT/clear.txt" '^CLEAR_RC=[0-9]+$' "the PR CLEAR from B" "sg_persist --out --register-ignore --param-sark=0x5eed $LB > /dev/null 2>&1; echo REG_RC=\$?; sg_persist --out --clear --param-rk=0x5eed $LB > /dev/null 2>&1; echo CLEAR_RC=\$?"
keys after
astate cleared
resv_before=$(grep -ac 'registrants only' "$OUT/keys_before.txt")
none_before=$(grep -ac 'NO reservation held' "$OUT/keys_before.txt")
none_after=$(grep -ac 'NO reservation held' "$OUT/keys_after.txt")
exposed=0
[ "$(field "$OUT/a_state_hold.txt" pre)" = 1 ] && [ "$(field "$OUT/a_state_hold.txt" ended)" = 0 ] &&
    [ "$(field "$OUT/a_state_cleared.txt" over)" = 0 ] && [ "$(field "$OUT/a_state_cleared.txt" ended)" = 0 ] &&
    [ "$resv_before" -ge 1 ] && [ "$none_before" = 0 ] && [ "$none_after" -ge 1 ] && [ "$(field "$OUT/clear.txt" CLEAR_RC)" = 0 ] && exposed=1
echo "STAGE cleared: a_state_hold=[$(grep -a '^A_STATE' "$OUT/a_state_hold.txt" | cut -c9-)] a_state_after_clear=[$(grep -a '^A_STATE' "$OUT/a_state_cleared.txt" | cut -c9-)] sector [$S0]"
echo "  before: $(grep -aE '^(KEYS|RESV) ' "$OUT/keys_before.txt" | tr '\n' ' ' | cut -c1-300)"
echo "  after:  $(grep -aE '^(KEYS|RESV) ' "$OUT/keys_after.txt" | tr '\n' ' ' | cut -c1-300)"

# 3. A's hold ends
t=0
while [ "$t" -lt $((HOLD + 22)) ]; do
    c=$(rs 15 "$A" "grep -ac '^CHK_RC=' $AOUT" | tr -dc '0-9')
    [ "${c:-0}" -ge 1 ] 2>/dev/null && break
    sleep 2; t=$((t + 2))
done
measure "$A" 30 "$OUT/a_run.txt" '^CHK_RC=[0-9]+$' "A's chk_mxfs -y (its output)" "cat $AOUT"
ARC=$(field "$OUT/a_run.txt" CHK_RC)
sb end "$A" "$LA"; sb end "$B" "$LB"
S1=$(sbl end "$B")
gone=$(grep -acE "this run's reservation is (gone|unreadable|held by another key now)" "$OUT/a_run.txt")
stays=$(grep -ac 'did not last to its end' "$OUT/a_run.txt")
kept=0
case "${S1#SB }" in "ip="[1-9]*" pid=$APID "*) [ "${APID:-0}" != 0 ] && kept=1 ;; esac
echo "STAGE A ended: rc=$ARC says_resv_gone=$gone says_stays_marked=$stays sector [$S1] mark_kept=$kept"
grep -av '^CHK_RC=' "$OUT/a_run.txt" | tail -4 | sed 's/^/  A: /' | cut -c1-320

# 4. the way on, and a cold check
WAYON="$NT/chk_mxfs -y -r $LA"; [ "$TOOL" = mkfs ] && WAYON="$NT/mkfs_mxfs -f $LA"
value_now_into r "$A" 60 "$OUT/yr.txt" '^CHK_RC=[0-9]+$' "the way on ($WAYON) on A" "timeout 50 $WAYON > /var/tmp/crc_yr_$LABEL.txt 2>&1; echo CHK_RC=\$?; rm -f /var/tmp/crc_yr_$LABEL.txt"
YR=${r#CHK_RC=}
sb yr "$A" "$LA"
value_now_into r "$A" 60 "$OUT/chk_n.txt" '^CHK_RC=[0-9]+$' "the cold chk_mxfs -n on A" "timeout 50 $NT/chk_mxfs -n $LA > /dev/null 2>&1; echo CHK_RC=\$?"
CN=${r#CHK_RC=}

common="arm=$ARM tool=$TOOL exposed=$exposed resv_before=$resv_before none_after=$none_after clear_rc=$(field "$OUT/clear.txt" CLEAR_RC) a_rc=$ARC a_says_resv_gone=$gone a_says_stays_marked=$stays sb_at_hold=[${S0#SB }] sb_end=[${S1#SB }] mark_kept=$kept y_r_rc=$YR sb_after_y_r_ip=$(field "$OUT/sb_yr_$A.txt" ip) chk_n=$CN wall=$(el)s evidence=$OUT"
if [ "$exposed" != 1 ]; then
    echo "RESULT: VACUOUS label=$LABEL why=the-reservation-was-not-removed-under-a-held-run $common"
    exit 3
fi
case "${S0#SB }" in "ip=0 "*) echo "RESULT: VACUOUS label=$LABEL why=a-held-no-mark-at-its-hold $common"; exit 3 ;; esac
if [ "$ARM" = control ]; then
    if [ "$kept" = 1 ]; then
        echo "RESULT: VACUOUS label=$LABEL why=control-kept-the-mark $common"
        exit 3
    fi
    ck "control: A exits $RC_CONTROL (a $TOOL run that ended as finished)" "$ARC" "$RC_CONTROL"
    ck "control: the sector reads unmarked after it" "$(field "$OUT/sb_end_$B.txt" ip)" 0
    echo "RESULT: $( [ $fails = 0 ] && echo PASS || echo FAIL ) label=$LABEL control exposed=$( [ $fails = 0 ] && echo 1 || echo 0 ) $common"
    exit $( [ $fails = 0 ] && echo 0 || echo 1 )
fi
ck "fix: A exits $RC_FIX" "$ARC" "$RC_FIX"
ck "fix: it says its reservation is gone" "$( [ "$gone" -ge 1 ] && echo 1 || echo 0)" 1
ck "fix: it says the volume stays marked" "$( [ "$stays" -ge 1 ] && echo 1 || echo 0)" 1
ck "fix: the sector is still A's mark, read from B" "$kept" 1
ck "fix: and byte for byte the sector at the hold, read from A" "$(field "$OUT/sb_end_$A.txt" sum)" "$(field "$OUT/sb_hold_$A.txt" sum)"
if [ "$TOOL" = mkfs ]; then
    ck "fix: mkfs_mxfs -f again on A ends 0" "$YR" 0
else
    ck "fix: chk_mxfs -y -r on A finishes the run (rc 0 or 1)" "$( { [ "$YR" = 0 ] || [ "$YR" = 1 ]; } && echo 1 || echo 0)" 1
fi
ck "fix: the mark is clear after it" "$(field "$OUT/sb_yr_$A.txt" ip)" 0
ck "fix: cold chk_mxfs -n" "$CN" 0
echo "RESULT: $( [ $fails = 0 ] && echo PASS || echo FAIL ) label=$LABEL fix fails=$fails $common"
[ $fails = 0 ]
