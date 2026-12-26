#!/bin/bash
# tests/resize_latewrite_lap.sh <label>
#
# D-OFFLINE-TOOL-WRITE-ON-MULTIPATH-OVERTAKEN-BY-A-LATE-REQUEUED-WRITE: a write of a block resize_mxfs wrote earlier
# in the run landing after the run's newer write of it, before 'done'.  Naturally that is an ordinary write dm-multipath
# requeued onto another path while its original was still queued at the target on the dead one; no lap here holds a
# command at the target, so the late execution is INJECTED at a named test hold: RESIZE_MXFS_TEST_LATEWRITE=0:<file>
# writes, just before the run's read-back (after its envelope write, before its commit, while the volume is marked),
# the envelope's first sector as it was before the run (old device_size and data size) back over the run's new one.
# (The primary superblock's own sector is not read back: its last write is the commit, a COMPARE AND WRITE from the
# run's mark image, which refuses if anything changed it.  lapq_lw1-lw3 injected there, with the read-back after the
# commit; the code review moved it before the commit.)
#
# ONE POOL NODE, MXFS_CONFIG (default 1/disk/caw/mpath: dm-multipath to the SCST pool target): prep, unmount, a fresh
# format on a device-mapper linear map over the first half of the multipath device, the map grown to the whole device
# (so the tool's passthrough reaches the paths: a map passes SG_IO only when it spans its device), then resize_mxfs -v
# with the injection, and by ARM:
#   fix      the read-back on (default): the run must report the LATE WRITE at offset 0, write the unit again, read
#            it back right before the commit, commit, and exit 4 (a late write found and put right); its writes must
#            have gone out as passthrough (the log's count);
#            then the envelope carries the grown size, chk_mxfs -n 0, the primary unmarked, and the volume mounts.
#   control  RESIZE_MXFS_READBACK=0: the run says done (rc 0) over the reverted envelope -- the defect: the envelope
#            reads its pre-run device size after a run that reported success.
#   coh0     the fix arm with the module loaded recheck_read_coherent=0 (the other record's control, below).
# RESULT: PASS (the arm's outcome) | FAIL | ABORT (an instrument failed).
# Bound (derived, as tests/envelope_torn_mix_lap.sh's measured walls, lapq_et3: format/resize/mount/chk each under
#   11 s): power-up 102 s (+ host lock 240) + prep 300 + format 120 + resize 2 x 11 + chk 2 x 11 + mount 180 + dm and
#   captures 60 = 806 s.  Line bound 806 s.
set -u
LABEL=${1:?label}
HERE="$(cd "$(dirname "$0")/.." && pwd)"
cd "$HERE" || exit 2
TREE=$(basename "$PWD")
ARM=${ARM:-fix}
case "$ARM" in fix|control|coh0) ;; *) echo "RESULT: ABORT label=$LABEL stage=args ARM is fix, control or coh0"; exit 2 ;; esac
# coh0 (D-RESIZE-RUN-EXCLUSION-ASSUMES-COHERENT-READS-WHERE-FUA-IS-DECLARED-OFF's control): the fix arm, with the module
# loaded recheck_read_coherent=0, so its post-claim look reads as fua_disable declares (P-MOUNT-SB-RECHECK-READ says
# '(declared)'); the fix and control arms load it at the default and the look must read 'fua'
MODARGS=""; [ "$ARM" = coh0 ] && MODARGS="recheck_read_coherent=0"
export MXFS_NODE_LIST=${MXFS_NODE_LIST:-${MXFS_POOL_NODES:-}}
A=${MXFS_NODE_LIST%%,*}
[ -n "$A" ] || { echo "RESULT: ABORT label=$LABEL stage=nodes no pool node"; exit 2; }
export MXFS_CONFIG=${MXFS_CONFIG:-1/disk/caw/mpath}
case "$MXFS_CONFIG" in */disk/*) TRANSPORT=caw ;; *) TRANSPORT=tcp ;; esac
TOOLS=${MXFS_TOOLS_DIR:?MXFS_TOOLS_DIR: the frozen tools copy}
MNT=/mnt/shared
OUT=/mxfs/evidence/$(date -u +%Y%m%dT%H%M%SZ)_latewrite_${ARM}_$LABEL
mkdir -p "$OUT"
fails=0
. "$HERE/tests/lib/rig.sh"
. "$HERE/tests/lib/lap_wait_bound.sh"
s0=$(date +%s); el() { echo $(( $(date +%s) - s0 )); }
field() { grep -aoE "(^| )$2=[^ ]*" "$1" | head -1 | cut -d= -f2; }
abort() { echo "ABORT: $2"; echo "RESULT: ABORT label=$LABEL arm=$ARM stage=$1 evidence=$OUT"; exit 2; }
KO=/src/$TREE/mxfs.ko; KO_MD5=$(md5sum mxfs.ko | awk '{print $1}')
if [ -n "${MXFS_KO:-}" ] && [ -r "$MXFS_KO" ]; then KO=$MXFS_KO; KO_MD5=$(md5sum "$MXFS_KO" | awk '{print $1}'); fi
ED="python3 /src/$TREE/tests/envelope_edit.py"
echo "=== resize_latewrite_lap label=$LABEL arm=$ARM config=$MXFS_CONFIG A=$A tools=$TOOLS ko_md5=$KO_MD5 $(date -u +%FT%TZ) ==="

lap_wait_bounded 102 $((102 + 240)) "$OUT/power.waits" scripts/lab_power.sh up "$A" < /dev/null > "$OUT/power.log" 2>&1 || abort power "power-up of $A"
ensure_src_or_abort "$A"
MXFS_FORCE_PREP=1 ./run.sh "$MXFS_CONFIG" --pool prep_cluster < /dev/null > "$OUT/prep.log" 2>&1 || abort prep "prep_cluster failed"
LUN=$(rs 15 "$A" "awk '\$2 == \"$MNT\" && \$3 == \"mxfs\" {print \$1}' /proc/mounts | head -1" | tr -d '\r\n')
[ -n "$LUN" ] || abort device "$A has no mxfs mount after the prep"
case "$LUN" in /dev/mapper/*|/dev/dm-*) ;; *) abort device "the volume on $A is $LUN, not a multipath map: not this lap's configuration" ;; esac
value_now_into urc "$A" 110 "$OUT/umount0.txt" '^UMOUNT_RC=[0-9]+$' "the unmount on $A" "timeout 90 umount $MNT; echo UMOUNT_RC=\$?"
[ "${urc#UMOUNT_RC=}" = 0 ] || abort umount "the first unmount on $A failed"
measure "$A" 60 "$OUT/dm_create.txt" '^DM_CREATE_RC=' "the half-size map on $A" \
    "timeout 30 dmsetup remove mxfslw 2>/dev/null; sz=\$(blockdev --getsz $LUN); timeout 30 dmsetup create mxfslw --table \"0 \$((sz / 2)) linear $LUN 0\"; echo DM_CREATE_RC=\$?"
[ "$(field "$OUT/dm_create.txt" DM_CREATE_RC)" = 0 ] || abort dm "dmsetup create on $A failed"
DEV=/dev/mapper/mxfslw
trap 'rs 40 "$A" "timeout 30 umount '$MNT' 2>/dev/null; timeout 30 dmsetup remove mxfslw" > /dev/null 2>&1' EXIT
rsx 150 "$A" "MXFS_DEV=$DEV MXFS_LOG_SLICES=32 MXFS_TOOLS_DIR=$TOOLS MXFS_REPO=/src/$TREE bash /src/$TREE/tests/setup/prep_fs.sh 2>&1 | tail -3" > "$OUT/format.txt" 2>&1
capture_require "$OUT/format.txt" '^(FS_PREP_OK|FS_PREP_FAIL)' "the fresh format on $A"
grep -qa '^FS_PREP_OK' "$OUT/format.txt" || abort format "the fresh format on $A failed"
measure "$A" 80 "$OUT/dm_grow.txt" '^DM_GROW_RC=' "the map's growth on $A" \
    "sz=\$(blockdev --getsz $LUN); timeout 30 dmsetup reload mxfslw --table \"0 \$sz linear $LUN 0\" && timeout 30 dmsetup resume mxfslw; echo DM_GROW_RC=\$?"
[ "$(field "$OUT/dm_grow.txt" DM_GROW_RC)" = 0 ] || abort dm "the map's growth on $A failed"
measure "$A" 30 "$OUT/env.txt" '^ENVDUMP ok' "the envelope on $A" "$ED dump $DEV /tmp/lw_env.bin"
XOFF=$(field "$OUT/env.txt" xfs_data_offset); DSZ0=$(field "$OUT/env.txt" device_size)
[ -n "$XOFF" ] && [ -n "$DSZ0" ] || abort env "no xfs_data_offset/device_size in the envelope"
echo "STAGE primary superblock at byte $XOFF; envelope device_size before the run $DSZ0"
# the late write: the envelope's first sector as it was BEFORE the run (old device_size and data size), written over
# the run's new envelope after the run wrote it and before its read-back (the read-back runs before the commit, while
# the volume is still marked; the primary superblock's own sector is the commit's COMPARE AND WRITE's to vouch for)
ENVS="RESIZE_MXFS_TEST_LATEWRITE=0:/tmp/lw_env.bin"; [ "$ARM" = control ] && ENVS="$ENVS RESIZE_MXFS_READBACK=0"
rsx 130 "$A" "timeout 120 env $ENVS $TOOLS/resize_mxfs -v $DEV > /tmp/lw_rsz.txt 2>&1; echo RESIZE_RC=\$?; grep -aE 'TEST LATEWRITE|LATE WRITE|read back|read-back|passthrough|done|refused|failed|the looks read|Updating primary' /tmp/lw_rsz.txt | head -16" > "$OUT/resize.txt" 2>&1
capture_require "$OUT/resize.txt" '^RESIZE_RC=' "the resize on $A"
cat "$OUT/resize.txt" | sed 's/^/  | /'
injected=$(grep -ac 'TEST LATEWRITE: an earlier image' "$OUT/resize.txt")
[ "$injected" = 1 ] || abort inject "the late write was not injected: $(grep -a 'LATEWRITE' "$OUT/resize.txt" | head -2 | tr '\n' ' ')"
sg=$(sed -n 's/.*writes: \([0-9]*\) passthrough.*/\1/p' "$OUT/resize.txt" | head -1)
plain=$(sed -n 's/.*passthrough, \([0-9]*\) ordinary.*/\1/p' "$OUT/resize.txt" | head -1)
rsx 30 "$A" "dd if=$DEV bs=512 skip=\$(( $XOFF / 512 )) count=1 iflag=direct status=none | od -An -tu1 -j126 -N1 | tr -d ' ' | sed 's/^/INPROGRESS=/'" > "$OUT/inprogress.txt" 2>&1
capture_require "$OUT/inprogress.txt" '^INPROGRESS=' "the primary superblock's mark byte on $A"
measure "$A" 30 "$OUT/env_after.txt" '^ENVDUMP ok' "the envelope after the run on $A" "$ED dump $DEV /tmp/lw_env_after.bin"
DSZ1=$(field "$OUT/env_after.txt" device_size)
rsx 130 "$A" "timeout 120 $TOOLS/chk_mxfs -n $DEV > /tmp/lw_chk.txt 2>&1; echo CHK_RC=\$?; tail -2 /tmp/lw_chk.txt" > "$OUT/chk.txt" 2>&1
capture_require "$OUT/chk.txt" '^CHK_RC=' "chk_mxfs on $A"
# the mount on the multipath device itself: the grown map spans it whole at offset 0 (the same bytes), and the module
# cannot resolve a linear map stacked on a multipath map to its paths for its PR ledger (lapq_lw1:
# P-MPATH-RESOLVE-REJECT, then P-PRKEY-PUBLISHED rc=-95), which no configuration ships
measure "$A" 40 "$OUT/dm_remove.txt" '^DM_REMOVE_RC=' "removing the map on $A" "timeout 30 dmsetup remove mxfslw; echo DM_REMOVE_RC=\$?"
[ "$(field "$OUT/dm_remove.txt" DM_REMOVE_RC)" = 0 ] || abort dm "removing the map on $A failed"
MK="LW-$ARM-$LABEL-$$"
rsx 200 "$A" "echo '$MK' > /dev/kmsg; MXFS_DEV='$LUN' MXFS_KO='$KO' MXFS_KO_MD5='$KO_MD5' MXFS_REPO='/src/$TREE' MXFS_RETIRE_CONTRACT='' MXFS_EXTRA_MODARGS='$MODARGS' timeout 180 bash /src/$TREE/tests/setup/prep_node.sh $TRANSPORT 2>&1; echo PREP_RC=\$?" > "$OUT/mount.txt"
capture_require "$OUT/mount.txt" '^NODE_PREP_(OK|FAIL)' "the mount on $A"
mounted=$(grep -ac '^NODE_PREP_OK' "$OUT/mount.txt")
window_into "$OUT/win.txt" "$A" 40 "$MK"
[ "$mounted" = 1 ] && rs 110 "$A" "timeout 90 umount $MNT" > /dev/null
rrc=$(field "$OUT/resize.txt" RESIZE_RC); ip=$(field "$OUT/inprogress.txt" INPROGRESS); crc=$(field "$OUT/chk.txt" CHK_RC)
echo "STAGE arm=$ARM resize_rc=$rrc late_reported=$(grep -ac 'LATE WRITE: the 512 bytes at' "$OUT/resize.txt") writes=${sg:-?}sg/${plain:-?}plain envelope_device_size=$DSZ0->$DSZ1 inprogress=$ip chk_rc=$crc mounted=$mounted"
look=$(grep -a 'the looks read with' "$OUT/resize.txt" | head -1)
krd=$(grep -aoE 'P-MOUNT-SB-RECHECK-READ read=[^ ]+ fua_disable=[0-9]+' "$OUT/win.txt" | head -1)
echo "STAGE tool: ${look:-no look line} | module: ${krd:-no recheck-read line}"
ck "$ARM: the tool says which read its looks used and this host's module declaration" "$(grep -c 'READ(16) FUA; this host.s module fua_disable=[01]' <<<"$look")" 1
# the FUA checks prove something only where the module declares no FUA: under fua_disable=0 the declared read is FUA
grep -q 'fua_disable=1' <<<"$krd" || abort declaration "the module does not declare fua_disable=1 here (${krd:-no line}): the read checks would prove nothing"
# the read-back's repair must precede the commit (the code review moved it there)
lw_line=$(grep -an 'LATE WRITE: the 512 bytes at' "$OUT/resize.txt" | head -1 | cut -d: -f1)
cm_line=$(grep -an 'Updating primary XFS superblock' "$OUT/resize.txt" | head -1 | cut -d: -f1)
if [ "$ARM" = coh0 ]; then
    ck "coh0: the module's post-claim look read as declared (recheck_read_coherent=0)" "$(grep -c 'read=[a-z]*(declared)' <<<"$krd")" 1
    ck "coh0: the run put the late write right and exited 4" "$rrc" 4
    ck "coh0: the volume mounts" "$mounted" 1
    echo "RESULT: $( [ $fails = 0 ] && echo 'PASS control' || echo FAIL ) arm=coh0 fails=$fails wall=$(el)s label=$LABEL evidence=$OUT"
    [ $fails = 0 ]; exit $?
