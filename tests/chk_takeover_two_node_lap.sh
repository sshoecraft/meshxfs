#!/bin/bash
# tests/chk_takeover_two_node_lap.sh <label>
#
# D-CHK-MXFS-AND-MXFS-ADMIN-R-TAKE-OVER-A-MARK-WITHOUT-PROOF-ITS-RUN-IS-OVER, on two nodes and a shared LUN with
# COMPARE AND WRITE: chk_mxfs -y -r on one node against the mark of a chk_mxfs -y that is ALIVE on the other, stalled
# inside its first write under the claim.  tests/offline_writers_check.sh shows both halves on one host (two loops
# over one image, a forged record for the foreign machine); here the foreign-machine refusal and the stall are one run.
#
# STEPS.  Power up the two pool nodes; prep (format, module, mount); unmount both -- nothing mounts again in this lap.
#   The frozen tool set (TOOLSET) is copied to each node's own disk and its md5 compared with this host's: the lap
#   runs those copies, never the tree's binaries.  A settling chk_mxfs -y on A (a fresh format's lazy counter), then
#   two defects a chk_mxfs -y writes for (DEFECT=both): the primary superblock's sb_fdblocks off by 1000 (CRC
#   refreshed; its repair rewrites the superblock sector, on SCSI by COMPARE AND WRITE from the run's own mark) and
#   AG 1's AGF CRC moved by one (its repair is a plain write of the AGF sector).
#   1. A: chk_mxfs -y with MXFS_OFF_TEST_HOLD=midwrite:<HOLD_MID>,prerelease:<HOLD_PRE> -- stalled inside its first
#      write under the claim, after that write found the mark still its own and before it writes.
#   2. the superblock sector read off the platter from A and from B (at_stall); the LUN's PR keys and reservation.
#   3. B: chk_mxfs -y -r.  ARM=control: MXFS_OFF_TAKEOVER_PROOF=0 (-r takes any chk_mxfs mark).  ARM=fix: unset.
#   4. the sector from both nodes again (after_taker).  When B took the mark over and repaired the AGF, the lap moves
#      the AGF's CRC by one AGAIN (from B): a marker on the platter laid after B's release, which only a later write
#      of that sector removes.
#   5. A's stall ends.  The sector at A's second stall (prerelease) or its exit (after_stalled_write), A's exit code
#      and last lines, the AGF, the sector at the end, the PR keys.
#   6. a cold chk_mxfs -n from each node.
# READ.
#   control EXPOSED: B took the mark over (rc 0 or 1, 'claimed ... for the repair') while A's run was alive at its
#     stall (A's output showed the stall and no exit code when B returned), and the sector after B is not A's mark any
#     more.  The line then says what A's resumed writes did on this target, each from the platter:
#       a_agf_write_late=1   the AGF reads CRC-good again after the marker: A's plain write landed after B's release
#       a_sb_write_late=1    the sector reads marked by A's pid again after B left it unmarked: A's superblock write
#                            landed (what a target without COMPARE AND WRITE shows)
#       a_sb_write_late=0 with a_rc not 1: A's superblock COMPARE AND WRITE found its mark gone and A stopped
#     RESULT: PASS means exposed=1: the takeover of a live run happened.  Which of A's writes land late is reported,
#     not required: on a COMPARE AND WRITE target the superblock's is refused by design.
#   control VACUOUS: A never reached its stall, A had already ended when B returned, or B refused for a reason other
#     than the owner proof (its text is printed).  Nothing is shown for either side.
#   fix PASS: B refused -- rc 8, 'cannot be shown stopped', naming -D <A's hostname>, no 'claimed' -- while A was
#     alive at its stall; the sector after B is byte for byte the sector at the stall, from both nodes; A then finishes
#     (rc 1), the mark ends clear, the AGF reads CRC-good, and chk_mxfs -n is clean from both nodes.
#   fix VACUOUS: A not alive at its stall when B ran.  fix FAIL: anything else, named by its check.
#   ABORT: an instrument failed (a capture, the tool copy, the AGF reader's own check of an undamaged AGF).
# Env: TOOLSET (required), ARM=control|fix (default fix), MXFS_CONFIG (default 2/disk/caw/direct),
#   MXFS_NODE_LIST/MXFS_POOL_NODES (two nodes), HOLD_MID (default 90), HOLD_PRE (default 20), DEFECT=both|sb.
# Bound (derived): power-up, prep_cluster and a handful of probe steps measured 101 and 117 s (lapq_cgo1's two laps),
#   doubled 234; an offline writer's run under 11 s and mount+unmount+chk under 2 s (lapq_rx6, tests/
#   released_inflight_lap.sh's header): unmounts 4 + the tool copy 2 x 11 + settle 22 + two patches 2 x 11 + A to its
#   stall 22 + the stall HOLD_MID 90 (B's run 22, the sector reads and the marker inside it) + prerelease 20 + A's
#   end 22 + two chk -n 2 x 22 + 14 ssh reads at 5 s = 70.  Sum 234 + 4 + 22 + 22 + 22 + 22 + 90 + 20 + 22 + 44 + 70
#   = 572 s.  Line bound 572 s.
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
DEFECT=${DEFECT:-both}
HOLD_MID=${HOLD_MID:-90}
HOLD_PRE=${HOLD_PRE:-20}
MNT=/mnt/shared
NT=/var/tmp/cto_tools_$LABEL            # the tool set's copy on each node's own disk
AOUT=/var/tmp/cto_a_$LABEL.out          # the stalled run's output, on A
OUT=/mxfs/evidence/$(date -u +%Y%m%dT%H%M%SZ)_chktakeover_$LABEL
mkdir -p "$OUT"
fails=0
. "$HERE/tests/lib/rig.sh"
. "$HERE/tests/lib/lap_wait_bound.sh"
s0=$(date +%s); el() { echo $(( $(date +%s) - s0 )); }
field() { grep -aoE "(^| )$2=[^ ]*" "$1" | head -1 | cut -d= -f2; }
abort() { echo "ABORT: $2"; echo "RESULT: ABORT label=$LABEL stage=$1 evidence=$OUT"; exit 2; }
READER="python3 /src/$TREE/tests/lib/offline_sector_read.py"
PATCH="python3 /src/$TREE/tools/xfs_block_patch.py"
echo "=== chk_takeover_two_node_lap label=$LABEL arm=$ARM config=$MXFS_CONFIG A=$A B=$B toolset=$TOOLSET defect=$DEFECT hold=$HOLD_MID/$HOLD_PRE $(date -u +%FT%TZ) ==="
( cd "$TOOLSET" && md5sum chk_mxfs resize_mxfs ) > "$OUT/tools.md5" 2>&1 || abort tools "no frozen tool set at $TOOLSET"

