#!/bin/bash
# tests/offline_copies_latewrite.sh <label>
#
# An offline repair's write held inside the target when its multipath path is lost: how many copies of that write
# reach the target (D-CHK-ADMIN-MPATH-WRITE-LATE-REQUEUE, its first half: the writes themselves).
#
# WHY.  chk_mxfs repairs and mxfs_admin changes used to write through the ordinary block path (pwrite and fsync).
#   Through dm-multipath an ordinary write whose path fails is requeued onto another path while its original may
#   still be queued at the target on the dead one, and the original can execute after the retry and after newer
#   writes of the same block.  The fix (tools/mxfs_offline.h mxfs_off_claim_plain -> mxfs_off_plat_write_span)
#   writes by SCSI passthrough, WRITE(16) FUA by SG_IO, which dm does not requeue: a failed one stops the run with
#   its outcome unknown and the mark kept, so one copy at most reaches the target.  MXFS_OFF_SG_WRITES=0 is the
#   control: the ordinary write.
#
# THE RIG.  Two pool nodes (MXFS_POOL_NODES=V,T): V the node the run is on, T the LIO bench target VM.  On T a
#   1 GiB delayed device (tools/lio_bench_target.sh delay-up: an image, a loop device, dm-delay under the region
#   from the AGF's sector on) exported as an iSCSI LUN with a portal on each storage network; V logs in once per
#   storage iface and holds it as a two-path multipath map, with the shipped multipath and iSCSI settings
#   (tools/mpath_settings.sh: failover grouping, so every write goes down the one active path; NOP-Out 2/2,
#   replacement_timeout 2, fast_io_fail_tmo 2).  dm-delay's own status counts the writes it holds (held_w): each
#   copy of a write that reaches T's backend while the delay is set is counted once.
#
# STEPS.
#   1. T: the delayed LUN; V: the two-path map, logged in again with the shipped iSCSI settings; the frozen tool set
#      copied onto V's disk.
#   2. V: mkfs_mxfs -f, chk_mxfs -y to settle, chk_mxfs -n clean; AG 0's AGF freeblks set off by 10 (CRC refreshed),
#      so chk_mxfs -y has a repair to write and its first write lands in the AGF's sector.
#   3. T: the sectors from the AGF's on routed through the delay.
#   4. V: chk_mxfs -y held at its claim (MXFS_OFF_TEST_HOLD=claimed); during the hold the delay is set; after it the
#      run's first write is held inside T (held_w 1).  ARM=control adds MXFS_OFF_SG_WRITES=0.
#   5. V: the active path's portal cut (iptables, both directions, iSCSI port only); held_w sampled every second for
#      WATCH_S while V's initiator fails that path and dm-multipath moves to the other.
#   6. V: the cut lifted; T: the delay released; the run's end, the superblock sector and the run's output read.
# READ.
#   EXPOSED: held_w 1 before the cut; the path cut was the map's active one; the map lost it during the watch (its
#     state read from multipath -ll).  Otherwise RESULT: VACUOUS (why= names which).
#   control PASS (exposed): held_w reached 2 or more during the watch: the ordinary write was requeued onto the
#     surviving path while its first copy was still held in the target -- the defect, made visible.
#   fix PASS (exposed): held_w stayed at 1 through the watch (one copy), the run stopped on the failed passthrough
#     write ('its outcome unknown; nothing more is written') before the release, and the mark stayed set.
#   ABORT: an instrument or a precondition failed.
# Env: TOOLSET (required, scripts/freeze_tools.sh), ARM=control|fix (default fix), HOLD_MS (default 600000: the
#   delay is released by hand), CLAIM_HOLD_S (default 20), WATCH_S (default 30: the shipped settings' failover is at
#   most 7 s, NOP-Out 2 + its answer 2 + replacement 2 + one checker interval; the rest is margin for the requeue).
# Bound (derived): power-up of two VMs 102 (+240 host-load lock wait) + T's device and LUN 60 + V's login 90 + the
#   settings and the login again 90 + tool copy 40 + mkfs 120 + geometry 30 + settle 60 + chk -n 60 + patch 30 +
#   chk -n 60 + split 60 + launch 30 + the claim hold's wait 60 + the held write's wait 50 + the cut 20 + the watch
#   30 + its reads 20 + the cut lifted 20 + release 60 + the run's end 120 + two reads 60 + teardown 240 = 1512 s
#   (1752 with the lock wait).  Line bound 1752 s.
set -u
LABEL=${1:?label}
HERE="$(cd "$(dirname "$0")/.." && pwd)"
cd "$HERE" || exit 2
TREE=$(basename "$PWD")
NODES=${MXFS_POOL_NODES:-${MXFS_NODE_LIST:-}}
V=${NODES%%,*}
T=$(echo "$NODES" | cut -d, -f2)
[ -n "$V" ] && [ -n "$T" ] && [ "$V" != "$T" ] || { echo "RESULT: ABORT label=$LABEL stage=nodes two pool nodes needed, the run node then the LIO target VM (got '$NODES')"; exit 2; }
TOOLSET=${TOOLSET:?TOOLSET: the frozen tool set (/mxfs/evidence/tools/<label>)}
ARM=${ARM:-fix}
case "$ARM" in control|fix) ;; *) echo "RESULT: ABORT label=$LABEL stage=args ARM must be control or fix (got '$ARM')"; exit 2 ;; esac
HOLD_MS=${HOLD_MS:-600000}
CLAIM_HOLD_S=${CLAIM_HOLD_S:-20}
WATCH_S=${WATCH_S:-30}
TK=mxfstk
export MXFS_BENCH_TARGET=$T MXFS_BENCH_DEV=/dev/mapper/$TK MXFS_BENCH_BSNAME=$TK MXFS_BENCH_IQN=iqn.2026-12.mxfs.tk:lun0
export MXFS_BENCH_SERIAL=4d584653-544b-4c41-5445-4c554e303031 MXFS_BENCH_MPATH=1
IQN=$MXFS_BENCH_IQN
LIO=tools/lio_bench_target.sh
NT=/var/tmp/ocl_tools_$LABEL
VOUT=/var/tmp/ocl_run_$LABEL.out
OUT=/mxfs/evidence/$(date -u +%Y%m%dT%H%M%SZ)_ocl_$LABEL
mkdir -p "$OUT"
fails=0
. "$HERE/tests/lib/rig.sh"
. "$HERE/tests/lib/lap_wait_bound.sh"
s0=$(date +%s); el() { echo $(( $(date +%s) - s0 )); }
field() { grep -aoE "(^| )$2=[^ ]*" "$1" | head -1 | cut -d= -f2; }
poll() { local h=$1 b=$2 f=$3 re=$4 c=$5 i=0; while [ "$i" -lt "$b" ]; do rs 15 "$h" "$c" > "$f"; grep -qaE -- "$re" "$f" && return 0; sleep 2; i=$((i + 2)); done; return 1; }
CUTIP=""
teardown() {
    [ -n "$CUTIP" ] && rs 20 "$V" "iptables -D OUTPUT -d $CUTIP -p tcp --dport 3260 -j DROP; iptables -D INPUT -s $CUTIP -p tcp --sport 3260 -j DROP; echo UNCUT" > "$OUT/td_uncut.txt"
    $LIO delay-hold $TK 0 > "$OUT/td_release.txt" 2>&1
    $LIO logout-mpath "$V" > "$OUT/td_logout.txt" 2>&1
    MXFS_BENCH_INITIATORS="${VINIT:-none}" $LIO teardown > "$OUT/td_lio.txt" 2>&1
    $LIO delay-down $TK > "$OUT/td_delay.txt" 2>&1
}
abort() { echo "ABORT: $2"; teardown; echo "RESULT: ABORT label=$LABEL stage=$1 evidence=$OUT"; exit 2; }
READER="python3 /src/$TREE/tests/lib/offline_sector_read.py"
PATCH="python3 /src/$TREE/tools/xfs_block_patch.py"
dstat() { $LIO delay-stat $TK | grep -a '^DELAY_STAT' | head -1; }
heldw() { echo "$1" | grep -oE 'held_w=[0-9]+' | cut -d= -f2; }
echo "=== offline_copies_latewrite label=$LABEL arm=$ARM V=$V T=$T toolset=$TOOLSET hold_ms=$HOLD_MS watch_s=$WATCH_S $(date -u +%FT%TZ) ==="
( cd "$TOOLSET" && md5sum chk_mxfs mkfs_mxfs resize_mxfs ) > "$OUT/tools.md5" 2>&1 || { echo "RESULT: ABORT label=$LABEL stage=tools no frozen tool set at $TOOLSET"; exit 2; }

