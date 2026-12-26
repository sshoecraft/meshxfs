#!/bin/bash
# tests/offline_ptpl_lap.sh <label>
#
# D-OFFLINE-RUN-RESERVATION-DROPPED-BY-THE-TARGET-UNTIL-THE-NEXT-CHECK, the target-restart half: an offline run's
# reservation (tools/mxfs_offline.h THE RUN'S RESERVATION) survives a target restart only if the target keeps PR state
# through it (APTPL, which sd sets on every REGISTER).  A target that accepts the registration but does not persist it
# drops the run's reservation at its restart, and an unregistered writer's write lands until the run's next check.
# The module refuses to mount on such a target (dlm/scsipr.c P303-FENCECAP-NOPERSIST); mxfs_off_resv_take now refuses
# to run on one too: after its reservation is read back it asks REPORT CAPABILITIES and needs PTPL_A=1.
#
# The lab's SCST target always confirms (the run's own REGISTER sets APTPL last), so the refusal is driven by the
# test-only MXFS_OFF_TEST_PTPL_A=0, which makes the tool read the target's answer as 0.
#
# STEPS.  Power up the two pool nodes; prep with the frozen tool set (format, module, mount); unmount both -- nothing
#   mounts again.  The tool set is copied to A's own disk and md5-checked.  A settling chk_mxfs -y.  A's own read of
#   the target's capabilities (sg_persist --in -c).  Then three runs of chk_mxfs -y on A, each after the primary
#   superblock's sb_fdblocks is set off by 1000 (CRC refreshed), so each has one repair to write:
#   real    no injection: the target's own answer.
#   inject  MXFS_OFF_TEST_PTPL_A=0.
#   control MXFS_OFF_TEST_PTPL_A=0 MXFS_OFF_RESV_PTPL_REQUIRED=0.
#   After each: the superblock sector (mark and checksum) and the LUN's keys and reservation as B reads them.
#   Last, a cold chk_mxfs -n.
# READ.
#   real PASS: the target reports PTPL_A=1; A's run ends 1 (repaired), says it held the reservation, the sector is
#     unmarked and differs from the spoiled one, and no MXOR key and no reservation remain.
#   inject PASS: A's run ends neither 0 nor 1, says the target does not confirm PTPL_A, the sector is byte for byte
#     the spoiled one (unmarked, nothing repaired), and no MXOR key and no reservation remain.
#   control PASS: A's run ends 1 (repaired) with its CONTROL line, the sector unmarked and changed, no key left.
#   cold chk_mxfs -n rc 0.
#   ABORT: an instrument failed (a capture, the tool copy, the prep).
# Env: TOOLSET (required), MXFS_CONFIG (default 2/disk/caw/direct), MXFS_NODE_LIST/MXFS_POOL_NODES (two nodes).
# Bound (derived): power-up, prep_cluster and a handful of probe steps measured 101 and 117 s (lapq_cgo1's two laps),
#   doubled 234; an offline writer's run under 11 s (lapq_rx6), doubled 22 per run; an ssh read 5 s.  Unmounts 4 +
#   the tool copy 22 + geometry 5 + settle 22 + three patches 33 + the capability read 5 + three runs 66 + six sector
#   reads 30 + three key reads 15 + chk -n 22.  Sum 234 + 4 + 22 + 5 + 22 + 33 + 5 + 66 + 30 + 15 + 22 = 458 s.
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
BINS="chk_mxfs resize_mxfs mkfs_mxfs"
MNT=/mnt/shared
NT=/var/tmp/ptpl_tools_$LABEL
OUT=/mxfs/evidence/$(date -u +%Y%m%dT%H%M%SZ)_ptpl_$LABEL
mkdir -p "$OUT"
fails=0
. "$HERE/tests/lib/rig.sh"
. "$HERE/tests/lib/lap_wait_bound.sh"
s0=$(date +%s); el() { echo $(( $(date +%s) - s0 )); }
field() { grep -aoE "(^| )$2=[^ ]*" "$1" | head -1 | cut -d= -f2; }
abort() { echo "ABORT: $2"; echo "RESULT: ABORT label=$LABEL stage=$1 evidence=$OUT"; exit 2; }
READER="python3 /src/$TREE/tests/lib/offline_sector_read.py"
PATCH="python3 /src/$TREE/tools/xfs_block_patch.py"
echo "=== offline_ptpl_lap label=$LABEL config=$MXFS_CONFIG A=$A B=$B toolset=$TOOLSET $(date -u +%FT%TZ) ==="
( cd "$TOOLSET" && md5sum $BINS ) > "$OUT/tools.md5" 2>&1 || abort tools "no frozen tool set at $TOOLSET"