lap_wait_bounded 102 $((102 + 240)) "$OUT/power.waits" scripts/lab_power.sh up "$A" "$B" < /dev/null > "$OUT/power.log" 2>&1 || abort power "power-up of $A,$B"
ensure_src_or_abort "$A"
ensure_src_or_abort "$B"
# the volume is formatted and checked by the frozen set too (run.sh: MXFS_TOOLS_DIR): the tree's tools/ binaries are
# older than its sources, and an offline writer is only ever run here on a volume its own mkfs_mxfs made
MXFS_TOOLS_DIR="$TOOLSET" MXFS_FORCE_PREP=1 ./run.sh "$MXFS_CONFIG" --pool prep_cluster < /dev/null > "$OUT/prep.log" 2>&1 || abort prep "prep_cluster failed"
lun_of() { rs 15 "$1" "awk '\$2 == \"$MNT\" && \$3 == \"mxfs\" {print \$1}' /proc/mounts | head -1" | tr -d '\r\n'; }
LA=$(lun_of "$A"); LB=$(lun_of "$B")
[ -n "$LA" ] && [ -n "$LB" ] || abort device "no mxfs mount after the prep (A '$LA', B '$LB')"
IDCMD='b=$(basename $(readlink -f DEV)); cat /sys/block/$b/device/wwid 2>/dev/null || cat /sys/block/$b/dm/uuid 2>/dev/null'
measure "$A" 30 "$OUT/lun_ident_a.txt" '^IDENT_A=' "the LUN identity on A" "echo IDENT_A=\$(${IDCMD//DEV/$LA} | tr -d ' ')"
measure "$B" 30 "$OUT/lun_ident_b.txt" '^IDENT_B=' "the LUN identity on B" "echo IDENT_B=\$(${IDCMD//DEV/$LB} | tr -d ' ')"
[ -n "$(field "$OUT/lun_ident_a.txt" IDENT_A)" ] && [ "$(field "$OUT/lun_ident_a.txt" IDENT_A)" = "$(field "$OUT/lun_ident_b.txt" IDENT_B)" ] || abort device "A's $LA and B's $LB are not one LUN by wwid"
for n in "$A" "$B"; do
    value_now_into urc "$n" 110 "$OUT/umount_$n.txt" '^UMOUNT_RC=[0-9]+$' "the unmount on $n" "timeout 90 umount $MNT; echo UMOUNT_RC=\$?"
    [ "${urc#UMOUNT_RC=}" = 0 ] || abort umount "the unmount on $n failed"
    # the frozen set onto the node's own disk, and what the node then holds compared with this host's
    measure "$n" 40 "$OUT/tools_$n.txt" '^PUSHED=' "the tool set's copy onto $n" \
        "mkdir -p $NT && cp -f $TOOLSET/chk_mxfs $TOOLSET/resize_mxfs $NT/ && cd $NT && md5sum chk_mxfs resize_mxfs | sed 's/^/  /'; echo PUSHED=\$?; hostname | sed 's/^/HOSTNAME=/'"
    diff <(awk '{print $1, $2}' "$OUT/tools.md5") <(grep -a '^  ' "$OUT/tools_$n.txt" | awk '{print $1, $2}') > /dev/null || abort tools "$n does not hold the frozen tool set ($NT)"