# 1. the rig, with the shipped multipath and iSCSI settings
lap_wait_bounded 102 $((102 + 240)) "$OUT/power.waits" scripts/lab_power.sh up "$V" "$T" < /dev/null > "$OUT/power.log" 2>&1 || abort power "power-up of $V,$T"
ensure_src_or_abort "$V"
VINIT=$(rs 15 "$V" "sed -n 's/^InitiatorName=//p' /etc/iscsi/initiatorname.iscsi" | grep -a '^iqn\.' | head -1)
[ -n "$VINIT" ] || abort rig "no initiator name on $V"
export MXFS_BENCH_INITIATORS=$VINIT
$LIO logout-mpath "$V" > "$OUT/pre_logout.txt" 2>&1
$LIO teardown > "$OUT/pre_teardown.txt" 2>&1
$LIO delay-down $TK > "$OUT/pre_delaydown.txt" 2>&1
$LIO delay-up $TK 1024 > "$OUT/delay_up.txt" 2>&1
grep -aq '^DELAY_UP ' "$OUT/delay_up.txt" || abort target "the delayed device on $T: $(tr '\n' ' ' < "$OUT/delay_up.txt" | cut -c1-200)"
$LIO setup > "$OUT/lio_setup.txt" 2>&1
grep -aq '^LIO_BENCH_OK ' "$OUT/lio_setup.txt" || abort target "the LUN on $T: $(tail -2 "$OUT/lio_setup.txt" | tr '\n' ' ' | cut -c1-200)"
tools/mpath_settings.sh multipath > "$OUT/mpath_conf_want.txt"
measure "$V" 20 "$OUT/mpath_conf_have.txt" '^CONF_END$' "V's multipath settings" "cat /etc/multipath/conf.d/mxfs.conf 2>/dev/null; echo CONF_END"
diff <(cat "$OUT/mpath_conf_want.txt") <(grep -av '^CONF_END$' "$OUT/mpath_conf_have.txt") > "$OUT/mpath_conf.diff" \
    || abort settings "V's /etc/multipath/conf.d/mxfs.conf is not tools/mpath_settings.sh multipath ($OUT/mpath_conf.diff)"
