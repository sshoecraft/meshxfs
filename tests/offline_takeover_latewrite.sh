#!/bin/bash
# tests/offline_takeover_latewrite.sh <label>
#
# A stopped offline run's write, still queued inside the target, and the takeover of that run ON THE SAME HOST
# (D-RESIZE-STOPPED-RUN-QUEUED-WRITE-NOT-ABORTED, D-CHK-ADMIN-MPATH-WRITE-LATE-REQUEUE).
#
# WHY.  chk_mxfs -y, mxfs_admin, resize_mxfs and mkfs_mxfs -f write the volume under their own run key, and a run
#   that stops (its host crashed) can leave one write accepted by the target and not yet executed.  The next run's
#   takeover (-r on the same host after its reboot) used to re-key this host's nexuses from the stopped run's key to
#   its own and preempt nothing, so nothing retired that write: it could execute after the takeover had claimed the
#   volume and written it.  The fix (tools/mxfs_offline.h mxfs_off_takeover_retire) preempts with abort every run
#   key from a different nexus of this host before the takeover writes, and refuses, writing nothing, on a target
#   that does not state on every path (page 0xC9, PA_NEXUS) that a PREEMPT AND ABORT retires every command of the
#   nexus it preempts.  MXFS_OFF_TAKEOVER_PREEMPT=0 is the control: the re-key, as before.
#   The lab SCST cannot show the control's late write: its session reinstatement holds a reinstated session's new
#   commands until the old session's are done (iscsi-scst nthread.c sess_reinst_finished).  LIO does not when the
#   old session has already failed (drivers/target/iscsi/iscsi_target_login.c
#   iscsi_check_for_session_reinstatement: a FAILED or retain-expired session is not waited for), so the control runs
#   on the LIO bench VM, and LIO states no page 0xC9, so there the fix must refuse.
#
# THE RIG.  Two pool nodes (MXFS_POOL_NODES=V,T): V the node the runs are on, T the LIO bench target VM.  On T a
#   1 GiB delayed device (tools/lio_bench_target.sh delay-up: an image, a loop device, dm-delay under the region
#   from the AGF's sector on) exported as its own iSCSI LUN with a portal on each storage network; V logs in once
#   per storage iface, so it holds the LUN as a multipath map over two paths.
#
# STEPS (TARGET=lio, the only target this lap drives).
#   1. T: the delayed LUN; V: the two-path map; the frozen tool set copied onto V's own disk.
#   2. V: mkfs_mxfs -f, chk_mxfs -y to settle, chk_mxfs -n clean; AG 0's AGF freeblks set off by 10 (CRC refreshed:
#      tools/xfs_block_patch.py), so chk_mxfs -y has a repair to write and its first write lands in the AGF's sector.
#   3. T: the sectors from the AGF's on routed through the delay (delay-split).
#   4. V: chk_mxfs -y with MXFS_OFF_TEST_HOLD=claimed:<s> (its mark set and reservation held, nothing else written);
#      during the hold T's write delay is set to HOLD_MS; after it the run's first write is held inside the target.
#      EXPOSED needs that write seen in flight on T before V is destroyed.
#   5. virsh destroy V; wait out LIO's NOP-In timeout (15 + 30 s) so the old sessions fail; virsh start V; its
#      sessions log in again by themselves (node.startup automatic) and the map comes back.
#   6. V: chk_mxfs -y -r (ARM=control adds MXFS_OFF_TAKEOVER_PREEMPT=0).  As soon as its output shows the claim, or
#      the run ends, this host reads T's delayed writes in flight: the order of the two reads is the order of the
#      events (no clocks compared).
#   7. T: the delay released (delay-hold 0: the held write lands now); the takeover runs to its end; the primary
#      superblock sector, the keys and a cold chk_mxfs -n read from V; everything torn down.
# READ.
#   EXPOSED: the stopped run's write in flight on T before V was destroyed, and still in flight when the takeover
#     started.  Otherwise RESULT: VACUOUS (why= names which).
#   control PASS (exposed): the takeover claimed the volume ('claimed ... for the repair') while the stopped run's
#     write was still held in T's delay (dm-delay's own count of the writes it holds), and it went down to the
#     backing device afterwards, at the release (the count fell to 0; T's log shows LIO's abort of it complete): the
#     defect, made visible.  A control that did not claim while the write was held is RESULT: VACUOUS
#     why=control-did-not-claim-while-held (names what it did instead).
#   fix PASS (exposed): the takeover refused with the class reading (P-RETIRE-CLASS phase=takeover-pre, 'does not
#     state on every path'), claimed nothing, and the primary superblock sector after it is the one the stopped run
#     left, byte for byte: read once its write is held in the target, just before the destroy (resize_mxfs rewrites
#     the sector after its marked hold, recording its passed second look by COMPARE AND WRITE, so the sector at the
#     hold is not the stopped run's last; lapq_tkb4 laps 2-3 compared with that one and failed on the run's own
#     write, toolflags=0x100).
#   ABORT: an instrument or a precondition failed.
# Env: TOOLSET (required: a frozen tool set, scripts/freeze_tools.sh), ARM=control|fix (default fix), TARGET=lio,
#   HOLD_MS (default 600000: the delay is released by hand; the value only bounds a harness that dies), CLAIM_HOLD_S
#   (default 20), TOOL=chk|resize|admin (default chk).  resize: a format on a linear map over half the multipath
#   device, the map grown, resize_mxfs held at its mark by RESIZE_MXFS_TEST_HOLD=marked (on LIO the hold is
#   CLAIM_HOLD_S and the delay is set during it, so the grow's first write after the hold is the one held), the host
#   destroyed and booted, the map made again, resize_mxfs -r; on SCST graded rc 0 and the takeover clauses, on LIO
#   as chk is with 'primary superblock marked in progress' (the takeover moving the mark on) as its claim; the
#   delayed LUN is DELAY_MIB (default 1024: the bench VM's root holds 1.3 GiB free, so a resize half map is 512 MiB).  admin (SCST
#   only): mxfs_admin -L held at its claim by MXFS_OFF_TEST_HOLD=claimed, the host destroyed and booted, and the
#   stopped admin run taken over the way the tools say to finish one, chk_mxfs -y -r; graded as chk.
# Bound (derived): power-up of two VMs 102 s (+240 host-load lock wait) + T's device and LUN 60 + V's login 90 + tool
#   copy 40 + mkfs 120 + geometry 30 + settle chk 60 + chk -n 60 + patch 30 + chk -n 60 + split 60 + launch 30 + the
#   claim hold's wait 60 + delay-hold 60 + the held write's wait 50 + destroy 20 + NOP-In wait 50 + start and boot
#   102 + /src 60 + the map back 90 + the takeover's claim wait 60 + release 60 + the takeover's end 120 + three
#   reads 90 + chk -n 60 + teardown 240 = 2074 s (2314 with the lock wait).  Line bound 2314 s.  TOOL=resize adds
#   the half map 60 + the map grown 70 + the map made again after the boot 40 and drops the settle, the two chk -n
#   and the patch (190): 2294 s with the lock wait, so 2314 s holds for it too.
set -u
LABEL=${1:?label}
HERE="$(cd "$(dirname "$0")/.." && pwd)"
cd "$HERE" || exit 2
TREE=$(basename "$PWD")
NODES=${MXFS_POOL_NODES:-${MXFS_NODE_LIST:-}}
V=${NODES%%,*}
T=$(echo "$NODES" | cut -d, -f2)
if [ "${TARGET:-lio}" = scst ]; then
    [ -n "$V" ] || { echo "RESULT: ABORT label=$LABEL stage=nodes one pool node needed (got '$NODES')"; exit 2; }
