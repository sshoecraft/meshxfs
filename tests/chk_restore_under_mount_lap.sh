#!/bin/bash
# tests/chk_restore_under_mount_lap.sh <label>
#
# D-CHK-POST-LOOK-RESTORE-REFUSED-LEAVES-OWN-MARK-A-EXITS-0, on two nodes and a shared SCSI LUN: a node mounts while
# the other node's chk_mxfs -a stands between its mark and its second look.  The lap does two things.
#
#   MEASURE.  How long a mount that meets an offline run's mark stays registered on the LUN: from its PR registration
#     to its unregistration, read from the mounting node's own kernel log (one clock).  chk_mxfs's restore of the
#     superblock (the COMPARE AND WRITE from its mark back to what it read) is refused for exactly that long, and a
#     bounded retry of the restore has to be derived from this number; none exists in the tree.  The lines:
#       'P-PRKEY-REGISTERED'                 the mount's key registered and verified by READ KEYS (dlm/scsipr.c)
#       'reservation acquired on'            its RESERVE (dlm/scsipr.c)
#       'P-MOUNT-OFFLINE-TOOL-MARK'          its post-claim recheck saw the mark: the mount is refused (pal/linux/xfs_super.c)
#       'scsipr: unregistered key'           its unwind let the key go (dlm/scsipr.c)
#     m_reg_to_unreg_ms is the window; the other two differences say where in it the time goes.
#   STRAND.  The same choreography with the mount held after its slot claim and before its recheck
#     (dbg_prerecheck_delay_ms), so that chk_mxfs's second look and its restore fall inside the mount's reservation:
#     the look refuses (contention), the restore answers 'the mark could NOT be cleared', and the run's own mark stays.
#     ARM=control (CHK_MXFS_OWN_MARK_EXIT=0): chk_mxfs -a exits 0, 'another offline writer holds ... nothing repaired
#     here' -- blaming another writer for its own mark.  ARM=fix: it exits 4, says the mark is this run's OWN and
#     names chk_mxfs -y -r, which then finishes the run.  The restore is tried again every 250 ms while it meets a
#     reservation conflict, for MXFS_OFF_RESTORE_RETRY_MS (default 2500, twice the longest register-to-unregister
#     window this lap's MEASURE phase found in lapq_cpl1): B's second hold (60 s) outlasts that, so in the fix arm the
#     mark still stays ('the reservation still stands') and the exit above is what is graded.  The control also sets
#     MXFS_OFF_RESTORE_RETRY_MS=0 (one try, as before the retry existed).
#   RETRY (ARM=retry).  The strand phase with MXFS_OFF_RESTORE_RETRY_MS=PREREC_MS+30000: the restore keeps meeting B's
#     reservation until B's recheck sees the mark and B unwinds, then succeeds -- 'the reservation was gone', the mark
#     cleared, nothing repaired, the volume left as it was before the run.
#
# STEPS.  Power up the two pool nodes; prep (format, module, mount); unmount both.  The frozen tool set (TOOLSET) is
#   copied to A's own disk and its md5 compared with this host's.  A settling chk_mxfs -y, then the primary
#   superblock's sb_fdblocks set off by 1000 (CRC refreshed): a repair chk_mxfs -a claims the volume for.  Each phase:
#   B's mount is started with dbg_preclaim_delay_ms (held between its superblock read, which sees no mark, and its
#   DLM init); once B's kernel log shows the hold, A runs chk_mxfs -a with MXFS_OFF_TEST_HOLD=marked:<s> (its mark by
#   COMPARE AND WRITE lands while no key is registered; it then stands before its own reservation and second look);
#   B's hold ends, it registers, reserves, claims a slot and reads the superblock again.
#     MEASURE: A's hold outlasts B's whole attempt (HOLD_M).  STRAND: B is held again before its recheck (PREREC_MS)
#     and A's hold (HOLD_S) ends inside that.
#   Then: the sector from both nodes, chk_mxfs -y -r on A (the way on), a cold chk_mxfs -n from A, both nodes mount
#   and unmount, the kernel logs.
# READ.
#   EXPOSED (the strand phase entered the path): A's output carries 'the mark could NOT be cleared' and the sector
#     afterwards is still marked by A's run.  Otherwise RESULT: VACUOUS, with what the restore said instead (the mark
#     cleared: B was not registered at that moment; the look did not refuse: B had not claimed yet).
#   control PASS (exposed=1): chk_mxfs -a exit 0 and 'nothing repaired here' with its own mark left.
#   fix PASS: exit 4, "this run's OWN mark", 'run chk_mxfs -y -r on this host', no 'nothing repaired here'; then, in
#     both arms, chk_mxfs -y -r on A ends with the mark clear, chk_mxfs -n is clean and both nodes mount.
#   The MEASURE fields are printed in every RESULT line, both arms; a phase whose four kernel lines cannot all be
#   found is an ABORT (the instrument), never a number.
# Env: TOOLSET (required), ARM=control|fix (default fix), MXFS_CONFIG (default 2/disk/caw/direct), MXFS_NODE_LIST/
#   MXFS_POOL_NODES (two nodes), MXFS_KO, DELAY_MS (45000), PREREC_MS (60000), HOLD_M (130), HOLD_S (unset: placed
#   from the measure phase's numbers so that A's hold ends in the middle of B's reserved span).
# Bound (derived): power-up, prep_cluster and a handful of probe steps measured 101 and 117 s (lapq_cgo1), doubled
#   234; an offline writer's run under 11 s, mount+unmount+chk under 2 s, a CAW mount 71 s (survivor scan 62.5 s)
#   (lapq_rx6 and tests/released_inflight_lap.sh's header, which holds a mount the same way with the same 45 s and
#   130 s).  Unmounts 4 + the tool copy 22 + settle 22 + patch 22; MEASURE: B to its hold 30 + A to its mark 22 +
#   A's hold 130 (B's delay 45 and its mount attempt 71 inside it) + A's end 22 + the kernel window 40 = 244; between:
#   chk -n 22 + a second patch 22; STRAND: B to its hold 30 + A to its mark 22 + A's hold (45 + (71 + 60) / 2 - 10,
#   with the header's 71 s for the mount's refusal) 101 + A's end 22 + the rest of B's attempt (45 + 71 + 60 - 22 -
#   101 - 22) 31 + the kernel window 40 + two sector reads 10 = 256; the way on 22 + chk -n 22 + two mounts
#   2 x 2 x 71 + two unmounts 4 + captures 60.  Sum 234 + 70 + 244 + 44 + 256 + 44 + 284 + 4 + 60 = 1240 s.  Line
#   bound 1240 s.  The fix arm adds its 2.5 s retry bound; the retry arm's run ends at B's unwind, already counted.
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
TOOLSET=${TOOLSET:?TOOLSET: the frozen tool set (/mxfs/evidence/tools/<label>)}
ARM=${ARM:-fix}
case "$ARM" in control|fix|retry) ;; *) echo "RESULT: ABORT label=$LABEL stage=args ARM must be control, fix or retry (got '$ARM')"; exit 2 ;; esac
DELAY_MS=${DELAY_MS:-45000}
PREREC_MS=${PREREC_MS:-60000}
# the strand phase's restore retry bound for A's chk_mxfs, per arm (tools/mxfs_offline.h THE RESTORE'S RETRY)
case "$ARM" in control) RETRY_MS=0 ;; fix) RETRY_MS=2500 ;; retry) RETRY_MS=$((PREREC_MS + 30000)) ;; esac
RETRY_S=$(( (RETRY_MS + 999) / 1000 ))
HOLD_M=${HOLD_M:-130}
HOLD_S=${HOLD_S:-}       # empty: placed from the measure phase's own numbers, below
MNT=/mnt/shared
NT=/var/tmp/cpl_tools_$LABEL
OUT=/mxfs/evidence/$(date -u +%Y%m%dT%H%M%SZ)_chkrestore_$LABEL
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
echo "=== chk_restore_under_mount_lap label=$LABEL arm=$ARM config=$MXFS_CONFIG A=$A B=$B toolset=$TOOLSET ko_md5=$KO_MD5 delay_ms=$DELAY_MS prerecheck_ms=$PREREC_MS hold=$HOLD_M/$HOLD_S $(date -u +%FT%TZ) ==="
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
trap 'rs 20 "$B" "echo 0 > $PARAMS/dbg_preclaim_delay_ms; echo 0 > $PARAMS/dbg_prerecheck_delay_ms; timeout 30 umount $MNT 2>/dev/null" > /dev/null; rs 40 "$A" "timeout 30 umount $MNT 2>/dev/null" > /dev/null; true' EXIT