$LIO login-mpath "$V" > "$OUT/login.txt" 2>&1
[ "$(field "$OUT/login.txt" paths)" = 2 ] || abort login "no two-path map on $V: $(tr '\n' ' ' < "$OUT/login.txt" | cut -c1-200)"
ISET=$(tools/mpath_settings.sh iscsi | awk '{printf "iscsiadm -m node -T '"$IQN"' -o update -n %s -v %s; ", $1, $2}')
measure "$V" 90 "$OUT/relogin.txt" '^RELOGIN ' "the login again with the shipped iSCSI settings" \
    "m=\$(for d in /sys/block/dm-*; do [ \"\$(cut -c1-6 \$d/dm/uuid 2>/dev/null)\" = mpath- ] || continue; s=\$(ls \$d/slaves | head -1); [ \"\$(tr -d ' ' < /sys/block/\$s/device/model 2>/dev/null)\" = '$TK' ] && cat \$d/dm/name; done); [ -n \"\$m\" ] && timeout 20 multipath -f \$m; $ISET iscsiadm -m node -T $IQN --logout > /dev/null 2>&1; iscsiadm -m node -T $IQN --login > /dev/null 2>&1; udevadm settle -t 10; multipath -r > /dev/null 2>&1; udevadm settle -t 10; np=0; for i in \$(seq 20); do for d in /sys/block/dm-*; do [ \"\$(cut -c1-6 \$d/dm/uuid 2>/dev/null)\" = mpath- ] || continue; s=\$(ls \$d/slaves | head -1); [ \"\$(tr -d ' ' < /sys/block/\$s/device/model 2>/dev/null)\" = '$TK' ] || continue; m=\$(cat \$d/dm/name); np=\$(ls \$d/slaves | wc -l); done; [ \$np -ge 2 ] && break; sleep 0.5; done; echo RELOGIN map=\$m paths=\$np recovery_tmo=\$(cat /sys/class/iscsi_session/session*/recovery_tmo | sort -u | tr '\n' ,)"