else
    [ -n "$V" ] && [ -n "$T" ] && [ "$V" != "$T" ] || { echo "RESULT: ABORT label=$LABEL stage=nodes two pool nodes needed, the run node then the LIO target VM (got '$NODES')"; exit 2; }
fi
TOOLSET=${TOOLSET:?TOOLSET: the frozen tool set (/mxfs/evidence/tools/<label>)}
ARM=${ARM:-fix}
case "$ARM" in control|fix) ;; *) echo "RESULT: ABORT label=$LABEL stage=args ARM must be control or fix (got '$ARM')"; exit 2 ;; esac
TOOL=${TOOL:-chk}
case "$TOOL" in chk|resize|admin) ;; *) echo "RESULT: ABORT label=$LABEL stage=args TOOL must be chk, resize or admin (got '$TOOL')"; exit 2 ;; esac
TARGET=${TARGET:-lio}
[ "$TOOL" = admin ] && [ "$TARGET" != scst ] && { echo "RESULT: ABORT label=$LABEL stage=args TOOL=admin runs on TARGET=scst only"; exit 2; }
case "$TARGET" in lio|scst) ;; *) echo "RESULT: ABORT label=$LABEL stage=args TARGET must be lio or scst (got '$TARGET')"; exit 2 ;; esac
HOLD_MS=${HOLD_MS:-600000}
CLAIM_HOLD_S=${CLAIM_HOLD_S:-20}
TK=mxfstk
export MXFS_BENCH_TARGET=$T MXFS_BENCH_DEV=/dev/mapper/$TK MXFS_BENCH_BSNAME=$TK MXFS_BENCH_IQN=iqn.2026-12.mxfs.tk:lun0
export MXFS_BENCH_SERIAL=4d584653-544b-4c41-5445-4c554e303031 MXFS_BENCH_MPATH=1
LIO=tools/lio_bench_target.sh
NT=/var/tmp/otl_tools_$LABEL            # the tool set's copy on V's own disk (survives V's reboot)
VOUT=/var/tmp/otl_run_$LABEL.out        # the stopped run's output on V
VTK=/var/tmp/otl_take_$LABEL.out        # the takeover's output on V
HM=otl_$LABEL                           # TOOL=resize: the linear map the volume is formatted and grown on
OUT=/mxfs/evidence/$(date -u +%Y%m%dT%H%M%SZ)_otl_$LABEL
mkdir -p "$OUT"
fails=0
. "$HERE/tests/lib/rig.sh"
. "$HERE/tests/lib/lap_wait_bound.sh"
s0=$(date +%s); el() { echo $(( $(date +%s) - s0 )); }
field() { grep -aoE "(^| )$2=[^ ]*" "$1" | head -1 | cut -d= -f2; }
# poll <node> <bound-s> <file> <regex> <cmd>: <cmd> on <node> every 2 s into <file> until a line matches
# <regex> (0) or the bound is spent (1); the last reading stays in <file> either way
poll() { local h=$1 b=$2 f=$3 re=$4 c=$5 i=0; while [ "$i" -lt "$b" ]; do rs 15 "$h" "$c" > "$f"; grep -qaE -- "$re" "$f" && return 0; sleep 2; i=$((i + 2)); done; return 1; }
SAMPLER=""
teardown() {
    [ -n "$SAMPLER" ] && kill "$SAMPLER" 2>/dev/null
    $LIO delay-hold $TK 0 > "$OUT/td_release.txt" 2>&1
    [ "$TOOL" = resize ] && rs 30 "$V" "timeout 20 dmsetup remove $HM; echo REMOVED=\$?" > "$OUT/td_halfmap.txt"
    $LIO logout-mpath "$V" > "$OUT/td_logout.txt" 2>&1
    MXFS_BENCH_INITIATORS="${VINIT:-none}" $LIO teardown > "$OUT/td_lio.txt" 2>&1
    $LIO delay-down $TK > "$OUT/td_delay.txt" 2>&1
}
abort() { echo "ABORT: $2"; teardown; echo "RESULT: ABORT label=$LABEL stage=$1 evidence=$OUT"; exit 2; }
READER="python3 /src/$TREE/tests/lib/offline_sector_read.py"
PATCH="python3 /src/$TREE/tools/xfs_block_patch.py"
# the map on V that carries the target's model: its /dev/mapper path, or nothing
MAPCMD="for d in /sys/block/dm-*; do [ \"\$(cat \$d/dm/uuid 2>/dev/null | cut -c1-6)\" = mpath- ] || continue; s=\$(ls \$d/slaves | head -1); [ -n \"\$s\" ] || continue; [ \"\$(tr -d ' ' < /sys/block/\$s/device/model 2>/dev/null)\" = '$TK' ] && echo MAP=/dev/mapper/\$(cat \$d/dm/name) PATHS=\$(ls \$d/slaves | wc -l); done"
echo "=== offline_takeover_latewrite label=$LABEL arm=$ARM target=$TARGET V=$V T=$T toolset=$TOOLSET hold_ms=$HOLD_MS $(date -u +%FT%TZ) ==="
( cd "$TOOLSET" && md5sum chk_mxfs mkfs_mxfs resize_mxfs mxfs_admin ) > "$OUT/tools.md5" 2>&1 || { echo "RESULT: ABORT label=$LABEL stage=tools no frozen tool set at $TOOLSET"; exit 2; }