fi
if [ "$ARM" = fix ]; then
    ck "fix: the module's post-claim look read with FUA whatever fua_disable declares" "$(grep -c 'read=fua fua_disable=' <<<"$krd")" 1
    ck "fix: the run reported the late write at the envelope (offset 0)" "$(grep -ac "LATE WRITE: the 512 bytes at 0 " "$OUT/resize.txt")" 1
    ck "fix: the run put it right, committed, and exited 4 (a late write found)" "$rrc" 4
    ck "fix: the repair came before the commit" "$( [ -n "$lw_line" ] && [ -n "$cm_line" ] && [ "$lw_line" -lt "$cm_line" ] && echo 1 || echo 0)" 1
    ck "fix: the envelope carries the grown device size" "$( [ "${DSZ1:-0}" -gt "$DSZ0" ] && echo 1 || echo 0)" 1
    ckge "fix: the run's writes went out as passthrough" "${sg:-0}" 1
    ck "fix: no ordinary write on the multipath device" "${plain:-x}" 0
    ck "fix: the primary superblock is unmarked" "$ip" 0
    ck "fix: chk_mxfs -n" "$crc" 0
    ck "fix: the volume mounts" "$mounted" 1
    echo "RESULT: $( [ $fails = 0 ] && echo 'PASS fixed' || echo FAIL ) arm=fix fails=$fails wall=$(el)s label=$LABEL evidence=$OUT"
else
    ck "control: the run said done" "$rrc" 0
    ck "control: the envelope reads its pre-run device size after a run that reported success (the defect)" "$DSZ1" "$DSZ0"
    echo "  INFO control: chk_mxfs -n rc=$crc, mounted=$mounted on the reverted envelope (recorded, not graded)"
    echo "RESULT: $( [ $fails = 0 ] && echo 'PASS reproduced' || echo 'FAIL not reproduced' ) arm=control fails=$fails wall=$(el)s label=$LABEL evidence=$OUT"
fi
[ $fails = 0 ]