done
AHOST=$(field "$OUT/tools_$A.txt" HOSTNAME)
[ -n "$AHOST" ] || abort tools "no hostname from $A"
trap 'rs 20 "$A" "rm -f $AOUT" > /dev/null; true' EXIT

# resize_mxfs -n exits 1 by design on a volume with nothing to grow ('not larger than the current filesystem'): its
# exit code is printed, not taken as the capture's (lapq_cto1: all six laps ABORTed here on that rc 1); the geometry
# lines are what is read, and their absence aborts below
measure "$A" 40 "$OUT/geom.txt" 'xfs_data_offset=' "the dry run's geometry on A" "timeout 30 $NT/resize_mxfs -n -v $LA 2>&1; echo GEOM_RC=\$?"
OFF=$(sed -n 's/.*xfs_data_offset=\([0-9]*\).*/\1/p' "$OUT/geom.txt" | head -1)
AGB=$(sed -n 's/.*agblocks=\([0-9]*\).*/\1/p' "$OUT/geom.txt" | head -1)
LBSN=$(rs 15 "$A" "blockdev --getss $LA" | tr -dc '0-9')
[ -n "$OFF" ] && [ -n "$AGB" ] && [ -n "$LBSN" ] || abort geom "no xfs_data_offset, agblocks or sector size from $A"
AGFOFF=$(( OFF + AGB * 4096 + LBSN ))
value_now_into src "$A" 130 "$OUT/settle.txt" '^SETTLE_RC=[0-9]+$' "the settling chk_mxfs -y on A" "timeout 120 $NT/chk_mxfs -y $LA > /dev/null 2>&1; echo SETTLE_RC=\$?"
case "${src#SETTLE_RC=}" in 0|1) ;; *) abort settle "the settling chk_mxfs -y on $A ended ${src#SETTLE_RC=}" ;; esac

# sb <tag> <node> <lun>: the primary superblock sector off the platter into $OUT/sb_<tag>_<node>.txt (one SB line)
sb() { measure "$2" 30 "$OUT/sb_$1_$2.txt" '^SB ip=[0-9]+ ' "the superblock sector ($1) from $2" "timeout 20 $READER sb $3 $OFF $LBSN"; }
sbl() { grep -a '^SB ' "$OUT/sb_$1_$2.txt" | head -1; }
agf() { measure "$2" 30 "$OUT/agf_$1.txt" '^AGF magic=' "AG 1's AGF ($1) from $2" "timeout 20 $READER agf $3 $AGFOFF $LBSN"; }
# keys <tag>: the LUN's PR keys and reservation as B reads them (printed, never graded)
keys() { rs 30 "$B" "sg_persist --in -k $LB 2>&1 | tail -n +3 | tr '\n' ' '; echo; sg_persist --in -r $LB 2>&1 | tail -n +3 | tr '\n' ' '; echo" > "$OUT/keys_$1.txt" 2>&1; }