[ "$(field "$OUT/relogin.txt" paths)" = 2 ] || abort relogin "no two-path map after the login again: $(cat "$OUT/relogin.txt")"
DEV=/dev/mapper/$(field "$OUT/relogin.txt" map)
measure "$V" 20 "$OUT/mpath_ll0.txt" '^LL_END$' "the map's path groups" "multipath -ll $DEV 2>&1; echo LL_END"
[ "$(grep -ac 'status=' "$OUT/mpath_ll0.txt")" = 2 ] || abort settings "the map is not two path groups of one path (failover): $(tr '\n' ' ' < "$OUT/mpath_ll0.txt" | cut -c1-240)"
measure "$V" 40 "$OUT/tools_v.txt" '^PUSHED=0' "the tool set's copy onto $V" \
    "mkdir -p $NT && cp -f $TOOLSET/chk_mxfs $TOOLSET/mkfs_mxfs $TOOLSET/resize_mxfs $NT/ && sync && cd $NT && md5sum chk_mxfs mkfs_mxfs resize_mxfs | sed 's/^/  /'; echo PUSHED=\$?"
diff <(awk '{print $1, $2}' "$OUT/tools.md5") <(grep -a '^  ' "$OUT/tools_v.txt" | awk '{print $1, $2}') > /dev/null || abort tools "$V does not hold the frozen tool set ($NT)"
echo "STAGE rig: $(cat "$OUT/delay_up.txt") | $(cat "$OUT/relogin.txt") dev=$DEV"

# 2. the volume, a repair for chk_mxfs to write
value_now_into mrc "$V" 130 "$OUT/mkfs.txt" '^MKFS_RC=[0-9]+$' "mkfs_mxfs on $V" "timeout 120 $NT/mkfs_mxfs -f $DEV > /var/tmp/ocl_mkfs_$LABEL.txt 2>&1; echo MKFS_RC=\$?"
[ "${mrc#MKFS_RC=}" = 0 ] || abort mkfs "mkfs_mxfs ended ${mrc#MKFS_RC=}"
measure "$V" 40 "$OUT/geom.txt" 'xfs_data_offset=' "the dry run's geometry" "timeout 30 $NT/resize_mxfs -n -v $DEV 2>&1; echo GEOM_RC=\$?"
OFF=$(sed -n 's/.*xfs_data_offset=\([0-9]*\).*/\1/p' "$OUT/geom.txt" | head -1)
LBSN=$(rs 15 "$V" "blockdev --getss $DEV" | tr -dc '0-9')
[ -n "$OFF" ] && [ -n "$LBSN" ] || abort geom "no xfs_data_offset or sector size"
value_now_into src "$V" 70 "$OUT/settle.txt" '^SETTLE_RC=[0-9]+$' "the settling chk_mxfs -y" "timeout 60 $NT/chk_mxfs -y $DEV > /dev/null 2>&1; echo SETTLE_RC=\$?"
case "${src#SETTLE_RC=}" in 0|1) ;; *) abort settle "the settling chk_mxfs -y ended ${src#SETTLE_RC=}" ;; esac
value_now_into c0 "$V" 70 "$OUT/chk0.txt" '^CHK_RC=[0-9]+$' "chk_mxfs -n before the patch" "timeout 60 $NT/chk_mxfs -n $DEV > /dev/null 2>&1; echo CHK_RC=\$?"
[ "${c0#CHK_RC=}" = 0 ] || abort chk "chk_mxfs -n before the patch ended ${c0#CHK_RC=}"
AGF=$((OFF + LBSN))
measure "$V" 40 "$OUT/patch.txt" '^PATCHED' "the AGF patch" "timeout 30 $PATCH $DEV $AGF $LBSN 216 52 4 -10 2>&1"
value_now_into c1 "$V" 70 "$OUT/chk1.txt" '^CHK_RC=[0-9]+$' "chk_mxfs -n after the patch" "timeout 60 $NT/chk_mxfs -n $DEV > /dev/null 2>&1; echo CHK_RC=\$?"
[ "${c1#CHK_RC=}" != 0 ] || abort patch "chk_mxfs -n finds nothing to repair after the AGF patch"