# resize_mxfs -n exits 1 by design on a volume with nothing to grow: its exit code is printed, not taken as the
# capture's (lapq_cto1's six laps ABORTed on that rc 1 in the sibling lap); the geometry lines are what is read
measure "$A" 40 "$OUT/geom.txt" 'xfs_data_offset=' "the dry run's geometry on A" "timeout 30 $NT/resize_mxfs -n -v $LA 2>&1; echo GEOM_RC=\$?"
OFF=$(sed -n 's/.*xfs_data_offset=\([0-9]*\).*/\1/p' "$OUT/geom.txt" | head -1)
LBSN=$(rs 15 "$A" "blockdev --getss $LA" | tr -dc '0-9')
[ -n "$OFF" ] && [ -n "$LBSN" ] || abort geom "no xfs_data_offset or sector size from $A"
value_now_into src "$A" 130 "$OUT/settle.txt" '^SETTLE_RC=[0-9]+$' "the settling chk_mxfs -y on A" "timeout 120 $NT/chk_mxfs -y $LA > /dev/null 2>&1; echo SETTLE_RC=\$?"
case "${src#SETTLE_RC=}" in 0|1) ;; *) abort settle "the settling chk_mxfs -y on $A ended ${src#SETTLE_RC=}" ;; esac
spoil() { measure "$A" 60 "$OUT/spoil_$1.txt" '^PATCHED' "the superblock patch ($1) on A" "timeout 50 $PATCH $LA $OFF $LBSN 224 144 8 -1000 2>&1"; }
sb() { measure "$2" 30 "$OUT/sb_$1_$2.txt" '^SB ip=[0-9]+ ' "the superblock sector ($1) from $2" "timeout 20 $READER sb $3 $OFF $LBSN"; }
sbl() { grep -a '^SB ' "$OUT/sb_$1_$2.txt" | head -1; }
# stamp <window file> <pattern>: the kernel's own time stamp (seconds) of the first line carrying <pattern>
stamp() { sed -n "s/^\[ *\([0-9][0-9]*\.[0-9]*\)\].*$2.*/\1/p" "$1" | head -1; }
msdiff() { awk -v a="$1" -v b="$2" 'BEGIN { if (a == "" || b == "") print ""; else printf "%d\n", (b - a) * 1000 + 0.5 }'; }
spoil first

