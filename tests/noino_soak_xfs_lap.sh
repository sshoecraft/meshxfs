#!/bin/bash
# tests/noino_soak_xfs_lap.sh <configuration>
#
# The native-XFS arm of D-2TCP-NOINO-SOAK-OPS-STALL-OVER-30S-WITH-LOCK-TIMEOUTS-ON-THE-SHARED-DIR's deciding
# measurement (director ruling 2026-11-18T22:13Z, queue lapq_nxm1).  Under the host write storm
# (tests/with_host_load.sh HOSTLOAD_SHAPE=32:1024:1024:write:450) the MXFS reproducer, tests/noino_reclaim_lap.sh,
# stalled file operations past 30 s in 3 of 3 laps and in none of 3 quiet ones.  The question this lap answers is
# not what inside MXFS stalls but whether this drive, under that load, serves ANY filesystem inside the bar: the
# project's yardstick for a workload is native XFS on the same hardware, here applied to the stall bar.
#
# THE SAME LUN.  The lap first runs the very prep the MXFS arm runs (run.sh <configuration> --pool prep_cluster,
# MXFS_FORCE_PREP=1), so the pool binds the same LUN the same way and the device path is read from the MXFS mount
# itself.  Then both nodes unmount and unload mxfs, the LUN's SCSI persistent reservation is cleared (as run.sh's
# xfs prep does: a reservation left by the cluster makes mkfs.xfs fail 'Device or resource busy'), and on node A
# alone: mkfs.xfs -f -K on that device and a plain mount.  -K (no discard): the LUN is a file on the lab host, and a
# discard would punch the image's extents out, so the XFS arm would write into freshly allocated host blocks the
# MXFS arm never sees (the MXFS arm's mkfs_mxfs does not discard).
#
# REFORMATTING BETWEEN ARMS.  This lap overwrites the MXFS envelope with mkfs.xfs (and checks blkid -p reads xfs and
# the mount's type is xfs before the soak); the MXFS arm's own prep runs mkfs_mxfs on the device and mounts mxfs
# (and its chk_mxfs at the end reads the envelope), so neither arm can run over the other's format.  The lap leaves
# the device unmounted and mxfs unloaded on both nodes; the next prep loads it again.
#
# THE WORKLOAD.  integrity/node/stampio.py's soak, exactly as the MXFS arm runs it: soak-init (node 1) on the shared
# directory, then the A and B streams (--node 1 and --node 2: names create+write+fsync / rename over 64 shared names
# / unlink / read / list, and the counter under a POSIX lock with its write+fsync) as TWO processes on node A for
# SECS seconds with --stall-s from data/release_policy.json, so a stall prints the same 'STALL ... took N s (limit
# 30 s)' line.  What differs from the MXFS arm: one node runs both streams (XFS is not a cluster filesystem), so the
# shared directory and the lock are contended between two processes on one kernel instead of two nodes; and node B
# is idle.  Afterwards verify-soak (after dropped caches) on A, both ledgers.
#
# THE INSTRUMENT BOTH ARMS SHARE.  tests/lib/lun_latency_probe.sh on node A for the soak's window (the MXFS arm runs
# it with LATPROBE=1 on both nodes): the block layer's own per-I/O latency of the device every 2 s, read-only.
#
# Under tests/with_host_load.sh LOAD=1 the load starts when this lap touches HOSTLOAD_START_MARK, just before the
# soak, after the prep and its host preflight.
#
#   RESULT: PASS    both streams finished, no STALL line, every integrity count 0 (missing, torn, stale, foreign,
#                   future, unwritten, gone, error), verify-soak clean, xfs_repair -n rc 0, no BUG/Oops/shutdown
#   RESULT: STALL   as PASS but with STALL lines (counted, the operations and walls printed)
#   RESULT: FAIL    an integrity count, verify-soak, xfs_repair or a kernel fault line (the reasons follow)
#   RESULT: INVALID the lap could not measure (prep, unload, mkfs, mount, a soak that did not start)
# Exit: 0 PASS, 1 STALL or FAIL, 3 the prep failed, 4 INVALID, 2 usage.
#
# Bound for a lap queue line (derived, each step's own bound): run.sh's prep_cluster budget 300 s; two unmounts
# 2 x 40 s and two unloads 2 x 30 s; PR clear, mkfs and mount 120 s; the follower and mark 20 s; soak-init 60 s; the
# probe's start 20 s; the soak SECS + 120 s; the probe's stop and pull 20 + 3 + 30 s; dropped caches 60 s;
# verify-soak 120 s; the end mark 20 s and the kernel-log pull 60 s; the unmount 40 s; xfs_repair -n 130 s.
# 300 + 140 + 120 + 20 + 60 + 20 + 120 + 53 + 60 + 120 + 80 + 40 + 130 = 1263 s + SECS (SECS=600: 1863 s).
set -u
CONFIG=${1:-}
[ -n "$CONFIG" ] || { echo "RESULT: INVALID usage: $0 <configuration> (its two nodes are the pool's, MXFS_POOL_NODES)"; exit 2; }
[ -n "${MXFS_POOL_NODES:-}" ] || { echo "RESULT: INVALID no pool nodes: run it from a lap queue with '#@pool 2' (tests/lap_queue.sh)"; exit 2; }
cd "$(dirname "$0")/.." || exit 2
IFS=, read -r A B extra <<<"$MXFS_POOL_NODES"
[ -n "$A" ] && [ -n "$B" ] && [ -z "${extra:-}" ] || { echo "RESULT: INVALID the pool handed [$MXFS_POOL_NODES], not two nodes"; exit 2; }
AA=$(tools/mxfs_lab.sh addr "$A") && BA=$(tools/mxfs_lab.sh addr "$B") || { echo "RESULT: INVALID no address for $A or $B"; exit 2; }
eval "$(python3 tools/configuration.py shell "$CONFIG")" || { echo "RESULT: INVALID not a configuration: $CONFIG"; exit 2; }
[ "$CFG_NODES" = 2 ] || { echo "RESULT: INVALID $CONFIG is not a 2-node configuration"; exit 2; }
SECS=${SECS:-600}
case $SECS in ''|*[!0-9]*|0) echo "RESULT: INVALID SECS must be a positive whole number of seconds: $SECS"; exit 2 ;; esac
STALL=$(python3 -c "import json; print(json.load(open('data/release_policy.json'))['stall_limit_s'])") \
    || { echo "RESULT: INVALID no stall_limit_s in data/release_policy.json"; exit 2; }