# 3. the delay under the AGF's sector and everything after it
$LIO delay-split $TK $((AGF / 512)) > "$OUT/split.txt" 2>&1
grep -aq '^DELAY_SPLIT ' "$OUT/split.txt" || abort split "$(tr '\n' ' ' < "$OUT/split.txt" | cut -c1-200)"
echo "STAGE volume: offset=$OFF sector=$LBSN agf_byte=$AGF $(grep -a '^PATCHED' "$OUT/patch.txt") chk_n_after=${c1#CHK_RC=}"

# 4. the run, held at its claim; the delay set; its first write held in the target
sb() { measure "$V" 30 "$OUT/sb_$1.txt" '^SB ip=[0-9]+ ' "the superblock sector ($1)" "timeout 20 $READER sb $DEV $OFF $LBSN"; }
cenv=""; [ "$ARM" = control ] && cenv="MXFS_OFF_SG_WRITES=0"
measure "$V" 30 "$OUT/run_launch.txt" '^LAUNCHED$' "the launch of chk_mxfs -y" \
    "rm -f $VOUT; nohup bash -c 'env $cenv MXFS_OFF_TEST_HOLD=claimed:$CLAIM_HOLD_S timeout 900 $NT/chk_mxfs -y -v $DEV; echo CHK_RC=\$?' > $VOUT 2>&1 < /dev/null & echo LAUNCHED"
poll "$V" 60 "$OUT/run_claimed.txt" '^CLAIMED=1' \
    "c=\$(grep -ac 'TEST HOLD at claimed for' $VOUT); e=\$(grep -ac '^CHK_RC=' $VOUT); echo CLAIMED=\$c ENDED=\$e" || abort hold "the run never reached its claim hold: $(rs 15 "$V" "tail -3 $VOUT" | tr '\n' ' ' | cut -c1-200)"
sb hold
$LIO delay-hold $TK "$HOLD_MS" > "$OUT/hold_set.txt" 2>&1
grep -aq '^DELAY_HOLD ' "$OUT/hold_set.txt" || abort hold "the delay could not be set: $(tr '\n' ' ' < "$OUT/hold_set.txt" | cut -c1-200)"
held=0; t=0
while [ "$t" -lt $((CLAIM_HOLD_S + 30)) ]; do
    d=$(dstat); echo "$d" >> "$OUT/dstat_prehold.txt"
    [ "$(heldw "$d")" -ge 1 ] 2>/dev/null && { held=1; break; }
    sleep 1; t=$((t + 1))
done
h0=$(heldw "$(tail -1 "$OUT/dstat_prehold.txt")")
echo "STAGE held: write_in_flight=$held held_w=$h0 sector=[$(grep -a '^SB ' "$OUT/sb_hold.txt")]"
if [ "$held" != 1 ] || [ "$h0" != 1 ]; then
    rs 20 "$V" "cat $VOUT" > "$OUT/run.txt"
    teardown
    echo "RESULT: VACUOUS label=$LABEL why=not-one-write-held-in-the-target held_w=${h0:-none} arm=$ARM evidence=$OUT"
    exit 3
fi

# 5. the active path's portal cut; held_w watched while the path fails over
measure "$V" 20 "$OUT/active.txt" '^ACTIVE ' "the map's active path and its portal" \
    "sd=\$(multipath -ll $DEV 2>/dev/null | awk '/status=active/{a=1; next} /status=/{a=0} a && match(\$0, /sd[a-z]+/){print substr(\$0, RSTART, RLENGTH); exit}'); s=\$(readlink -f /sys/block/\$sd/device | grep -o 'session[0-9]*' | head -1); echo ACTIVE sd=\$sd session=\$s ip=\$(cat /sys/class/iscsi_connection/connection\${s#session}:0/persistent_address 2>/dev/null)"
