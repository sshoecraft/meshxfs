#!/bin/bash
# tests/chk_takeover_down_lap.sh <label>
#
# The takeover of a STOPPED chk_mxfs run from ANOTHER host, on two nodes and a shared SCSI LUN: the run was killed
# holding its claim, so its mark, its PR key and its reservation (tools/mxfs_offline.h THE RUN'S RESERVATION) all
# stand on the LUN, and the operator on the other node states the run's host down with -D.
#
# WHY.  lapq_cto3's control laps (tests/chk_takeover_two_node_lap.sh, the owner proof off) did not take a mark over
#   from the other node: B's chk_mxfs -y -r ended rc 8 with "writing back this run's earlier writes failed: Invalid
#   exchange; stopping with the volume marked".  That text is mxfs_off_claim_settle's fsync, which mxfs_off_claim_take
#   made BEFORE the takeover's reservation: the fsync sends a cache flush, and the stopped run's reservation refuses a
#   flush from an initiator that is not registered.  -D <host> reaches the same code, so the one documented way to
#   finish a run whose host is down for good did not work from another host while the run's reservation stood.  The
#   fix settles after the takeover holds the reservation.  Control: MXFS_OFF_TAKEOVER_SETTLE_LATE=0 (the settle first).
#
# STEPS.  Power up the two pool nodes; prep with the frozen tool set; unmount both -- nothing mounts again.  The
#   frozen set is copied to each node's own disk and md5-checked.  A settling chk_mxfs -y, then the primary
#   superblock's sb_fdblocks set off by 1000 (CRC refreshed).
#   1. A: chk_mxfs -y with MXFS_OFF_TEST_HOLD=claimed:<HOLD> -- its mark set, its reservation held, nothing else
#      written.  The sector is read from B; the pid in its owner record is killed on A (SIGKILL), and A is asked
#      whether that pid still answers.
#   2. from B: the LUN's keys and reservation (the dead run's must still stand).
#   3. B: chk_mxfs -y -r, no -D (both arms): the record names another machine, so it must refuse (rc 8, 'cannot be
#      shown stopped', naming -D <A's hostname>) and write nothing.
#   4. B: chk_mxfs -y -r -D <A's hostname>.  ARM=control adds MXFS_OFF_TAKEOVER_SETTLE_LATE=0.
#   5. the sector, the keys, a cold chk_mxfs -n from each node.
# READ.
#   EXPOSED (the lap entered the path): A stood at claimed, its pid no longer answers after the kill, the sector read
#     from B is A's mark, and B read the reservation 'registrants only' after the kill.  Otherwise RESULT: VACUOUS.
#   control PASS (exposed=1): the -D takeover ends rc 8 with the settle's text, claims nothing, and the sector is
#     still A's mark byte for byte.  A control whose -D takeover succeeds is RESULT: VACUOUS
#     why=control-took-over (the settle-first order is not refused on this target).
#   fix PASS: step 3 refused as described and wrote nothing; the -D takeover claimed the volume ('claimed ... for
#     the repair'), ended 0 or 1, the sector reads unmarked, no reservation is held afterwards, and chk_mxfs -n is
#     clean from both nodes.
#   ABORT: an instrument failed (a capture, the tool copy, the kill).
# Env: TOOLSET (required), ARM=control|fix (default fix), MXFS_CONFIG (default 2/disk/caw/direct), MXFS_NODE_LIST/
#   MXFS_POOL_NODES (two nodes), HOLD (default 120: the run ends by itself if the kill never comes).
# Bound (derived): power-up, prep_cluster and a handful of probe steps measured 101 and 117 s (lapq_cgo1's two laps),
#   doubled 234; an offline writer's run under 11 s (lapq_rx6), doubled per run; an ssh read 5 s.  Unmounts 4 + two
#   tool copies 22 + geometry 5 + settle 22 + the patch 11 + A to its hold 22 + the kill 5 + B's two takeovers 44 +
#   two chk -n 44 + ten more ssh reads 50.  Sum 234 + 4 + 22 + 5 + 22 + 11 + 22 + 5 + 44 + 44 + 50 = 463 s.  Line
#   bound 463 s.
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
HOLD=${HOLD:-120}
MNT=/mnt/shared
NT=/var/tmp/ctd_tools_$LABEL            # the tool set's copy on each node's own disk
AOUT=/var/tmp/ctd_a_$LABEL.out          # the killed run's output, on A
OUT=/mxfs/evidence/$(date -u +%Y%m%dT%H%M%SZ)_chktakeoverdown_$LABEL
mkdir -p "$OUT"
fails=0
. "$HERE/tests/lib/rig.sh"
. "$HERE/tests/lib/lap_wait_bound.sh"
s0=$(date +%s); el() { echo $(( $(date +%s) - s0 )); }
field() { grep -aoE "(^| )$2=[^ ]*" "$1" | head -1 | cut -d= -f2; }
abort() { echo "ABORT: $2"; echo "RESULT: ABORT label=$LABEL stage=$1 evidence=$OUT"; exit 2; }
READER="python3 /src/$TREE/tests/lib/offline_sector_read.py"
PATCH="python3 /src/$TREE/tools/xfs_block_patch.py"
echo "=== chk_takeover_down_lap label=$LABEL arm=$ARM config=$MXFS_CONFIG A=$A B=$B toolset=$TOOLSET hold=$HOLD $(date -u +%FT%TZ) ==="
( cd "$TOOLSET" && md5sum chk_mxfs resize_mxfs ) > "$OUT/tools.md5" 2>&1 || abort tools "no frozen tool set at $TOOLSET"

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
    measure "$n" 40 "$OUT/tools_$n.txt" '^PUSHED=' "the tool set's copy onto $n" \
        "mkdir -p $NT && cp -f $TOOLSET/chk_mxfs $TOOLSET/resize_mxfs $NT/ && cd $NT && md5sum chk_mxfs resize_mxfs | sed 's/^/  /'; echo PUSHED=\$?; hostname | sed 's/^/HOSTNAME=/'"
    diff <(awk '{print $1, $2}' "$OUT/tools.md5") <(grep -a '^  ' "$OUT/tools_$n.txt" | awk '{print $1, $2}') > /dev/null || abort tools "$n does not hold the frozen tool set ($NT)"