MNT=${MXFS_MNT:-/mnt/shared}
SSH=tools/mxfs_sshpass.sh
ST="python3 /src/mxfs/integrity/node/stampio.py"
stamp=$(date -u +%Y%m%dT%H%M%SZ)
EV="/mxfs/evidence/noino_xfs/${stamp}_${CONFIG//\//-}_${A}-${B}"
mkdir -p "$EV" || { echo "RESULT: INVALID cannot make $EV"; exit 2; }
MARK="NXS-$stamp-$$"
KL=/root/nxs_$stamp.kmsg
LATP=/root/nxs_$stamp.latp
DIR="$MNT/nxs_$stamp"
RUN="nxs-$stamp"
echo "NXS_LAP_START config=$CONFIG secs=$SECS stall_s=$STALL A=$A B=$B evidence=$EV $(date -u +%FT%TZ)"

rcmd() {  # <addr> <seconds> <outfile> <command>: one remote command, its capture kept
    timeout "$2" "$SSH" "$1" "$4" < /dev/null > "$3" 2>&1
}
nxs() {  # <file>: the lap's own lines
    grep -a '^NXS_' "$1" | tr '\n' ' ' | sed 's/ $//'
}
XFS_MOUNTED=0
cleanup() {  # never leave the device mounted for the next lap's prep
    [ "$XFS_MOUNTED" = 1 ] && rcmd "$AA" 40 "$EV/umount_cleanup.txt" "timeout 35 umount $MNT; echo NXS_UMOUNT_RC=\$?"
    rcmd "$AA" 20 /dev/null "touch $LATP.stop; kill \$(cat $KL.pid 2>/dev/null) 2>/dev/null"
}
trap cleanup EXIT