# phase <tag> <A's hold at marked, s> <B's hold before its recheck, ms> [env for A's chk_mxfs ...]
# leaves $OUT/a_<tag>.txt (A's output and CHK_RC), $OUT/b_mount_<tag>.txt (MOUNT_RC), $OUT/kmsg_<tag>.txt (B's kernel
# log from this phase's mark) and the P_* variables
phase() {
    local tag=$1 hold=$2 prerec=$3 mk t c w; shift 3
    mk="CPL-$LABEL-$tag-$$"
    measure "$B" 20 "$OUT/params_$tag.txt" '^PARAMS_SET=0$' "the mount holds on B ($tag)" \
        "echo $DELAY_MS > $PARAMS/dbg_preclaim_delay_ms && echo $prerec > $PARAMS/dbg_prerecheck_delay_ms; echo PARAMS_SET=\$?; echo '$mk' > /dev/kmsg"
    measure "$B" 20 "$OUT/b_launch_$tag.txt" '^LAUNCHED$' "the launch of B's mount ($tag)" \
        "rm -f /var/tmp/cpl_mnt_$LABEL.out; nohup bash -c 'timeout $(( (DELAY_MS + prerec) / 1000 + 2 * 71 )) mount -t mxfs $LB $MNT; echo MOUNT_RC=\$?' > /var/tmp/cpl_mnt_$LABEL.out 2>&1 < /dev/null & echo LAUNCHED"
    wait_for_into w "$B" 30 "$mk" 'P-DBG-PRECLAIM-DELAY'
    [ "$w" != timeout ] || abort "hold_$tag" "B's mount never reached its hold before the DLM init (P-DBG-PRECLAIM-DELAY)"
    measure "$A" 20 "$OUT/a_launch_$tag.txt" '^LAUNCHED$' "the launch of A's chk_mxfs -a ($tag)" \
        "rm -f /var/tmp/cpl_a_$LABEL.out; nohup bash -c 'env $* MXFS_OFF_TEST_HOLD=marked:$hold timeout $((hold + 120 + RETRY_S)) $NT/chk_mxfs -a $LA; echo CHK_RC=\$?' > /var/tmp/cpl_a_$LABEL.out 2>&1 < /dev/null & echo LAUNCHED"
    t=0; P_MARKED=0
    while [ "$t" -lt 22 ]; do
        c=$(rs 15 "$A" "grep -acE 'TEST HOLD at marked for|^CHK_RC=' /var/tmp/cpl_a_$LABEL.out" | tr -dc '0-9')
        [ "${c:-0}" -ge 1 ] 2>/dev/null && break
        sleep 2; t=$((t + 2))
    done
    sb "mark_$tag" "$B" "$LB"
    t=0
    while [ "$t" -lt $((hold + 22 + RETRY_S)) ]; do
        c=$(rs 15 "$A" "grep -ac '^CHK_RC=' /var/tmp/cpl_a_$LABEL.out" | tr -dc '0-9')
        [ "${c:-0}" -ge 1 ] 2>/dev/null && break
        sleep 2; t=$((t + 2))
    done
    measure "$A" 30 "$OUT/a_$tag.txt" '^CHK_RC=[0-9]+$' "A's chk_mxfs -a ($tag)" "cat /var/tmp/cpl_a_$LABEL.out"
    P_MARKED=$(cnt "$OUT/a_$tag.txt" 'TEST HOLD at marked for')
    t=0
    while [ "$t" -lt $(( (DELAY_MS + prerec) / 1000 + 2 * 71 )) ]; do
        c=$(rs 15 "$B" "grep -ac '^MOUNT_RC=' /var/tmp/cpl_mnt_$LABEL.out" | tr -dc '0-9')
        [ "${c:-0}" -ge 1 ] 2>/dev/null && break
        sleep 2; t=$((t + 2))
    done
    measure "$B" 30 "$OUT/b_mount_$tag.txt" '^MOUNT_RC=[0-9]+$' "B's mount ($tag)" "cat /var/tmp/cpl_mnt_$LABEL.out"
    window_into "$OUT/kmsg_$tag.txt" "$B" 40 "$mk"
    P_REG=$(stamp "$OUT/kmsg_$tag.txt" 'P-PRKEY-REGISTERED')
    P_RESV=$(stamp "$OUT/kmsg_$tag.txt" 'reservation acquired on')
    P_REF=$(stamp "$OUT/kmsg_$tag.txt" 'P-MOUNT-OFFLINE-TOOL-MARK')
    P_UNREG=$(stamp "$OUT/kmsg_$tag.txt" 'scsipr: unregistered key')
    P_ARC=$(field "$OUT/a_$tag.txt" CHK_RC)
    P_BRC=$(field "$OUT/b_mount_$tag.txt" MOUNT_RC)
    P_RESTORE=other
    grep -qa 'the mark is cleared, nothing else was written' "$OUT/a_$tag.txt" && P_RESTORE=cleared
    grep -qa 'the mark could NOT be cleared' "$OUT/a_$tag.txt" && P_RESTORE=refused
    grep -qa 'the mark stays' "$OUT/a_$tag.txt" && P_RESTORE=stays
    grep -qa 'the superblock was rewritten since the mark' "$OUT/a_$tag.txt" && P_RESTORE=rewritten
    echo "STAGE $tag: a_marked=$P_MARKED a_rc=$P_ARC restore=$P_RESTORE b_mount_rc=$P_BRC kernel stamps reg=${P_REG:--} resv=${P_RESV:--} refusal=${P_REF:--} unreg=${P_UNREG:--} sector while marked [$(sbl "mark_$tag" "$B")]"
    grep -aE 'refused|OWN mark|nothing repaired here' "$OUT/a_$tag.txt" | tail -3 | sed 's/^/  A: /' | cut -c1-320
}