# the AGF reader checks itself on an undamaged AGF before anything is read from it
agf clean "$A" "$LA"
# MXFS's AGF magic is 'MAGF' (xfs/libxfs/xfs_format.h MXFS_AGF_MAGIC), not XFS's 'XAGF': lapq_cto2's six laps ABORTed
# here on a reader that had read the right sector ("AGF magic=MAGF crc_ok=1")
[ "$(field "$OUT/agf_clean.txt" magic)" = MAGF ] && [ "$(field "$OUT/agf_clean.txt" crc_ok)" = 1 ] || abort instrument "the AGF reader does not find AG 1's AGF CRC-good on a clean volume: $(head -1 "$OUT/agf_clean.txt")"
measure "$A" 60 "$OUT/spoil_sb.txt" '^PATCHED' "the superblock patch on A" "timeout 50 $PATCH $LA $OFF $LBSN 224 144 8 -1000 2>&1"
if [ "$DEFECT" = both ]; then
    measure "$A" 60 "$OUT/spoil_agf.txt" '^PATCHED' "the AGF patch on A" "timeout 50 $PATCH $LA $AGFOFF $LBSN -1 216 4 +1 2>&1"
    agf spoiled "$A" "$LA"
    [ "$(field "$OUT/agf_spoiled.txt" crc_ok)" = 0 ] || abort instrument "the AGF reads CRC-good after its CRC was moved"
fi
echo "STAGE spoiled ($DEFECT) off=$OFF agf_at=$AGFOFF lbs=$LBSN a_host=$AHOST"

# 1. A, stalled inside its first write under the claim
measure "$A" 30 "$OUT/a_launch.txt" '^LAUNCHED$' "the launch of A's chk_mxfs -y" \
    "rm -f $AOUT; nohup bash -c 'MXFS_OFF_TEST_HOLD=midwrite:$HOLD_MID,prerelease:$HOLD_PRE timeout $((HOLD_MID + HOLD_PRE + 120)) $NT/chk_mxfs -y $LA; echo CHK_RC=\$?' > $AOUT 2>&1 < /dev/null & echo LAUNCHED"
t=0; held=0
while [ "$t" -lt 22 ]; do
    c=$(rs 15 "$A" "grep -ac 'TEST HOLD at midwrite for' $AOUT" | tr -dc '0-9')
    [ "${c:-0}" -ge 1 ] 2>/dev/null && { held=1; break; }
    sleep 2; t=$((t + 2))
done
astate() { measure "$A" 20 "$OUT/a_state_$1.txt" '^A_STATE ' "A's run state ($1)" "echo A_STATE mid=\$(grep -ac 'TEST HOLD at midwrite for' $AOUT) pre=\$(grep -ac 'TEST HOLD at prerelease for' $AOUT) ended=\$(grep -ac '^CHK_RC=' $AOUT)"; }
astate stall
sb stall "$A" "$LA"; sb stall "$B" "$LB"
keys stall
S0A=$(sbl stall "$A"); S0B=$(sbl stall "$B")
APID=$(field "$OUT/sb_stall_$B.txt" pid)
echo "STAGE A at its stall: held=$held sector from A [$S0A] from B [$S0B] keys: $(tr '\n' ' ' < "$OUT/keys_stall.txt" | cut -c1-200)"