# 1. the MXFS arm's own prep binds the pool's LUN; the device is read from the mxfs mount
MXFS_FORCE_PREP=1 ./run.sh "$CONFIG" --pool prep_cluster < /dev/null > "$EV/prep.log" 2>&1
prep_rc=$?
tail -3 "$EV/prep.log"
[ "$prep_rc" = 0 ] || { echo "RESULT: INVALID prep failed (rc=$prep_rc)"; exit 3; }
WWID=$(grep -a -o 'PREP LUN identity: wwid=[^ ]*' "$EV/prep.log" | tail -1 | cut -d= -f2)
rcmd "$AA" 20 "$EV/dev_A.txt" "echo NXS_DEV=\$(findmnt -n -o SOURCE $MNT) fstype=\$(findmnt -n -o FSTYPE $MNT) srcversion=\$(cat /sys/module/mxfs/srcversion 2>/dev/null)"
DEV=$(grep -a -o '^NXS_DEV=/[^ ]*' "$EV/dev_A.txt" | head -1 | cut -d= -f2)
grep -aq 'fstype=mxfs' "$EV/dev_A.txt" && [ -n "$DEV" ] || { echo "RESULT: INVALID no mxfs mount on $A after the prep: $(nxs "$EV/dev_A.txt")"; exit 4; }
echo "NXS_LUN wwid=${WWID:-unknown} dev=$DEV prep_module=$(grep -a -o 'srcversion=[^ ]*' "$EV/dev_A.txt" | head -1)"

# 2. mxfs off the device on both nodes
for n in B A; do
    addr=$AA; [ "$n" = B ] && addr=$BA
    rcmd "$addr" 40 "$EV/mxfs_umount_$n.txt" "timeout 35 umount $MNT; echo NXS_MXFS_UMOUNT_RC=\$?"
done
for n in A B; do
    addr=$AA; [ "$n" = B ] && addr=$BA
    rcmd "$addr" 30 "$EV/rmmod_$n.txt" "timeout 25 rmmod mxfs; echo NXS_RMMOD_RC=\$? left=\$(grep -c '^mxfs ' /proc/modules) mounted=\$(grep -c ' $MNT ' /proc/mounts)"
    grep -aq 'left=0 mounted=0' "$EV/rmmod_$n.txt" || { echo "RESULT: INVALID mxfs still loaded or mounted on $n: $(nxs "$EV/mxfs_umount_$n.txt") $(nxs "$EV/rmmod_$n.txt")"; exit 4; }
done
echo "NXS_UNLOADED A: $(nxs "$EV/mxfs_umount_A.txt") $(nxs "$EV/rmmod_A.txt") B: $(nxs "$EV/mxfs_umount_B.txt") $(nxs "$EV/rmmod_B.txt")"

# 3. native XFS on the same device, node A only
rcmd "$AA" 120 "$EV/mkfs.txt" "
    command -v sg_persist > /dev/null 2>&1 && {
        sg_persist --out --register-ignore --param-sark=0x5eed $DEV > /dev/null 2>&1
        sg_persist --out --clear --param-rk=0x5eed $DEV > /dev/null 2>&1
        echo NXS_PR_CLEARED
    }
    timeout 90 mkfs.xfs -f -K $DEV > /root/nxs_mkfs.log 2>&1 && echo NXS_MKFS_OK
    echo NXS_BLKID=\$(blkid -p -o value -s TYPE $DEV)
    mount -t xfs $DEV $MNT && echo NXS_MOUNT_OK
    echo NXS_FSTYPE=\$(findmnt -n -o FSTYPE $MNT)
    head -4 /root/nxs_mkfs.log | tr '\n' ' '"
echo "NXS_MKFS $(nxs "$EV/mkfs.txt")"
grep -aq '^NXS_MOUNT_OK' "$EV/mkfs.txt" && XFS_MOUNTED=1
grep -aq '^NXS_MKFS_OK' "$EV/mkfs.txt" && grep -aq '^NXS_BLKID=xfs' "$EV/mkfs.txt" && grep -aq '^NXS_FSTYPE=xfs' "$EV/mkfs.txt" \
    || { echo "RESULT: INVALID native XFS not formed and mounted on $DEV: $(tail -3 "$EV/mkfs.txt" | tr '\n' ' ')"; exit 4; }