# ---- MEASURE: B's whole attempt inside A's hold
phase m "$HOLD_M" 0
[ "$P_MARKED" -ge 1 ] || abort measure "A's chk_mxfs -a never stood at its mark in the measure phase: $(tail -2 "$OUT/a_m.txt" | tr '\n' ' ' | cut -c1-240)"
[ -n "$P_REG" ] && [ -n "$P_RESV" ] && [ -n "$P_REF" ] && [ -n "$P_UNREG" ] || abort measure "B's kernel log lacks one of the four lines the window is read from (reg='$P_REG' resv='$P_RESV' refusal='$P_REF' unreg='$P_UNREG'): read $OUT/kmsg_m.txt"
M_WIN=$(msdiff "$P_REG" "$P_UNREG"); M_RESV=$(msdiff "$P_REG" "$P_RESV"); M_REF=$(msdiff "$P_REG" "$P_REF")
M_ARC=$P_ARC; M_RESTORE=$P_RESTORE; M_BRC=$P_BRC
echo "STAGE measured: m_reg_to_unreg_ms=$M_WIN m_reg_to_resv_ms=$M_RESV m_reg_to_refusal_ms=$M_REF"
# between the phases: the volume unmarked and still carrying the defect
sb between "$A" "$LA"
if [ "$(field "$OUT/sb_between_$A.txt" ip)" != 0 ]; then
    # A's hold ended inside B's window after all (the window is longer than HOLD_M allows for): the mark is A's own,
    # stranded; finish it and say so
    value_now_into r "$A" 60 "$OUT/between_yr.txt" '^CHK_RC=[0-9]+$' "chk_mxfs -y -r between the phases" "timeout 50 $NT/chk_mxfs -y -r $LA > /dev/null 2>&1; echo CHK_RC=\$?"
    echo "STAGE between: the measure phase left A's mark (restore=$M_RESTORE); chk_mxfs -y -r ${r}"