# 3. B's takeover
penv=""; [ "$ARM" = control ] && penv="MXFS_OFF_TAKEOVER_PROOF=0"
measure "$B" 60 "$OUT/b_takeover.txt" '^CHK_RC=[0-9]+$' "B's chk_mxfs -y -r" "timeout 50 env $penv $NT/chk_mxfs -y -r $LB > /var/tmp/cto_b_$LABEL.txt 2>&1; echo CHK_RC=\$?; grep -aE 'chk_mxfs: |claimed .* for the repair|refused|cannot be shown stopped|RUNNING on this host' /var/tmp/cto_b_$LABEL.txt | head -60; rm -f /var/tmp/cto_b_$LABEL.txt"
BRC=$(field "$OUT/b_takeover.txt" CHK_RC)
btook=$(cnt "$OUT/b_takeover.txt" 'claimed .* for the repair')
brefused=$(cnt "$OUT/b_takeover.txt" 'cannot be shown stopped')
bnamesd=$(grep -acF -- "state it with -D $AHOST" "$OUT/b_takeover.txt")
astate after_b
sb taker "$A" "$LA"; sb taker "$B" "$LB"
keys taker
S1A=$(sbl taker "$A"); S1B=$(sbl taker "$B")
alive=0
[ "$(field "$OUT/a_state_stall.txt" mid)" = 1 ] && [ "$(field "$OUT/a_state_after_b.txt" mid)" = 1 ] && [ "$(field "$OUT/a_state_after_b.txt" pre)" = 0 ] && [ "$(field "$OUT/a_state_after_b.txt" ended)" = 0 ] && alive=1
echo "STAGE B's chk_mxfs -y -r ($ARM): rc=$BRC took_over=$btook refused_unproven=$brefused names_D=$bnamesd a_alive_at_stall=$alive sector from A [$S1A] from B [$S1B]"
# 4. the marker: only when B took over and its repair left the AGF CRC-good
marker=0
if [ "$DEFECT" = both ] && [ "$btook" -ge 1 ]; then
    agf taker "$B" "$LB"
    if [ "$(field "$OUT/agf_taker.txt" crc_ok)" = 1 ]; then
        measure "$B" 60 "$OUT/marker.txt" '^PATCHED' "the AGF marker from B" "timeout 50 $PATCH $LB $AGFOFF $LBSN -1 216 4 +1 2>&1"
        agf marker "$B" "$LB"
        [ "$(field "$OUT/agf_marker.txt" crc_ok)" = 0 ] && marker=1
    fi
    astate marker
    [ "$(field "$OUT/a_state_marker.txt" pre)" = 0 ] && [ "$(field "$OUT/a_state_marker.txt" ended)" = 0 ] || marker=late
fi

# 5. A's stall ends: its second stall (prerelease) or its exit
t=0
while [ "$t" -lt $((HOLD_MID + 22)) ]; do
    c=$(rs 15 "$A" "grep -acE 'TEST HOLD at prerelease for|^CHK_RC=' $AOUT" | tr -dc '0-9')
    [ "${c:-0}" -ge 1 ] 2>/dev/null && break
    sleep 2; t=$((t + 2))
done
sb resumed "$A" "$LA"; sb resumed "$B" "$LB"
S2B=$(sbl resumed "$B")
t=0
while [ "$t" -lt $((HOLD_PRE + 22)) ]; do
    c=$(rs 15 "$A" "grep -ac '^CHK_RC=' $AOUT" | tr -dc '0-9')
    [ "${c:-0}" -ge 1 ] 2>/dev/null && break
    sleep 2; t=$((t + 2))
done
measure "$A" 30 "$OUT/a_run.txt" '^CHK_RC=[0-9]+$' "A's chk_mxfs -y (its output)" "cat $AOUT"
ARC=$(field "$OUT/a_run.txt" CHK_RC)
sb end "$A" "$LA"; sb end "$B" "$LB"
keys end
S3A=$(sbl end "$A"); S3B=$(sbl end "$B")
agfend=-
if [ "$DEFECT" = both ]; then agf end "$B" "$LB"; agfend=$(field "$OUT/agf_end.txt" crc_ok); fi
# A's writes after the taker, from the platter
sblate=0
case "$S1B" in "SB ip=0 "*) case "$S2B" in "SB ip="[1-9]*" pid=$APID "*) sblate=1 ;; esac ;; esac
agflate=-
[ "$marker" = 1 ] && agflate=$agfend
echo "STAGE A resumed: rc=$ARC sector after its write [$S2B] at the end from A [$S3A] from B [$S3B] agf_marker=$marker agf_crc_ok_end=$agfend"
grep -av '^CHK_RC=' "$OUT/a_run.txt" | tail -4 | sed 's/^/  A: /' | cut -c1-300