# TARGET=scst: the lab SCST pool LUN, which states PA_NEXUS (lab/scst-mxfs-retire.patch), on a multipath map of
# ONE pool node (MXFS_POOL_NODES=V; MXFS_CONFIG default 1/disk/caw/mpath).  No write is held (SCST's reinstatement
# holds a reinstated session's commands until the old session's are done, so a held write could not be told from
# that); the run is stopped at its claim by a crash of its host, and the takeover on the same host after its boot
# must retire the stopped run's commands its own way and finish: per path the class read before
# (P-RETIRE-CLASS phase=takeover-pre, PA_NEXUS stated, not LIO), the stopped run's key preempted with abort
# (P-TAKEOVER-PREEMPT), the class read again after (phase=takeover-post), every path's unit attentions consumed
# (P-TAKEOVER-UA), the volume claimed and repaired (rc 0 or 1), the mark clear, no reservation left, chk_mxfs -n
# clean.  ARM=control (MXFS_OFF_TAKEOVER_PREEMPT=0) runs the re-key instead and grades only that it finished.
# Bound (derived): power-up 102 (+240 lock) + prep 300 + unmount 110 + tool copy 40 + geometry 30 + settle 60 + chk
# -n 60 + patch 30 + chk -n 60 + launch 30 + claim wait 60 + destroy 20 + start and boot 102 + /src 60 + the map
# back 90 + the takeover 120 + three reads 90 + chk -n 60 = 1424 s (1664 with the lock wait).
if [ "$TARGET" = scst ]; then
    export MXFS_CONFIG=${MXFS_CONFIG:-1/disk/caw/mpath}
    MNT=/mnt/shared
    abort() { echo "ABORT: $2"; echo "RESULT: ABORT label=$LABEL stage=$1 evidence=$OUT"; exit 2; }
    lap_wait_bounded 102 $((102 + 240)) "$OUT/power.waits" scripts/lab_power.sh up "$V" < /dev/null > "$OUT/power.log" 2>&1 || abort power "power-up of $V"
    ensure_src_or_abort "$V"
    MXFS_NODE_LIST=$V MXFS_TOOLS_DIR="$TOOLSET" MXFS_FORCE_PREP=1 ./run.sh "$MXFS_CONFIG" --pool prep_cluster < /dev/null > "$OUT/prep.log" 2>&1 || abort prep "prep_cluster failed"
    DEV=$(rs 15 "$V" "awk '\$2 == \"$MNT\" && \$3 == \"mxfs\" {print \$1}' /proc/mounts | head -1" | tr -d '\r\n')
    [ -n "$DEV" ] || abort device "no mxfs mount after the prep"
    value_now_into urc "$V" 110 "$OUT/umount.txt" '^UMOUNT_RC=[0-9]+$' "the unmount" "timeout 90 umount $MNT; echo UMOUNT_RC=\$?"
    [ "${urc#UMOUNT_RC=}" = 0 ] || abort umount "the unmount failed"
    measure "$V" 40 "$OUT/tools_v.txt" '^PUSHED=0' "the tool set's copy onto $V" \
        "mkdir -p $NT && cp -f $TOOLSET/chk_mxfs $TOOLSET/mkfs_mxfs $TOOLSET/resize_mxfs $TOOLSET/mxfs_admin $NT/ && sync && cd $NT && md5sum chk_mxfs mkfs_mxfs resize_mxfs mxfs_admin | sed 's/^/  /'; echo PUSHED=\$?"
    diff <(awk '{print $1, $2}' "$OUT/tools.md5") <(grep -a '^  ' "$OUT/tools_v.txt" | awk '{print $1, $2}') > /dev/null || abort tools "$V does not hold the frozen tool set ($NT)"
    measure "$V" 20 "$OUT/paths.txt" '^PATHS=' "the map's paths" "r=\$(readlink -f $DEV); echo PATHS=\$(ls /sys/block/\$(basename \$r)/slaves 2>/dev/null | wc -l)"
    [ "$(field "$OUT/paths.txt" PATHS)" -ge 2 ] 2>/dev/null || abort paths "$DEV is not a multipath map of two paths or more: $(cat "$OUT/paths.txt")"
    if [ "$TOOL" = resize ]; then
        # resize_latewrite_lap.sh's recipe: a format on a linear map over the first half of the multipath device,
        # the map grown to the whole device, so resize_mxfs has a grow to make and its passthrough reaches the
        # paths (a map passes SG_IO only when it spans its device)
        MPDEV=$DEV
        measure "$V" 60 "$OUT/halfmap.txt" '^HALF ' "the half map" \
            "s=\$(blockdev --getsz $MPDEV); h=\$((s / 2 / 8 * 8)); timeout 20 dmsetup create $HM --table \"0 \$h linear $MPDEV 0\" && echo HALF sectors=\$h full=\$s"
        FULL=$(field "$OUT/halfmap.txt" full)
        DEV=/dev/mapper/$HM
        value_now_into mrc "$V" 130 "$OUT/mkfs.txt" '^MKFS_RC=[0-9]+$' "mkfs_mxfs on the half map" "timeout 120 $NT/mkfs_mxfs -f $DEV > /dev/null 2>&1; echo MKFS_RC=\$?"
        [ "${mrc#MKFS_RC=}" = 0 ] || abort mkfs "mkfs_mxfs on the half map ended ${mrc#MKFS_RC=}"
        measure "$V" 70 "$OUT/grow.txt" '^GROWN ' "the map grown" \
            "timeout 20 dmsetup load $HM --table \"0 $FULL linear $MPDEV 0\" && timeout 20 dmsetup suspend $HM && timeout 20 dmsetup resume $HM && echo GROWN sectors=\$(blockdev --getsz $DEV)"
    fi
    measure "$V" 40 "$OUT/geom.txt" 'xfs_data_offset=' "the dry run's geometry" "timeout 30 $NT/resize_mxfs -n -v $DEV 2>&1; echo GEOM_RC=\$?"
    OFF=$(sed -n 's/.*xfs_data_offset=\([0-9]*\).*/\1/p' "$OUT/geom.txt" | head -1)
    LBSN=$(rs 15 "$V" "blockdev --getss $DEV" | tr -dc '0-9')
    [ -n "$OFF" ] && [ -n "$LBSN" ] || abort geom "no xfs_data_offset or sector size"
    if [ "$TOOL" = chk ]; then
    value_now_into src "$V" 70 "$OUT/settle.txt" '^SETTLE_RC=[0-9]+$' "the settling chk_mxfs -y" "timeout 60 $NT/chk_mxfs -y $DEV > /dev/null 2>&1; echo SETTLE_RC=\$?"
    case "${src#SETTLE_RC=}" in 0|1) ;; *) abort settle "the settling chk_mxfs -y ended ${src#SETTLE_RC=}" ;; esac
    measure "$V" 40 "$OUT/patch.txt" '^PATCHED' "the AGF patch" "timeout 30 $PATCH $DEV $((OFF + LBSN)) $LBSN 216 52 4 -10 2>&1"
    value_now_into c1 "$V" 70 "$OUT/chk1.txt" '^CHK_RC=[0-9]+$' "chk_mxfs -n after the patch" "timeout 60 $NT/chk_mxfs -n $DEV > /dev/null 2>&1; echo CHK_RC=\$?"
    [ "${c1#CHK_RC=}" != 0 ] || abort patch "chk_mxfs -n finds nothing to repair after the AGF patch"
    else
        c1=CHK_RC=n/a; echo "PATCHED none ($TOOL: the grow, or the label, is the run's write)" > "$OUT/patch.txt"
    fi
    echo "STAGE volume: dev=$DEV paths=$(field "$OUT/paths.txt" PATHS) offset=$OFF sector=$LBSN $(grep -a '^PATCHED' "$OUT/patch.txt") chk_n_after=${c1#CHK_RC=}"
    sb() { measure "$V" 30 "$OUT/sb_$1.txt" '^SB ip=[0-9]+ ' "the superblock sector ($1)" "timeout 20 $READER sb $DEV $OFF $LBSN"; }
    if [ "$TOOL" = chk ]; then
        RUNCMD="MXFS_OFF_TEST_HOLD=claimed:120 timeout 900 $NT/chk_mxfs -y -v $DEV"; HOLDPAT='TEST HOLD at claimed for'
    elif [ "$TOOL" = admin ]; then
        RUNCMD="MXFS_OFF_TEST_HOLD=claimed:120 timeout 900 $NT/mxfs_admin -L otl$$ $DEV"; HOLDPAT='TEST HOLD at claimed for'
    else
        RUNCMD="RESIZE_MXFS_TEST_HOLD=marked:120 timeout 900 $NT/resize_mxfs -v $DEV"; HOLDPAT='TEST HOLD at marked for'
    fi
    measure "$V" 30 "$OUT/run_launch.txt" '^LAUNCHED$' "the launch of the run ($TOOL)" \
        "rm -f $VOUT; nohup bash -c '$RUNCMD; echo CHK_RC=\$?' > $VOUT 2>&1 < /dev/null & echo LAUNCHED"
    poll "$V" 60 "$OUT/run_claimed.txt" '^CLAIMED=1' \
        "c=\$(grep -ac '$HOLDPAT' $VOUT); e=\$(grep -ac '^CHK_RC=' $VOUT); echo CLAIMED=\$c ENDED=\$e" || abort hold "the run never reached its hold: $(rs 15 "$V" "tail -3 $VOUT" | tr '\n' ' ' | cut -c1-200)"
    sb hold
    measure "$V" 30 "$OUT/keys_hold.txt" '^RESV ' "the LUN's keys at the hold" \
        "echo KEYS \$(sg_persist --in -k $DEV 2>&1 | tail -n +3 | tr '\n' ' '); echo RESV \$(sg_persist --in -r $DEV 2>&1 | tail -n +3 | tr '\n' ' ')"
    virsh -c qemu:///system destroy "$V" > "$OUT/destroy.txt" 2>&1 || abort destroy "virsh destroy $V: $(cat "$OUT/destroy.txt")"
    echo "STAGE stopped at its claim, host destroyed: sector=[$(grep -a '^SB ' "$OUT/sb_hold.txt")] keys=[$(tr '\n' ' ' < "$OUT/keys_hold.txt" | cut -c1-200)]"
    virsh -c qemu:///system start "$V" > "$OUT/start.txt" 2>&1 || abort start "virsh start $V: $(cat "$OUT/start.txt")"
    lap_wait_bounded 102 102 "$OUT/boot.waits" scripts/lab_power.sh up "$V" < /dev/null > "$OUT/boot.log" 2>&1 || abort boot "$V did not come back"
    ensure_src_or_abort "$V"
    measure "$V" 30 "$OUT/tools_after_boot.txt" '^TOOLS_MD5 ' "the tool set on $V after its boot" "cd $NT && md5sum chk_mxfs mkfs_mxfs resize_mxfs mxfs_admin | sed 's/^/  /'; echo TOOLS_MD5 done"
    diff <(awk '{print $1, $2}' "$OUT/tools.md5") <(grep -a '^  ' "$OUT/tools_after_boot.txt" | awk '{print $1, $2}') > /dev/null || abort tools "the tool set on $V after its boot is not the frozen one (a copy the crash lost)"
    MAPDEV=$DEV; [ "$TOOL" = resize ] && MAPDEV=$MPDEV
    poll "$V" 90 "$OUT/map_back.txt" '^PATHS=[2-9]' "test -b $MAPDEV && echo PATHS=\$(ls /sys/block/\$(basename \$(readlink -f $MAPDEV))/slaves 2>/dev/null | wc -l)" \
        || abort mapback "the map did not come back on $V: $(cat "$OUT/map_back.txt" 2>/dev/null)"
    if [ "$TOOL" = resize ]; then
        measure "$V" 40 "$OUT/remap.txt" '^REMAPPED ' "the grown map made again after the boot" \
            "timeout 20 dmsetup create $HM --table \"0 $FULL linear $MPDEV 0\" && echo REMAPPED sectors=\$(blockdev --getsz $DEV)"
    fi
    cenv=""; [ "$ARM" = control ] && cenv="MXFS_OFF_TAKEOVER_PREEMPT=0"
    TAKECMD="$NT/chk_mxfs -y -r -v $DEV"; [ "$TOOL" = resize ] && TAKECMD="$NT/resize_mxfs -r -v $DEV"
    value_now_into trc "$V" 130 "$OUT/take_rc.txt" '^CHK_RC=[0-9]+$' "the takeover ($TOOL)" \
        "env $cenv timeout 120 $TAKECMD > $VTK 2>&1; echo CHK_RC=\$?"
    rs 20 "$V" "cat $VTK" > "$OUT/take.txt"
    TRC=${trc#CHK_RC=}
    sb after
    measure "$V" 30 "$OUT/keys_after.txt" '^RESV ' "the LUN's keys after the takeover" \
        "echo KEYS \$(sg_persist --in -k $DEV 2>&1 | tail -n +3 | tr '\n' ' '); echo RESV \$(sg_persist --in -r $DEV 2>&1 | tail -n +3 | tr '\n' ' ')"
    value_now_into cn "$V" 70 "$OUT/chk_end.txt" '^CHK_RC=[0-9]+$' "the cold chk_mxfs -n" "timeout 60 $NT/chk_mxfs -n $DEV > /dev/null 2>&1; echo CHK_RC=\$?"
    [ "$TOOL" = resize ] && rs 30 "$V" "timeout 20 dmsetup remove $HM; echo REMOVED=\$?" > "$OUT/map_removed.txt"
    pre=$(grep -a 'P-RETIRE-CLASS phase=takeover-pre' "$OUT/take.txt"); post=$(grep -a 'P-RETIRE-CLASS phase=takeover-post' "$OUT/take.txt")
    npaths=$(field "$OUT/paths.txt" PATHS)
    pre_pa=$(echo "$pre" | grep -acE 'caps=0x0[13] lio=0 same_lu=1')
    post_pa=$(echo "$post" | grep -acE 'caps=0x0[13] lio=0 same_lu=1')
    preempts=$(grep -ac 'P-TAKEOVER-PREEMPT' "$OUT/take.txt")
    uas=$(grep -ac 'P-TAKEOVER-UA' "$OUT/take.txt")
    claimed=$(grep -acE 'claimed .* for the repair' "$OUT/take.txt")
    noresv=$(grep -ac 'NO reservation held' "$OUT/keys_after.txt")
    # resize_mxfs -r retires the stopped run's commands before its settle (mxfs_off_takeover_retire_release: a
    # class read and a unit-attention drain per path) and takes its own key at step 7 (the same again), so its
    # pre-takeover class reads and drains come twice a path
    mult=1; [ "$TOOL" = resize ] && mult=2
    retired=$(grep -ac 'P-TAKEOVER-RETIRED' "$OUT/take.txt")
    plain=$(grep -ac "the stopped run's run key (0x[0-9a-f]*, this host's) let go" "$OUT/take.txt")
    grep -aE '(chk|resize)_mxfs: .*(P-RETIRE-CLASS|P-TAKEOVER|refused|preempted|claimed|let go)' "$OUT/take.txt" | head -16 | sed 's/^/  takeover: /' | cut -c1-300
    common="arm=$ARM target=scst tool=$TOOL paths=$npaths take_rc=$TRC class_pre_pa=$pre_pa class_post_pa=$post_pa preempts=$preempts ua_paths=$uas retired=$retired plain_unregister=$plain claimed=$claimed no_resv_after=$noresv sb_hold=[$(grep -a '^SB ' "$OUT/sb_hold.txt" | sed 's/^SB //')] sb_after=[$(grep -a '^SB ' "$OUT/sb_after.txt" | sed 's/^SB //')] chk_n=${cn#CHK_RC=} wall=$(el)s evidence=$OUT"
    if [ "$TOOL" != resize ]; then
        ck "the takeover ended 0 or 1" "$( { [ "$TRC" = 0 ] || [ "$TRC" = 1 ]; } && echo 1 || echo 0)" 1
        ck "it claimed the volume" "$( [ "$claimed" -ge 1 ] && echo 1 || echo 0)" 1
    else
        ck "the resize takeover finished the grow (rc 0)" "$TRC" 0
    fi
    ck "the mark is clear after it" "$(field "$OUT/sb_after.txt" ip)" 0
    ck "no reservation is held afterwards" "$( [ "$noresv" -ge 1 ] && echo 1 || echo 0)" 1
    ck "cold chk_mxfs -n" "${cn#CHK_RC=}" 0
    if [ "$ARM" = fix ]; then
        ck "fix: the class read before, PA_NEXUS stated on every path" "$pre_pa" "$((npaths * mult))"
        ck "fix: the stopped run's key preempted with abort" "$( [ "$preempts" -ge 1 ] && echo 1 || echo 0)" 1
        ck "fix: the class read again after, the same on every path" "$post_pa" "$npaths"
        ck "fix: every path's unit attentions consumed" "$uas" "$((npaths * mult))"
        if [ "$TOOL" = resize ]; then
            ck "fix: resize retired the stopped run's commands before its settle" "$( [ "$retired" -ge 1 ] && echo 1 || echo 0)" 1
            ck "fix: resize made no plain unregister of the stopped run's key" "$plain" 0
        fi
    fi
    echo "RESULT: $( [ $fails = 0 ] && echo PASS || echo FAIL ) label=$LABEL $ARM fails=$fails $common"
    [ $fails = 0 ]; exit $?
fi

# 1. the rig
lap_wait_bounded 102 $((102 + 240)) "$OUT/power.waits" scripts/lab_power.sh up "$V" "$T" < /dev/null > "$OUT/power.log" 2>&1 || abort power "power-up of $V,$T"
ensure_src_or_abort "$V"
VINIT=$(rs 15 "$V" "sed -n 's/^InitiatorName=//p' /etc/iscsi/initiatorname.iscsi" | grep -a '^iqn\.' | head -1)
[ -n "$VINIT" ] || abort rig "no initiator name on $V"
export MXFS_BENCH_INITIATORS=$VINIT
$LIO logout-mpath "$V" > "$OUT/pre_logout.txt" 2>&1
$LIO teardown > "$OUT/pre_teardown.txt" 2>&1
$LIO delay-down $TK > "$OUT/pre_delaydown.txt" 2>&1
DELAY_MIB=${DELAY_MIB:-1024}
$LIO delay-up $TK "$DELAY_MIB" > "$OUT/delay_up.txt" 2>&1
grep -aq '^DELAY_UP ' "$OUT/delay_up.txt" || abort target "the delayed device on $T: $(tr '\n' ' ' < "$OUT/delay_up.txt" | cut -c1-200)"
$LIO setup > "$OUT/lio_setup.txt" 2>&1
grep -aq '^LIO_BENCH_OK ' "$OUT/lio_setup.txt" || abort target "the LUN on $T: $(tail -2 "$OUT/lio_setup.txt" | tr '\n' ' ' | cut -c1-200)"
$LIO login-mpath "$V" > "$OUT/login.txt" 2>&1
[ "$(field "$OUT/login.txt" paths)" = 2 ] || abort login "no two-path map on $V: $(tr '\n' ' ' < "$OUT/login.txt" | cut -c1-200)"
DEV=$(field "$OUT/login.txt" map); DEV=/dev/mapper/$DEV
measure "$V" 40 "$OUT/tools_v.txt" '^PUSHED=0' "the tool set's copy onto $V" \
    "mkdir -p $NT && cp -f $TOOLSET/chk_mxfs $TOOLSET/mkfs_mxfs $TOOLSET/resize_mxfs $TOOLSET/mxfs_admin $NT/ && sync && cd $NT && md5sum chk_mxfs mkfs_mxfs resize_mxfs mxfs_admin | sed 's/^/  /'; echo PUSHED=\$?; hostname | sed 's/^/HOSTNAME=/'"
diff <(awk '{print $1, $2}' "$OUT/tools.md5") <(grep -a '^  ' "$OUT/tools_v.txt" | awk '{print $1, $2}') > /dev/null || abort tools "$V does not hold the frozen tool set ($NT)"
echo "STAGE rig: $(cat "$OUT/delay_up.txt") | $(cat "$OUT/login.txt") dev=$DEV"

# 2. the volume, a repair for chk_mxfs to write (resize: a format on the half map, the map grown, a grow to make)
if [ "$TOOL" = resize ]; then
    MPDEV=$DEV
    measure "$V" 60 "$OUT/halfmap.txt" '^HALF ' "the half map" \
        "s=\$(blockdev --getsz $MPDEV); h=\$((s / 2 / 8 * 8)); timeout 20 dmsetup create $HM --table \"0 \$h linear $MPDEV 0\" && echo HALF sectors=\$h full=\$s"
    FULL=$(field "$OUT/halfmap.txt" full)
    DEV=/dev/mapper/$HM
fi
value_now_into mrc "$V" 130 "$OUT/mkfs.txt" '^MKFS_RC=[0-9]+$' "mkfs_mxfs on $V" "timeout 120 $NT/mkfs_mxfs -f $DEV > /var/tmp/otl_mkfs_$LABEL.txt 2>&1; echo MKFS_RC=\$?; tail -3 /var/tmp/otl_mkfs_$LABEL.txt"
[ "${mrc#MKFS_RC=}" = 0 ] || abort mkfs "mkfs_mxfs ended ${mrc#MKFS_RC=}: $(tail -3 "$OUT/mkfs.txt" | tr '\n' ' ' | cut -c1-200)"
if [ "$TOOL" = resize ]; then
    measure "$V" 70 "$OUT/grow.txt" '^GROWN ' "the map grown" \
        "timeout 20 dmsetup load $HM --table \"0 $FULL linear $MPDEV 0\" && timeout 20 dmsetup suspend $HM && timeout 20 dmsetup resume $HM && echo GROWN sectors=\$(blockdev --getsz $DEV)"
fi
measure "$V" 40 "$OUT/geom.txt" 'xfs_data_offset=' "the dry run's geometry" "timeout 30 $NT/resize_mxfs -n -v $DEV 2>&1; echo GEOM_RC=\$?"
OFF=$(sed -n 's/.*xfs_data_offset=\([0-9]*\).*/\1/p' "$OUT/geom.txt" | head -1)
LBSN=$(rs 15 "$V" "blockdev --getss $DEV" | tr -dc '0-9')
[ -n "$OFF" ] && [ -n "$LBSN" ] || abort geom "no xfs_data_offset or sector size"
AGF=$((OFF + LBSN))
if [ "$TOOL" = chk ]; then
value_now_into src "$V" 70 "$OUT/settle.txt" '^SETTLE_RC=[0-9]+$' "the settling chk_mxfs -y" "timeout 60 $NT/chk_mxfs -y $DEV > /dev/null 2>&1; echo SETTLE_RC=\$?"
case "${src#SETTLE_RC=}" in 0|1) ;; *) abort settle "the settling chk_mxfs -y ended ${src#SETTLE_RC=}" ;; esac
value_now_into c0 "$V" 70 "$OUT/chk0.txt" '^CHK_RC=[0-9]+$' "chk_mxfs -n before the patch" "timeout 60 $NT/chk_mxfs -n $DEV > /dev/null 2>&1; echo CHK_RC=\$?"
[ "${c0#CHK_RC=}" = 0 ] || abort chk "chk_mxfs -n before the patch ended ${c0#CHK_RC=}"
measure "$V" 40 "$OUT/patch.txt" '^PATCHED' "the AGF patch" "timeout 30 $PATCH $DEV $AGF $LBSN 216 52 4 -10 2>&1"
value_now_into c1 "$V" 70 "$OUT/chk1.txt" '^CHK_RC=[0-9]+$' "chk_mxfs -n after the patch" "timeout 60 $NT/chk_mxfs -n $DEV > /dev/null 2>&1; echo CHK_RC=\$?"
[ "${c1#CHK_RC=}" != 0 ] || abort patch "chk_mxfs -n finds nothing to repair after the AGF patch"
else
    c1=CHK_RC=n/a; echo "PATCHED none (resize: the grow is the run's write)" > "$OUT/patch.txt"
