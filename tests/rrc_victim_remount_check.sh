#!/bin/bash
# tests/rrc_victim_remount_check.sh <configuration> pool — after a tests/net_partition_minority_lap.sh lap, before the
# next lap's prep: the cut node X (the pool's first node) remounts its own slice, its recovery is read from its kernel log,
# every node unmounts, and tools/chk_mxfs -v checks the volume cold.
#
# WHY.  fr_skip_clear_stale (xfs/xfs_log_recover.c) makes a foreign replay leave the victim's slice exactly as its crash
# left it and relies on the slice's next writer to clear the stale blocks before it appends.  The director's condition
# for the arm that sets it (D-3PLUS-NODE-SURVIVOR-STALL-OVER-30S-WHEN-THE-REPLAYERS-STORAGE-IS-SLOW, lapq_rrc7b4): every
# such lap ends with the victim's own remount replaying cleanly and a clean chk_mxfs -v, graded as pass conditions.
# The lap powers X back up but does not remount it, and the next lap's prep reformats the LUN, so this runs as the queue
# line right after the lap, with the lap's MXFS_EXTRA_MODARGS (every member must load the same switches).
#
# Steps: X = first node of MXFS_POOL_NODES; the newest net_partition_minority evidence directory for <configuration> is
# the lap's.  On X: insmod $MXFS_KO with the rig's arguments (mxfs_rig_modargs) and then $MXFS_EXTRA_MODARGS (if not loaded), a kmsg mark, mount -t mxfs (bound 120 s);
# X's kernel log from the mark is kept.  Then every pool node unmounts (bound 45 s each, in parallel) and chk_mxfs -v runs
# on X (bound 170 s).
# PASS: X's mount rc=0 and mounted; its recovery log carries its own slice's tail line (P309-LOGTAIL own|adopted) and no
#   line matching corruption, CRC, torn-record or log-recovery-failure patterns; every node unmounted; chk_mxfs -v rc=0.
# FAIL otherwise.  ABORT (exit 2) when a measurement did not cross (tests/lib/rig.sh).
# Bound for a queue line (derived): resolve + insmod 30 s + mount 120 s + the log 20 s + unmounts 60 s + chk 200 s +
#   captures 30 s = 460 s; 480 s.  A timeout IS a failure.
set -u
CONFIG=${1:-}; GROUP=${2:-}
[ -n "$CONFIG" ] && [ "$GROUP" = pool ] && [ -n "${MXFS_POOL_NODES:-}" ] || { echo "RVC_FAIL usage: $0 <configuration> pool, from a lap queue with '#@pool 4'"; exit 2; }
[ -n "${MXFS_KO:-}" ] || { echo "RVC_FAIL MXFS_KO is empty (the queue's pinned or built module)"; exit 2; }
cd "$(dirname "$0")/.." || exit 2
set -- ${MXFS_POOL_NODES//,/ }
X=$1; ALL="$*"
MNT=${MXFS_MNT:-/mnt/shared}
LAPDIR=$(ls -td /mxfs/evidence/net_partition_minority/*_${CONFIG//\//-}_pool 2>/dev/null | head -1)
[ -n "$LAPDIR" ] || { echo "RVC_FAIL no lap evidence directory for $CONFIG"; exit 2; }
OUT=$LAPDIR/victim_remount
mkdir -p "$OUT" || exit 2
LABEL=rvc-$(basename "$LAPDIR")
export MXFS_CONFIG=$CONFIG
. tests/lib/rig.sh
fails=0
# The rig's own load arguments first (target_cache_protected=1, the configuration's force_transport, this rig's
# retirement contract), as prep loads the module, then the lap's switches.  Without them the module refuses the
# clustered read-write mount (P-DOMAIN-REFUSED fua_disable=1 with target_cache_protected=0): lapq_rrc7b4's four checks
# all failed that way, mount rc 32, before X's slice was ever read, so they measured nothing.
# Dynamic debug on as prep loads it (dyndbg=+p, tests/setup/prep_node.sh): the tail line graded below,
# P309-LOGTAIL, is a pr_debug probe, so a load without it prints nothing and the check reads tail_own=0 on a
# clean replay (lapq_rrc8w2 line 4: mount rc 0, adopted replay, chk clean, no P309 line).
RIGARGS=$(mxfs_rig_modargs) || { echo "RVC_FAIL tests/lib/rig.sh mxfs_rig_modargs failed for $CONFIG"; exit 2; }
MARK="RVC-MARK-$(date -u +%Y%m%dT%H%M%SZ)"
echo "RVC_START lap=$LAPDIR x=$X nodes=[$ALL] rigargs=[$RIGARGS] modargs=[${MXFS_EXTRA_MODARGS:-}] ko=$MXFS_KO"
mxfs_dev_resolve "$X"; DEV=$MXFS_DEV_RESOLVED
[ -n "$DEV" ] || { echo "RESULT: ABORT label=$LABEL stage=dev evidence=$OUT"; exit 2; }
measure "$X" 160 "$OUT/mount_$X.txt" '^MOUNT_RC=' "X's remount of its own slice on $X" \
    "echo $MARK > /dev/kmsg; lsmod | grep -q '^mxfs ' || insmod $MXFS_KO dyndbg=+p $RIGARGS ${MXFS_EXTRA_MODARGS:-}; echo INSMOD_RC=\$?; c=/proc/dynamic_debug/control; [ -w \$c ] || c=/sys/kernel/debug/dynamic_debug/control; echo 'module mxfs +p' > \$c; echo DYNDBG_RC=\$?; timeout 120 mount -t mxfs $DEV $MNT; echo MOUNT_RC=\$?; mountpoint -q $MNT && echo MOUNTED || echo NOT_MOUNTED"
window_into "$OUT/kmsg_$X.txt" "$X" 20 "$MARK"
mrc=$(sed -n 's/^MOUNT_RC=//p' "$OUT/mount_$X.txt")
mounted=$(grep -c '^MOUNTED$' "$OUT/mount_$X.txt")
count_file_into tail_own "$OUT/kmsg_$X.txt" 'P309-LOGTAIL \(own\|adopted\)'
# 'torn' as a word with something after it ("torn record", "torn-", "latched TORN"), never the counter field
# "torn=0" that P-BOOT-SCAN-FROZEN prints on every clean boot scan (lapq_rrc8w2 line 6 read bad=2 from two of those).
BADPAT='Metadata corruption\|metadata I/O error\|log record CRC\|CRC mismatch\|torn [a-z]\|torn-\|TORN\|Corruption of in-memory\|log recovery failed\|failed to locate log tail\|xlog_recover.*error\|Internal error\|BUG: \|Oops'
count_file_into bad "$OUT/kmsg_$X.txt" "$BADPAT"
grep -a 'P309-LOGTAIL\|Starting recovery\|Ending recovery\|P-FR-CLEARSTALE\|claimed heartbeat slot' "$OUT/kmsg_$X.txt" | cut -c1-200 | head -8
grep -a "$BADPAT" "$OUT/kmsg_$X.txt" | cut -c1-200 | head -8
for n in $ALL; do
    ( measure "$n" 60 "$OUT/umount_$n.txt" '^umount_rc=' "the unmount of $n" "timeout 45 umount $MNT; echo umount_rc=\$? mounted=\$(grep -c ' $MNT mxfs ' /proc/mounts)" > "$OUT/umount_$n.status" 2>&1 ) &
done
wait
um=0
for n in $ALL; do
    grep -q '^RESULT: ABORT' "$OUT/umount_$n.status" && { cat "$OUT/umount_$n.status"; echo "RESULT: ABORT label=$LABEL stage=umount-$n evidence=$OUT"; exit 2; }
    [ "$(grep -ao 'mounted=[0-9]*' "$OUT/umount_$n.txt" | cut -d= -f2)" = 0 ] || um=$((um + 1))
done
chk_rc=unmount-failed
# chk_mxfs -v's whole output is kept in chk.txt: lapq_rrc8w2 line 11 read chk_rc=8 ('1 journal slice(s) not
# replayed: not a verdict') and the filtered lines it kept did not say which slice, after the node was gone.
if [ "$um" = 0 ]; then
    measure "$X" 200 "$OUT/chk.txt" '^chk_rc=' "chk_mxfs -v on $X" "timeout 170 /src/mxfs/tools/chk_mxfs -v $DEV > /tmp/rvc_chk.txt 2>&1; echo chk_rc=\$?; cat /tmp/rvc_chk.txt"
    chk_rc=$(sed -n 's/^chk_rc=//p' "$OUT/chk.txt")
fi
ck "X's remount rc=0" "$mrc" "0"
ck "X is mounted after its remount" "$mounted" "1"
ckge "X's recovery read its own slice's tail (P309-LOGTAIL own|adopted)" "$tail_own" 1
ck "no corruption / CRC / torn / log-recovery failure line in X's log" "$bad" "0"
ck "every node unmounted for the cold check" "$um" "0"
ck "chk_mxfs -v is clean" "$chk_rc" "0"
echo "RESULT: $([ "$fails" = 0 ] && echo PASS || echo FAIL) label=$LABEL x=$X mount_rc=$mrc tail_own=$tail_own bad=$bad unmount_failed=$um chk_rc=$chk_rc evidence=$OUT"
[ "$fails" = 0 ]