done
AHOST=$(field "$OUT/tools_$A.txt" HOSTNAME)
[ -n "$AHOST" ] || abort tools "no hostname from $A"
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
# takeover <tag> <env or ''> <flags>: B's chk_mxfs -y -r into $OUT/b_<tag>.txt (CHK_RC and the lines graded)
takeover() {
    measure "$B" 60 "$OUT/b_$1.txt" '^CHK_RC=[0-9]+$' "B's chk_mxfs -y -r ($1)" "timeout 50 env $2 $NT/chk_mxfs -y -r $3 $LB > /var/tmp/ctd_b_$LABEL.txt 2>&1; echo CHK_RC=\$?; grep -aE 'chk_mxfs: |claimed .* for the repair|refused|cannot be shown stopped|writing back' /var/tmp/ctd_b_$LABEL.txt | head -60; rm -f /var/tmp/ctd_b_$LABEL.txt"
}

# 1. A's run, claimed, then killed
measure "$A" 30 "$OUT/a_launch.txt" '^LAUNCHED$' "the launch of A's chk_mxfs -y" \
    "rm -f $AOUT; nohup bash -c 'MXFS_OFF_TEST_HOLD=claimed:$HOLD timeout $((HOLD + 120)) $NT/chk_mxfs -y $LA; echo CHK_RC=\$?' > $AOUT 2>&1 < /dev/null & echo LAUNCHED"
t=0
while [ "$t" -lt 22 ]; do
    c=$(rs 15 "$A" "grep -acE 'TEST HOLD at claimed for|^CHK_RC=' $AOUT" | tr -dc '0-9')
    [ "${c:-0}" -ge 1 ] 2>/dev/null && break
    sleep 2; t=$((t + 2))
done
measure "$A" 20 "$OUT/a_state.txt" '^A_STATE ' "A's run state" "echo A_STATE claimed=\$(grep -ac 'TEST HOLD at claimed for' $AOUT) ended=\$(grep -ac '^CHK_RC=' $AOUT)"
sb hold "$B" "$LB"
S0=$(sbl hold "$B"); APID=$(field "$OUT/sb_hold_$B.txt" pid)
case "$APID" in ''|0|1|*[!0-9]*) abort kill "the sector at A's hold names no run to kill (pid '$APID'): $S0" ;; esac
measure "$A" 20 "$OUT/kill.txt" '^ANSWERS=[01]$' "the kill of A's run (pid $APID)" "kill -9 $APID; sleep 1; kill -0 $APID 2>/dev/null && echo ANSWERS=1 || echo ANSWERS=0"
keys dead
resv_dead=$(grep -ac 'registrants only' "$OUT/keys_dead.txt")
exposed=0
[ "$(field "$OUT/a_state.txt" claimed)" = 1 ] && [ "$(field "$OUT/a_state.txt" ended)" = 0 ] && [ "$(field "$OUT/kill.txt" ANSWERS)" = 0 ] &&
    [ "$resv_dead" -ge 1 ] && exposed=1
echo "STAGE A killed at its claim: pid=$APID answers=$(field "$OUT/kill.txt" ANSWERS) a_host=$AHOST sector from B [$S0]"
echo "  keys: $(grep -aE '^(KEYS|RESV) ' "$OUT/keys_dead.txt" | tr '\n' ' ' | cut -c1-300)"