fi
echo "STAGE volume: offset=$OFF sector=$LBSN agf_byte=$AGF $(grep -a '^PATCHED' "$OUT/patch.txt") chk_n_after=${c1#CHK_RC=}"

# 3. the delay under the AGF's sector and everything after it
$LIO delay-split $TK $((AGF / 512)) > "$OUT/split.txt" 2>&1
grep -aq '^DELAY_SPLIT ' "$OUT/split.txt" || abort split "$(tr '\n' ' ' < "$OUT/split.txt" | cut -c1-200)"
dstat() { $LIO delay-stat $TK | grep -a '^DELAY_STAT' | head -1; }

# 4. the run, held at its claim; the delay set; its first write held in the target
sb() { measure "$V" 30 "$OUT/sb_$1.txt" '^SB ip=[0-9]+ ' "the superblock sector ($1)" "timeout 20 $READER sb $DEV $OFF $LBSN"; }
if [ "$TOOL" = resize ]; then
    RUNCMD="RESIZE_MXFS_TEST_HOLD=marked:$CLAIM_HOLD_S timeout 900 $NT/resize_mxfs -v $DEV"; HSTAGE=marked
    TAKECMD="$NT/resize_mxfs -r -v $DEV"; CLPAT='primary superblock marked in progress \(sb_inprogress='