fi
value_now_into r "$A" 60 "$OUT/between_n.txt" '^CHK_RC=[0-9]+$' "chk_mxfs -n between the phases" "timeout 50 $NT/chk_mxfs -n $LA > /dev/null 2>&1; echo CHK_RC=\$?"
[ "${r#CHK_RC=}" != 0 ] || spoil second

# ---- STRAND: A's second look and restore inside B's reservation.  B holds its reservation from its RESERVE to its
# unwind, which the second hold moves PREREC_MS past the natural refusal: A's hold is placed to end in the middle of
# that span, counted from B's first hold (A marks about 10 s after it: the ssh launch and the check before the mark)
if [ -z "$HOLD_S" ]; then HOLD_S=$(( (DELAY_MS + (M_RESV + M_REF + PREREC_MS) / 2) / 1000 - 10 )); fi
echo "STAGE strand: A's hold at its mark is $HOLD_S s (B's delay $DELAY_MS ms, measured reg->resv $M_RESV ms, reg->refusal $M_REF ms, second hold $PREREC_MS ms)"
senv="MXFS_OFF_RESTORE_RETRY_MS=$RETRY_MS"; [ "$ARM" = control ] && senv="$senv CHK_MXFS_OWN_MARK_EXIT=0"
phase s "$HOLD_S" "$PREREC_MS" $senv
retried=$(cnt "$OUT/a_s.txt" "the restore met a node's reservation")
retry_gone=$(cnt "$OUT/a_s.txt" 'the reservation was gone')
retry_stands=$(cnt "$OUT/a_s.txt" 'the reservation still stands')
grep -a "the restore met a node's reservation" "$OUT/a_s.txt" | head -2 | sed 's/^/  A: /' | cut -c1-320
S_WIN=$(msdiff "$P_REG" "$P_UNREG")
sb after "$A" "$LA"; sb after "$B" "$LB"
SAB=$(sbl after "$B")
APID=$(field "$OUT/sb_mark_s_$B.txt" pid)
own=$(grep -ac "this run's OWN mark" "$OUT/a_s.txt")
namesyr=$(cnt "$OUT/a_s.txt" 'run chk_mxfs -y -r on this host')
another=$(cnt "$OUT/a_s.txt" 'nothing repaired here')
brefmark=$(cnt "$OUT/kmsg_s.txt" 'P-MOUNT-OFFLINE-TOOL-MARK')
stranded=0
case "${SAB#SB }" in "ip="[1-9]*" pid=$APID "*) [ "$APID" != 0 ] && stranded=1 ;; esac