# 3. without -D: another machine's record cannot be shown stopped
takeover nod "" ""
NRC=$(field "$OUT/b_nod.txt" CHK_RC)
nref=$(cnt "$OUT/b_nod.txt" 'cannot be shown stopped')
nnames=$(grep -acF -- "state it with -D $AHOST" "$OUT/b_nod.txt")
ntook=$(cnt "$OUT/b_nod.txt" 'claimed .* for the repair')
sb nod "$B" "$LB"
# 4. with -D <A's hostname>
cenv=""; [ "$ARM" = control ] && cenv="MXFS_OFF_TAKEOVER_SETTLE_LATE=0"
takeover down "$cenv" "-D $AHOST"
DRC=$(field "$OUT/b_down.txt" CHK_RC)
dtook=$(cnt "$OUT/b_down.txt" 'claimed .* for the repair')
dsettle=$(cnt "$OUT/b_down.txt" "writing back this run's earlier writes failed")
sb down "$B" "$LB"; sb down "$A" "$LA"
S1=$(sbl down "$B")
keys end
none_end=$(grep -ac 'NO reservation held' "$OUT/keys_end.txt")
echo "STAGE B's takeovers: no -D rc=$NRC refused_unproven=$nref names_D=$nnames took_over=$ntook | -D $AHOST ($ARM) rc=$DRC took_over=$dtook settle_failed=$dsettle sector [$S1]"
grep -av '^CHK_RC=' "$OUT/b_down.txt" | tail -3 | sed 's/^/  B: /' | cut -c1-320
echo "  keys: $(grep -aE '^(KEYS|RESV) ' "$OUT/keys_end.txt" | tr '\n' ' ' | cut -c1-300)"
# 5. a cold check from each node
for n in "$A" "$B"; do
    l=$LA; [ "$n" = "$B" ] && l=$LB
    measure "$n" 60 "$OUT/chk_n_$n.txt" '^CHK_RC=[0-9]+$' "the cold chk_mxfs -n on $n" "timeout 50 $NT/chk_mxfs -n $l > /dev/null 2>&1; echo CHK_RC=\$?"
done
NA=$(field "$OUT/chk_n_$A.txt" CHK_RC); NB=$(field "$OUT/chk_n_$B.txt" CHK_RC)

common="arm=$ARM exposed=$exposed resv_after_kill=$resv_dead no_D_rc=$NRC no_D_refused_unproven=$nref no_D_names_D=$nnames no_D_took_over=$ntook D_rc=$DRC D_took_over=$dtook D_settle_failed=$dsettle sb_at_hold=[${S0#SB }] sb_after_D=[${S1#SB }] none_reserved_end=$none_end chk_n=$NA/$NB wall=$(el)s evidence=$OUT"
if [ "$exposed" != 1 ]; then
    echo "RESULT: VACUOUS label=$LABEL why=no-dead-run-with-its-reservation-standing $common"
    exit 3
fi
if [ "$ARM" = control ]; then
    if [ "$dtook" -ge 1 ]; then
        echo "RESULT: VACUOUS label=$LABEL why=control-took-over $common"
        exit 3
    fi
    ck "control: the -D takeover ends rc 8" "$DRC" 8
    ck "control: at its settle (the write-back refused)" "$( [ "$dsettle" -ge 1 ] && echo 1 || echo 0)" 1
    ck "control: the sector is still A's mark, byte for byte" "$(field "$OUT/sb_down_$B.txt" sum)" "$(field "$OUT/sb_hold_$B.txt" sum)"
    echo "RESULT: $( [ $fails = 0 ] && echo PASS || echo FAIL ) label=$LABEL control exposed=$( [ $fails = 0 ] && echo 1 || echo 0 ) $common"
    exit $( [ $fails = 0 ] && echo 0 || echo 1 )
fi
ck "fix: without -D, B refuses (rc 8)" "$NRC" 8
ck "fix: saying the owner cannot be shown stopped" "$( [ "$nref" -ge 1 ] && echo 1 || echo 0)" 1
ck "fix: naming -D $AHOST" "$( [ "$nnames" -ge 1 ] && echo 1 || echo 0)" 1
ck "fix: and takes nothing over" "$ntook" 0
ck "fix: the sector after that refusal is the sector at the hold" "$(field "$OUT/sb_nod_$B.txt" sum)" "$(field "$OUT/sb_hold_$B.txt" sum)"
ck "fix: with -D, B claims the volume" "$( [ "$dtook" -ge 1 ] && echo 1 || echo 0)" 1
ck "fix: and ends 0 or 1" "$( { [ "$DRC" = 0 ] || [ "$DRC" = 1 ]; } && echo 1 || echo 0)" 1
ck "fix: the mark is clear after it, read from B" "$(field "$OUT/sb_down_$B.txt" ip)" 0
ck "fix: and read from A" "$(field "$OUT/sb_down_$A.txt" ip)" 0
ck "fix: no reservation is held afterwards" "$( [ "$none_end" -ge 1 ] && echo 1 || echo 0)" 1
ck "fix: cold chk_mxfs -n from A" "$NA" 0
ck "fix: cold chk_mxfs -n from B" "$NB" 0
echo "RESULT: $( [ $fails = 0 ] && echo PASS || echo FAIL ) label=$LABEL fix fails=$fails $common"
[ $fails = 0 ]