lap_wait_bounded 102 $((102 + 240)) "$OUT/power.waits" scripts/lab_power.sh up "$A" "$B" < /dev/null > "$OUT/power.log" 2>&1 || abort power "power-up of $A,$B"
ensure_src_or_abort "$A"
ensure_src_or_abort "$B"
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

# resize_mxfs -n exits 1 by design on a volume with nothing to grow: its exit code is printed, not returned
measure "$A" 40 "$OUT/geom.txt" 'xfs_data_offset=' "the dry run's geometry on A" "timeout 30 $NT/resize_mxfs -n -v $LA 2>&1; echo GEOM_RC=\$?"
OFF=$(sed -n 's/.*xfs_data_offset=\([0-9]*\).*/\1/p' "$OUT/geom.txt" | head -1)
LBSN=$(rs 15 "$A" "blockdev --getss $LA" | tr -dc '0-9')
[ -n "$OFF" ] && [ -n "$LBSN" ] || abort geom "no xfs_data_offset or sector size from $A"
value_now_into src "$A" 130 "$OUT/settle.txt" '^SETTLE_RC=[0-9]+$' "the settling chk_mxfs -y on A" "timeout 120 $NT/chk_mxfs -y $LA > /dev/null 2>&1; echo SETTLE_RC=\$?"
case "${src#SETTLE_RC=}" in 0|1) ;; *) abort settle "the settling chk_mxfs -y on $A ended ${src#SETTLE_RC=}" ;; esac

# the target's own answer, read by A's initiator
measure "$A" 20 "$OUT/caps.txt" '^CAPS_RC=' "the target's PR capabilities from A" "sg_persist --in -c $LA 2>&1; echo CAPS_RC=\$?"
# sg_persist 0.67 prints 'Persist Through Power Loss Active(PTPL_A): 1' (no space before the parenthesis)
PTPL_REAL=$(grep -aoE 'Persist Through Power Loss Active ?\(PTPL_A\): [01]' "$OUT/caps.txt" | grep -o '[01]$' | head -1)
[ -n "$PTPL_REAL" ] || abort caps "no PTPL_A in sg_persist --in -c's answer"

sb() { measure "$A" 30 "$OUT/sb_$1.txt" '^SB ip=[0-9]+ ' "the superblock sector ($1) from A" "timeout 20 $READER sb $LA $OFF $LBSN"; }
keys() { measure "$B" 30 "$OUT/keys_$1.txt" '^RESV ' "the LUN's keys and reservation ($1) from B" "echo KEYS \$(sg_persist --in -k $LB 2>&1 | tail -n +3 | tr '\n' ' '); echo RESV \$(sg_persist --in -r $LB 2>&1 | tail -n +3 | tr '\n' ' ')"; }