# the way on, in both arms
value_now_into r "$A" 60 "$OUT/yr.txt" '^CHK_RC=[0-9]+$' "chk_mxfs -y -r on A" "timeout 50 $NT/chk_mxfs -y -r $LA > /var/tmp/cpl_yr_$LABEL.txt 2>&1; echo CHK_RC=\$?"
YR=${r#CHK_RC=}
sb end "$A" "$LA"
value_now_into r "$A" 60 "$OUT/chk_n.txt" '^CHK_RC=[0-9]+$' "the cold chk_mxfs -n on A" "timeout 50 $NT/chk_mxfs -n $LA > /dev/null 2>&1; echo CHK_RC=\$?"
CN=${r#CHK_RC=}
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

common="arm=$ARM m_reg_to_unreg_ms=$M_WIN m_reg_to_resv_ms=$M_RESV m_reg_to_refusal_ms=$M_REF m_a_rc=$M_ARC m_restore=$M_RESTORE m_b_mount_rc=$M_BRC s_reg_to_unreg_ms=${S_WIN:--} a_rc=$P_ARC restore=$P_RESTORE says_own_mark=$own names_y_r=$namesyr says_another_holds=$another sb_after=[${SAB#SB }] own_mark_stranded=$stranded retry_ms=$RETRY_MS restore_retried=$retried retry_gone=$retry_gone retry_stands=$retry_stands b_mount_rc=$P_BRC b_refused_on_the_mark=$brefmark y_r_rc=$YR sb_end_ip=$(field "$OUT/sb_end_$A.txt" ip) chk_n=$CN mounted=$nm/2 hard_faults=$hard wall=$(el)s evidence=$OUT"
if [ "$ARM" = retry ]; then
    if [ "$P_MARKED" -lt 1 ] || [ "$retried" -lt 1 ]; then
        echo "RESULT: VACUOUS label=$LABEL why=the-restore-never-met-the-mounts-reservation ($P_RESTORE) $common"
        exit 3
    fi
    ck "retry: the restore kept trying until the reservation was gone" "$( [ "$retry_gone" -ge 1 ] && echo 1 || echo 0)" 1
    ck "retry: the restore cleared the mark" "$P_RESTORE" cleared
    ck "retry: no stranded mark after the run" "$stranded" 0
    ck "retry: the sector after the run is unmarked" "$(field "$OUT/sb_after_$A.txt" ip)" 0
    ck "retry: B's mount was refused on the mark" "$( [ "$brefmark" -ge 1 ] && [ "$P_BRC" != 0 ] && echo 1 || echo 0)" 1
    ck "retry: the mark is clear at the end" "$(field "$OUT/sb_end_$A.txt" ip)" 0
    ck "retry: cold chk_mxfs -n" "$CN" 0
    ck "retry: both nodes mount after" "$nm" 2
    ck "retry: no hard fault line in either node's kernel log" "$hard" 0
    echo "RESULT: $( [ $fails = 0 ] && echo PASS || echo FAIL ) label=$LABEL retry fails=$fails $common"
    [ $fails = 0 ]; exit
fi
if [ "$P_MARKED" -lt 1 ] || [ "$P_RESTORE" != refused ] || [ "$stranded" != 1 ]; then
    echo "RESULT: VACUOUS label=$LABEL why=the-restore-was-not-refused-under-the-mount ($P_RESTORE) $common"
    exit 3
fi
if [ "$ARM" = control ]; then
    ck "control: chk_mxfs -a exits 0 over its own stranded mark" "$P_ARC" 0
    ck "control: and says another offline writer holds the volume" "$( [ "$another" -ge 1 ] && echo 1 || echo 0)" 1
    echo "RESULT: $( [ $fails = 0 ] && echo PASS || echo FAIL ) label=$LABEL control exposed=$( [ $fails = 0 ] && echo 1 || echo 0 ) $common"
    exit $( [ $fails = 0 ] && echo 0 || echo 1 )
fi
ck "fix: chk_mxfs -a exits 4" "$P_ARC" 4
ck "fix: it says the mark is this run's OWN" "$( [ "$own" -ge 1 ] && echo 1 || echo 0)" 1
ck "fix: it names chk_mxfs -y -r on this host" "$( [ "$namesyr" -ge 1 ] && echo 1 || echo 0)" 1
ck "fix: it does not blame another offline writer" "$another" 0
ck "fix: the restore was tried again for its bound and the reservation still stood" "$( [ "$retry_stands" -ge 1 ] && echo 1 || echo 0)" 1
ck "fix: B's mount was refused on the mark" "$( [ "$brefmark" -ge 1 ] && [ "$P_BRC" != 0 ] && echo 1 || echo 0)" 1
ck "fix: chk_mxfs -y -r on A finishes the run (rc 0 or 1)" "$( { [ "$YR" = 0 ] || [ "$YR" = 1 ]; } && echo 1 || echo 0)" 1
ck "fix: the mark is clear after it" "$(field "$OUT/sb_end_$A.txt" ip)" 0
ck "fix: cold chk_mxfs -n" "$CN" 0
ck "fix: both nodes mount after" "$nm" 2
ck "fix: no hard fault line in either node's kernel log" "$hard" 0
echo "RESULT: $( [ $fails = 0 ] && echo PASS || echo FAIL ) label=$LABEL fix fails=$fails $common"
[ $fails = 0 ]