else
    RUNCMD="MXFS_OFF_TEST_HOLD=claimed:$CLAIM_HOLD_S timeout 900 $NT/chk_mxfs -y -v $DEV"; HSTAGE=claimed
    TAKECMD="$NT/chk_mxfs -y -r -v $DEV"; CLPAT='claimed .* for the repair'
fi
measure "$V" 30 "$OUT/run_launch.txt" '^LAUNCHED$' "the launch of the run ($TOOL)" \
    "rm -f $VOUT; nohup bash -c '$RUNCMD; echo CHK_RC=\$?' > $VOUT 2>&1 < /dev/null & echo LAUNCHED"
poll "$V" 60 "$OUT/run_claimed.txt" '^CLAIMED=1' \
    "c=\$(grep -ac 'TEST HOLD at $HSTAGE for' $VOUT); e=\$(grep -ac '^CHK_RC=' $VOUT); echo CLAIMED=\$c ENDED=\$e" || abort hold "the run never reached its claim hold: $(rs 15 "$V" "tail -3 $VOUT" | tr '\n' ' ' | cut -c1-200)"
sb hold
S0=$(grep -a '^SB ' "$OUT/sb_hold.txt" | head -1)
$LIO delay-hold $TK "$HOLD_MS" > "$OUT/hold_set.txt" 2>&1
grep -aq '^DELAY_HOLD ' "$OUT/hold_set.txt" || abort hold "the delay could not be set: $(tr '\n' ' ' < "$OUT/hold_set.txt" | cut -c1-200)"
held=0; t=0
while [ "$t" -lt $((CLAIM_HOLD_S + 30)) ]; do
    d=$(dstat); echo "$d" >> "$OUT/dstat_prehold.txt"
    [ "$(echo "$d" | grep -oE 'held_w=[0-9]+' | cut -d= -f2)" -ge 1 ] 2>/dev/null && { held=1; break; }
    sleep 1; t=$((t + 1))