# one_run <arm> <env>: spoil, run chk_mxfs -y with env, read back
one_run() {
    local arm=$1 env=$2 r
    measure "$A" 60 "$OUT/spoil_$arm.txt" '^PATCHED' "the superblock patch ($arm) on A" "timeout 50 $PATCH $LA $OFF $LBSN 224 144 8 -1000 2>&1"
    sb "spoiled_$arm"
    value_now_into r "$A" 60 "$OUT/run_$arm.txt" '^CHK_RC=[0-9]+$' "chk_mxfs -y ($arm) on A" "env $env timeout 50 $NT/chk_mxfs -y $LA 2>&1; echo CHK_RC=\$?"
    sb "after_$arm"
    keys "$arm"
}
one_run real ""
one_run inject "MXFS_OFF_TEST_PTPL_A=0"
one_run control "MXFS_OFF_TEST_PTPL_A=0 MXFS_OFF_RESV_PTPL_REQUIRED=0"
value_now_into r "$A" 60 "$OUT/chk_n.txt" '^CHK_RC=[0-9]+$' "the cold chk_mxfs -n on A" "timeout 50 $NT/chk_mxfs -n $LA > /dev/null 2>&1; echo CHK_RC=\$?"
CN=${r#CHK_RC=}

# per arm: rc, mark, sector changed, MXOR keys and reservation left
for arm in real inject control; do
    eval "RC_$arm=\$(field \"\$OUT/run_$arm.txt\" CHK_RC)"
    eval "IP_$arm=\$(field \"\$OUT/sb_after_$arm.txt\" ip)"
    s1=$(field "$OUT/sb_spoiled_$arm.txt" sum); s2=$(field "$OUT/sb_after_$arm.txt" sum)
    eval "CHG_$arm=\$( [ -n \"$s1\" ] && [ \"$s1\" != \"$s2\" ] && echo 1 || echo 0 )"
    eval "MXOR_$arm=\$(grep -a '^KEYS ' \"\$OUT/keys_$arm.txt\" | grep -aoic '0x4d584f52')"
    eval "NORESV_$arm=\$(grep -ac 'NO reservation held' \"\$OUT/keys_$arm.txt\")"
done
held_real=$(grep -ac 'holding the LUN.s reservation' "$OUT/run_real.txt")
refused_inject=$(grep -ac 'does not confirm that it keeps persistent reservations' "$OUT/run_inject.txt")
test_inject=$(grep -ac 'TEST: the target.s PTPL_A answered as 0' "$OUT/run_inject.txt")
control_line=$(grep -ac 'CONTROL: the target.s PTPL_A is 0' "$OUT/run_control.txt")

ck "the lab target reports PTPL_A=1" "$PTPL_REAL" 1
ck "real: chk_mxfs -y ends 1 (repaired)" "$RC_real" 1
ck "real: it held the run's reservation" "$( [ "$held_real" -ge 1 ] && echo 1 || echo 0)" 1
ck "real: the sector is unmarked after it" "$IP_real" 0
ck "real: the sector was repaired (changed)" "$CHG_real" 1
ck "real: no MXOR key left" "$MXOR_real" 0
ck "real: no reservation left" "$( [ "$NORESV_real" -ge 1 ] && echo 1 || echo 0)" 1
ck "inject: the injection fired" "$( [ "$test_inject" -ge 1 ] && echo 1 || echo 0)" 1
ck "inject: chk_mxfs -y refused (neither 0 nor 1)" "$( [ "$RC_inject" != 0 ] && [ "$RC_inject" != 1 ] && [ -n "$RC_inject" ] && echo 1 || echo 0)" 1
ck "inject: it names the target's PTPL_A" "$( [ "$refused_inject" -ge 1 ] && echo 1 || echo 0)" 1
ck "inject: the sector is unmarked" "$IP_inject" 0
ck "inject: and byte for byte the spoiled one (nothing repaired)" "$CHG_inject" 0
ck "inject: no MXOR key left" "$MXOR_inject" 0
ck "inject: no reservation left" "$( [ "$NORESV_inject" -ge 1 ] && echo 1 || echo 0)" 1
ck "control: chk_mxfs -y ends 1 (repaired)" "$RC_control" 1
ck "control: its CONTROL line" "$( [ "$control_line" -ge 1 ] && echo 1 || echo 0)" 1
ck "control: the sector is unmarked and repaired" "$IP_control$CHG_control" 01
ck "control: no MXOR key left" "$MXOR_control" 0
ck "cold chk_mxfs -n" "$CN" 0
echo "RESULT: $( [ $fails = 0 ] && echo PASS || echo FAIL ) label=$LABEL fails=$fails ptpl_real=$PTPL_REAL rc=$RC_real/$RC_inject/$RC_control ip=$IP_real/$IP_inject/$IP_control changed=$CHG_real/$CHG_inject/$CHG_control mxor_left=$MXOR_real/$MXOR_inject/$MXOR_control chk_n=$CN wall=$(el)s evidence=$OUT"
[ $fails = 0 ]