# 6. a cold check from each node
for n in "$A" "$B"; do
    l=$LA; [ "$n" = "$B" ] && l=$LB
    measure "$n" 60 "$OUT/chk_n_$n.txt" '^CHK_RC=[0-9]+$' "the cold chk_mxfs -n on $n" "timeout 50 $NT/chk_mxfs -n $l > /var/tmp/cto_n_$LABEL.txt 2>&1; echo CHK_RC=\$?; grep -a 'ERROR' /var/tmp/cto_n_$LABEL.txt | head -3; rm -f /var/tmp/cto_n_$LABEL.txt"
done
NA=$(field "$OUT/chk_n_$A.txt" CHK_RC); NB=$(field "$OUT/chk_n_$B.txt" CHK_RC)

common="arm=$ARM a_alive_at_stall=$alive b_rc=$BRC b_took_over=$btook b_refused_unproven=$brefused b_names_D=$bnamesd a_rc=$ARC sb_at_stall=[${S0B#SB }] sb_after_taker=[${S1B#SB }] sb_after_stalled_write=[${S2B#SB }] sb_end=[${S3B#SB }] a_sb_write_late=$sblate agf_marker=$marker a_agf_write_late=$agflate chk_n=$NA/$NB wall=$(el)s evidence=$OUT"
if [ "$held" != 1 ] || [ "$alive" != 1 ]; then
    echo "RESULT: VACUOUS label=$LABEL why=a-not-alive-at-its-stall-when-b-ran $common"
    exit 3
fi
case "${S0B#SB }" in "ip=0 "*) echo "RESULT: VACUOUS label=$LABEL why=a-held-no-mark-at-its-stall $common"; exit 3 ;; esac
if [ "$ARM" = control ]; then
    if [ "$btook" -lt 1 ]; then
        echo "  B's refusal: $(grep -a 'chk_mxfs:' "$OUT/b_takeover.txt" | tail -2 | tr '\n' ' ' | cut -c1-300)"
        echo "RESULT: VACUOUS label=$LABEL why=b-did-not-take-over-with-the-proof-off $common"
        exit 3
    fi
    ck "control: B's -r took the live run's mark over (rc 0 or 1)" "$( { [ "$BRC" = 0 ] || [ "$BRC" = 1 ]; } && echo 1 || echo 0)" 1
    ck "control: the sector after B is no longer A's mark" "$( case "${S1B#SB }" in "ip=0 "*) echo 1 ;; *"pid=$APID "*) echo 0 ;; *) echo 1 ;; esac )" 1
    echo "RESULT: $( [ $fails = 0 ] && echo PASS || echo FAIL ) label=$LABEL control exposed=$( [ $fails = 0 ] && echo 1 || echo 0 ) $common"
    exit $( [ $fails = 0 ] && echo 0 || echo 1 )
fi
ck "fix: B's -r refused (rc 8)" "$BRC" 8
ck "fix: it says the owner cannot be shown stopped" "$( [ "$brefused" -ge 1 ] && echo 1 || echo 0)" 1
ck "fix: it names -D $AHOST" "$( [ "$bnamesd" -ge 1 ] && echo 1 || echo 0)" 1
ck "fix: B took nothing over" "$btook" 0
ck "fix: the sector after B is the sector at the stall, read from A" "$(field "$OUT/sb_taker_$A.txt" sum)" "$(field "$OUT/sb_stall_$A.txt" sum)"
ck "fix: and read from B" "$(field "$OUT/sb_taker_$B.txt" sum)" "$(field "$OUT/sb_stall_$B.txt" sum)"
ck "fix: A finishes its repair (rc 1)" "$ARC" 1
ck "fix: the mark is clear at the end, read from A" "$(field "$OUT/sb_end_$A.txt" ip)" 0
ck "fix: and read from B" "$(field "$OUT/sb_end_$B.txt" ip)" 0
[ "$DEFECT" = both ] && ck "fix: AG 1's AGF reads CRC-good at the end" "$agfend" 1
ck "fix: cold chk_mxfs -n from A" "$NA" 0
ck "fix: cold chk_mxfs -n from B" "$NB" 0
[ $fails = 0 ] || echo "  B said: $(grep -av '^CHK_RC=' "$OUT/b_takeover.txt" | tail -3 | tr '\n' ' ' | cut -c1-400)"
echo "RESULT: $( [ $fails = 0 ] && echo PASS || echo FAIL ) label=$LABEL fix fails=$fails $common"
[ $fails = 0 ]