done
measure "$V" 20 "$OUT/run_state.txt" '^RUN_STATE ' "the run's state" "echo RUN_STATE ended=\$(grep -ac '^CHK_RC=' $VOUT) over=\$(grep -ac 'TEST HOLD at $HSTAGE over' $VOUT)"
echo "STAGE held: write_in_flight=$held [$(tail -1 "$OUT/dstat_prehold.txt")] run=[$(grep -a '^RUN_STATE' "$OUT/run_state.txt")] sector=[$S0]"
if [ "$held" != 1 ]; then
    rs 20 "$V" "cat $VOUT" > "$OUT/run.txt"
    teardown
    echo "RESULT: VACUOUS label=$LABEL why=no-write-held-in-the-target arm=$ARM run=[$(grep -a '^RUN_STATE' "$OUT/run_state.txt")] evidence=$OUT"
    exit 3
fi
sb predestroy

# 5. the run's host crashes; the target's sessions fail; it boots and logs in again
( while :; do dstat; sleep 1; done ) >> "$OUT/dstat.txt" 2>&1 &
SAMPLER=$!
virsh -c qemu:///system destroy "$V" > "$OUT/destroy.txt" 2>&1 || abort destroy "virsh destroy $V: $(cat "$OUT/destroy.txt")"
echo "STAGE destroyed $V at $(date -u +%FT%T.%NZ)"
sleep 50
rs 15 "$T" "cat /sys/kernel/config/target/iscsi/$MXFS_BENCH_IQN/tpgt_1/acls/$VINIT/info 2>&1 | head -12" > "$OUT/t_sessions_after_nopin.txt"
virsh -c qemu:///system start "$V" > "$OUT/start.txt" 2>&1 || abort start "virsh start $V: $(cat "$OUT/start.txt")"
lap_wait_bounded 102 102 "$OUT/boot.waits" scripts/lab_power.sh up "$V" < /dev/null > "$OUT/boot.log" 2>&1 || abort boot "$V did not come back"
ensure_src_or_abort "$V"
measure "$V" 30 "$OUT/tools_after_boot.txt" '^TOOLS_MD5 ' "the tool set on $V after its boot" "cd $NT && md5sum chk_mxfs mkfs_mxfs resize_mxfs mxfs_admin | sed 's/^/  /'; echo TOOLS_MD5 done"
diff <(awk '{print $1, $2}' "$OUT/tools.md5") <(grep -a '^  ' "$OUT/tools_after_boot.txt" | awk '{print $1, $2}') > /dev/null || abort tools "the tool set on $V after its boot is not the frozen one (a copy the crash lost)"
poll "$V" 90 "$OUT/map_back.txt" 'PATHS=2' "$MAPCMD" || abort mapback "the two-path map did not come back on $V: $(tr '\n' ' ' < "$OUT/map_back.txt" 2>/dev/null | cut -c1-200)"
DEV=$(grep -aoE 'MAP=[^ ]+' "$OUT/map_back.txt" | tail -1 | cut -d= -f2)
if [ "$TOOL" = resize ]; then
    MPDEV=$DEV
    measure "$V" 40 "$OUT/remap.txt" '^REMAPPED ' "the grown map made again after the boot" \
        "timeout 20 dmsetup create $HM --table \"0 $FULL linear $MPDEV 0\" && echo REMAPPED sectors=\$(blockdev --getsz /dev/mapper/$HM)"
    DEV=/dev/mapper/$HM
    TAKECMD="$NT/resize_mxfs -r -v $DEV"