# 4. kernel-log follower and mark on A
rcmd "$AA" 20 "$EV/follow_A.txt" "rm -f $KL $KL.pid; nohup setsid sh -c 'echo \$\$ > $KL.pid; exec cat /dev/kmsg > $KL' > /dev/null 2>&1 < /dev/null & sleep 1; echo '$MARK' > /dev/kmsg; echo NXS_FOLLOW pid=\$(cat $KL.pid 2>/dev/null)"
grep -aq '^NXS_FOLLOW pid=[0-9]' "$EV/follow_A.txt" || { echo "RESULT: INVALID no kernel-log follower on A: $(tail -1 "$EV/follow_A.txt")"; exit 4; }

# 5. the soak
rcmd "$AA" 60 "$EV/soak_init.txt" "$ST soak-init --dir $DIR --node 1 --run $RUN"
grep -aq '^SOAK_INIT_DONE' "$EV/soak_init.txt" || { echo "RESULT: INVALID soak-init on A: $(tail -2 "$EV/soak_init.txt" | tr '\n' ' ')"; exit 4; }
[ -n "${HOSTLOAD_START_MARK:-}" ] && { : > "$HOSTLOAD_START_MARK"; echo "NXS_HOSTLOAD_MARK touched $(date -u +%FT%TZ)"; }
rcmd "$AA" 20 "$EV/latp_start_A.txt" "rm -f $LATP $LATP.stop; nohup setsid bash /src/mxfs/tests/lib/lun_latency_probe.sh $DEV $LATP 2 $LATP.stop $((SECS + 240)) > /dev/null 2>&1 < /dev/null & sleep 1; head -1 $LATP"
echo "NXS_LATP_START A: $(grep -a -m1 '^LATP_' "$EV/latp_start_A.txt" | cut -c1-200)"
echo "NXS_SOAK_START $(date -u +%FT%TZ) secs=$SECS"
pids=()
for n in A B; do
    id=1; [ "$n" = B ] && id=2
    # both streams on node A; stderr apart: a writer that dies prints no tally, only a traceback
    ( timeout $((SECS + 120)) "$SSH" "$AA" "$ST soak --dir $DIR --node $id --run $RUN --seconds $SECS --stall-s $STALL; echo NXS_SOAK_RC=\$?" < /dev/null > "$EV/soak_$n.txt" 2> "$EV/soak_$n.err"; echo "NXS_SOAK_SSH_RC=$?" >> "$EV/soak_$n.txt" ) &
    pids+=($!)
done
for p in "${pids[@]}"; do wait "$p"; done
echo "NXS_SOAK_END $(date -u +%FT%TZ)"
rcmd "$AA" 20 "$EV/latp_stop_A.txt" "touch $LATP.stop"
sleep 3
rcmd "$AA" 30 "$EV/latp_A.txt" "cat $LATP; rm -f $LATP $LATP.stop"
echo "NXS_LATP A: $(tests/lib/latp_summary.sh "$EV/latp_A.txt" 2)"
for n in A B; do
    echo "NXS_SOAK $n: $(grep -a -E '^SOAK_DONE|^INTEG_SOAK_NAMES|^INTEG_SOAK_COUNTER|^NXS_SOAK' "$EV/soak_$n.txt" | tr '\n' ' ' | cut -c1-600)"
    grep -a '^SLOWEST ' "$EV/soak_$n.txt" | sed "s/^/NXS_SLOWEST $n: /" | cut -c1-300
    grep -a '^STALL ' "$EV/soak_$n.txt" | sed "s/^/NXS_STALL $n: /" | cut -c1-300
done

# 6. verify what the soak left, after dropping caches
rcmd "$AA" 60 "$EV/drop_A.txt" "sync; echo 3 > /proc/sys/vm/drop_caches; echo NXS_DROP_OK"
rcmd "$AA" 120 "$EV/verify_A.txt" "$ST verify-soak --dir $DIR --run $RUN $EV/soak_A.txt $EV/soak_B.txt; echo NXS_VERIFY_RC=\$?"
echo "NXS_VERIFY A: $(grep -a -E '^INTEG_SOAK |^NXS_VERIFY_RC' "$EV/verify_A.txt" | tr '\n' ' ')"
grep -a '^PROBLEM' "$EV/verify_A.txt" | head -4 | sed 's/^/    /'