CUTSD=$(field "$OUT/active.txt" sd); ip=$(field "$OUT/active.txt" ip)
[ -n "$CUTSD" ] && [ -n "$ip" ] || abort active "no active path or portal: $(cat "$OUT/active.txt")"
measure "$V" 20 "$OUT/cut.txt" '^CUT ' "the cut of $ip" "iptables -I OUTPUT -d $ip -p tcp --dport 3260 -j DROP && iptables -I INPUT -s $ip -p tcp --sport 3260 -j DROP && echo CUT ip=$ip"
CUTIP=$ip
echo "STAGE cut: path=$CUTSD portal=$ip at $(date -u +%FT%T.%NZ)"
maxw=$h0; t=0
while [ "$t" -lt "$WATCH_S" ]; do
    d=$(dstat); echo "$(date -u +%T) $d" >> "$OUT/dstat_watch.txt"
    w=$(heldw "$d"); [ -n "$w" ] && [ "$w" -gt "$maxw" ] && maxw=$w
    sleep 1; t=$((t + 1))
done
measure "$V" 20 "$OUT/mpath_ll1.txt" '^LL_END$' "the map's paths after the watch" "multipath -ll $DEV 2>&1; echo LL_END"
lost=$(grep -a "$CUTSD" "$OUT/mpath_ll1.txt" | grep -acE 'failed|faulty')
measure "$V" 20 "$OUT/run_state.txt" '^RUN_STATE ' "the run's state after the watch" \
    "echo RUN_STATE ended=\$(grep -ac '^CHK_RC=' $VOUT) pt_failed=\$(grep -ac 'its outcome unknown; nothing more is written' $VOUT)"
echo "STAGE watched: ${WATCH_S}s max_held_w=$maxw cut_path_lost=$lost run=[$(grep -a '^RUN_STATE' "$OUT/run_state.txt")]"

# 6. the cut lifted, the delay released, the run's end
rs 20 "$V" "iptables -D OUTPUT -d $CUTIP -p tcp --dport 3260 -j DROP; iptables -D INPUT -s $CUTIP -p tcp --sport 3260 -j DROP; echo UNCUT" > "$OUT/uncut.txt"; CUTIP=""
$LIO delay-hold $TK 0 > "$OUT/release.txt" 2>&1
poll "$V" 120 "$OUT/run_end.txt" '^ENDED=1' "echo ENDED=\$(grep -ac '^CHK_RC=' $VOUT)"
rs 20 "$V" "cat $VOUT" > "$OUT/run.txt"
sb after
RRC=$(grep -ao '^CHK_RC=[0-9]*' "$OUT/run.txt" | tail -1 | cut -d= -f2)
teardown
ended_before=$(field "$OUT/run_state.txt" ended); ptf=$(field "$OUT/run_state.txt" pt_failed)
common="arm=$ARM held_w_before=$h0 max_held_w=$maxw cut_path=$CUTSD cut_path_lost=$lost ended_before_release=$ended_before pt_failed=$ptf run_rc=${RRC:-none} sb_hold=[$(grep -a '^SB ' "$OUT/sb_hold.txt" | sed 's/^SB //')] sb_after=[$(grep -a '^SB ' "$OUT/sb_after.txt" | sed 's/^SB //')] wall=$(el)s evidence=$OUT"
if [ "${lost:-0}" -lt 1 ]; then
    echo "RESULT: VACUOUS label=$LABEL why=cut-path-not-lost $common"; exit 3
fi
if [ "$ARM" = control ]; then
    ckge "control: a second copy of the held write reached the target after the path was lost" "$maxw" 2
    echo "RESULT: $( [ $fails = 0 ] && echo PASS || echo FAIL ) label=$LABEL control fails=$fails $common"
    [ $fails = 0 ]; exit $?
fi
ck "fix: one copy of the held write reached the target through the watch" "$maxw" 1
ck "fix: the run stopped on the failed passthrough write before the release" "$( [ "${ended_before:-0}" -ge 1 ] && [ "${ptf:-0}" -ge 1 ] && echo 1 || echo 0)" 1
ck "fix: the mark stayed set" "$(field "$OUT/sb_after.txt" ip)" "$(field "$OUT/sb_hold.txt" ip)"
echo "RESULT: $( [ $fails = 0 ] && echo PASS || echo FAIL ) label=$LABEL fix fails=$fails $common"
[ $fails = 0 ]