else
    TAKECMD="$NT/chk_mxfs -y -r -v $DEV"
fi
d=$(dstat); echo "$d" > "$OUT/dstat_before_takeover.txt"
still=$( [ "$(echo "$d" | grep -oE 'held_w=[0-9]+' | cut -d= -f2)" -ge 1 ] 2>/dev/null && echo 1 || echo 0)
measure "$V" 30 "$OUT/keys_before.txt" '^RESV ' "the LUN's keys before the takeover" \
    "echo KEYS \$(sg_persist --in -k $DEV 2>&1 | tail -n +3 | tr '\n' ' '); echo RESV \$(sg_persist --in -r $DEV 2>&1 | tail -n +3 | tr '\n' ' ')"
echo "STAGE back: dev=$DEV write_in_flight=$still [$d] target_sessions=[$(tr '\n' ' ' < "$OUT/t_sessions_after_nopin.txt" | cut -c1-160)] keys=[$(tr '\n' ' ' < "$OUT/keys_before.txt" | cut -c1-200)]"
if [ "$still" != 1 ]; then
    rs 20 "$V" "cat $VOUT" > "$OUT/run.txt"
    teardown
    echo "RESULT: VACUOUS label=$LABEL why=held-write-done-before-the-takeover arm=$ARM evidence=$OUT"
    exit 3