# 7. the kernel log from the mark; the unmount; the XFS checker (native XFS on a plain XFS LUN: the right tool here)
rcmd "$AA" 20 "$EV/end_A.txt" "echo '$MARK-END' > /dev/kmsg; echo NXS_END_OK"
sleep 1
rcmd "$AA" 60 "$EV/kmsg_A.txt" "kill \$(cat $KL.pid) 2>/dev/null; awk '/$MARK\$/{f=1} f' $KL; rm -f $KL $KL.pid"
grep -aq "$MARK-END" "$EV/kmsg_A.txt" || { echo "RESULT: INVALID the kernel log lacks the end mark (evidence=$EV)"; exit 4; }
rcmd "$AA" 40 "$EV/umount_A.txt" "timeout 35 umount $MNT; echo NXS_UMOUNT_RC=\$?"
grep -aq '^NXS_UMOUNT_RC=0' "$EV/umount_A.txt" && XFS_MOUNTED=0
rcmd "$AA" 130 "$EV/repair.txt" "timeout 120 xfs_repair -n $DEV > /root/nxs_repair.log 2>&1; echo NXS_REPAIR_RC=\$?; tail -3 /root/nxs_repair.log"
REPAIR_RC=$(grep -a -o '^NXS_REPAIR_RC=[0-9]*' "$EV/repair.txt" | cut -d= -f2)
echo "NXS_UMOUNT $(nxs "$EV/umount_A.txt") NXS_REPAIR rc=${REPAIR_RC:-none}"

# hung-task lines per task (a 'blocked for more than' line is counted, not graded: the load makes the guest's own
# root journal log them; a task on the LUN among them is printed first), and every kernel fault line
BLOCKED=$(grep -a -o 'task [^ ]* blocked for more than [0-9]* seconds' "$EV/kmsg_A.txt" | awk '{print $2}' | sort | uniq -c | awk '{printf "%s%s=%d", (n++ ? "," : ""), $2, $1}')
FAULTS=$(grep -a -c -E 'BUG:|Oops|Shutting down filesystem|Corruption of in-memory data|xfs_do_force_shutdown' "$EV/kmsg_A.txt")
echo "NXS_KMSG A: blocked=[${BLOCKED}] faults=$FAULTS"

fail=""; stalls=0
for n in A B; do
    grep -aq '^SOAK_DONE' "$EV/soak_$n.txt" || { fail="$fail soak stream $n did not finish;"; continue; }
    for t in INTEG_SOAK_NAMES INTEG_SOAK_COUNTER; do
        line=$(grep -a "^$t " "$EV/soak_$n.txt" | tail -1)
        if [ -z "$line" ] || grep -qE ' (missing|torn|stale|foreign|future|unwritten|gone|error)=[1-9]' <<<"$line"; then
            fail="$fail $t stream $n: ${line:-no tally};"
        fi
    done
    stalls=$(( stalls + $(grep -a -c '^STALL ' "$EV/soak_$n.txt") ))
done
vline=$(grep -a '^INTEG_SOAK ' "$EV/verify_A.txt" | tail -1)
if [ -z "$vline" ] || grep -qE ' (missing|torn|stale|foreign|future|gone|error|unrenamed)=[1-9]' <<<"$vline"; then
    fail="$fail verify-soak: ${vline:-no tally};"
fi
[ "${REPAIR_RC:-none}" = 0 ] || fail="$fail xfs_repair -n rc=${REPAIR_RC:-none};"
[ "$FAULTS" = 0 ] || fail="$fail kernel fault lines=$FAULTS;"
SUMMARY="fs=xfs dev=$DEV wwid=${WWID:-unknown} stalls=$stalls repair_rc=${REPAIR_RC:-none} blocked=[${BLOCKED}]"
if [ -n "$fail" ]; then
    echo "RESULT: FAIL$fail $SUMMARY evidence=$EV"; exit 1
fi
if [ "$stalls" -gt 0 ]; then
    echo "RESULT: STALL $SUMMARY evidence=$EV"; exit 1
fi
echo "RESULT: PASS $SUMMARY evidence=$EV"
exit 0