fi

# 6. the takeover on the same host; the target's held writes read the moment its claim (or its end) is seen
cenv=""; [ "$ARM" = control ] && cenv="MXFS_OFF_TAKEOVER_PREEMPT=0"
measure "$V" 30 "$OUT/take_launch.txt" '^LAUNCHED$' "the launch of the takeover" \
    "rm -f $VTK; nohup bash -c 'env $cenv timeout 900 $TAKECMD; echo CHK_RC=\$?' > $VTK 2>&1 < /dev/null & echo LAUNCHED"
seen=none; t=0
while [ "$t" -lt 60 ]; do
    s=$(rs 15 "$V" "echo SEEN claimed=\$(grep -acE '$CLPAT' $VTK) ended=\$(grep -ac '^CHK_RC=' $VTK)")
    if echo "$s" | grep -aq 'claimed=[1-9]'; then seen=claimed; break; fi
    if echo "$s" | grep -aq 'ended=[1-9]'; then seen=ended; break; fi
    sleep 1; t=$((t + 1))
done
d=$(dstat); echo "$d" > "$OUT/dstat_at_seen.txt"
inflight_at_seen=$(echo "$d" | grep -oE 'held_w=[0-9]+' | cut -d= -f2)
done_at_seen=$inflight_at_seen
echo "STAGE takeover: seen=$seen after ${t}s; the target then: [$d]"

# 7. the release: the held write lands now
$LIO delay-hold $TK 0 > "$OUT/release.txt" 2>&1
sleep 2
d=$(dstat); echo "$d" > "$OUT/dstat_after_release.txt"
done_after=$(echo "$d" | grep -oE 'held_w=[0-9]+' | cut -d= -f2)
poll "$V" 120 "$OUT/take_end.txt" '^ENDED=1' "echo ENDED=\$(grep -ac '^CHK_RC=' $VTK)"
rs 20 "$V" "cat $VTK" > "$OUT/take.txt"
rs 20 "$V" "cat $VOUT" > "$OUT/run.txt"
rs 15 "$T" "dmesg -T | tail -60" > "$OUT/t_dmesg.txt"
kill "$SAMPLER" 2>/dev/null; SAMPLER=""
TRC=$(grep -ao '^CHK_RC=[0-9]*' "$OUT/take.txt" | tail -1 | cut -d= -f2)
claimed=$(grep -acE "$CLPAT" "$OUT/take.txt")
refused_class=$(grep -ac 'does not state on every path' "$OUT/take.txt")
class_lines=$(grep -ac 'P-RETIRE-CLASS phase=takeover-pre' "$OUT/take.txt")
preempts=$(grep -ac 'P-TAKEOVER-PREEMPT' "$OUT/take.txt")
sb after
S1=$(grep -a '^SB ' "$OUT/sb_after.txt" | head -1)
measure "$V" 30 "$OUT/keys_after.txt" '^RESV ' "the LUN's keys after the takeover" \
    "echo KEYS \$(sg_persist --in -k $DEV 2>&1 | tail -n +3 | tr '\n' ' '); echo RESV \$(sg_persist --in -r $DEV 2>&1 | tail -n +3 | tr '\n' ' ')"
value_now_into cn "$V" 70 "$OUT/chk_end.txt" '^CHK_RC=[0-9]+$' "the cold chk_mxfs -n" "timeout 60 $NT/chk_mxfs -n $DEV > /dev/null 2>&1; echo CHK_RC=\$?"
teardown

common="arm=$ARM exposed=1 seen=$seen take_rc=${TRC:-none} claimed=$claimed refused_class=$refused_class class_lines=$class_lines preempts=$preempts inflight_at_seen=${inflight_at_seen:-none} held_after_release=${done_after:-none} sb_hold=[${S0#SB }] sb_predestroy=[$(grep -a "^SB " "$OUT/sb_predestroy.txt" | sed "s/^SB //")] sb_after=[${S1#SB }] chk_n=${cn#CHK_RC=} wall=$(el)s evidence=$OUT"
grep -aE '(chk|resize)_mxfs: .*(P-RETIRE-CLASS|refused|claimed|P-TAKEOVER)' "$OUT/take.txt" | head -8 | sed 's/^/  takeover: /' | cut -c1-300
if [ "$ARM" = control ]; then
    if [ "$seen" != claimed ] || [ "${inflight_at_seen:-0}" -lt 1 ] 2>/dev/null; then
        echo "RESULT: VACUOUS label=$LABEL why=control-did-not-claim-while-held $common"
        exit 3
    fi
    ckge "control: the stopped run's write left the target's delay after the takeover claimed (held at the claim, sent down at the release)" "$(( ${done_at_seen:-0} - ${done_after:-0} ))" 1
    echo "RESULT: $( [ $fails = 0 ] && echo PASS || echo FAIL ) label=$LABEL control late_write_after_claim=$( [ $fails = 0 ] && echo 1 || echo 0 ) $common"
    exit $( [ $fails = 0 ] && echo 0 || echo 1 )
fi
ck "fix: the takeover read the retirement class on every path" "$( [ "$class_lines" -ge 2 ] && echo 1 || echo 0)" 1
ck "fix: and refused, the target stating no PA_NEXUS" "$( [ "$refused_class" -ge 1 ] && echo 1 || echo 0)" 1
ck "fix: it claimed nothing" "$claimed" 0
ck "fix: it ended before the held write was released" "$seen" ended
ck "fix: the superblock sector is the one the stopped run left (read before the destroy)" "$(field "$OUT/sb_after.txt" sum)" "$(field "$OUT/sb_predestroy.txt" sum)"
echo "RESULT: $( [ $fails = 0 ] && echo PASS || echo FAIL ) label=$LABEL fix fails=$fails $common"
[ $fails = 0 ]
