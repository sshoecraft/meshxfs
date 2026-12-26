#!/bin/bash
# tests/mkfs_phase_probe.sh — where mkfs_mxfs spends its time on a pool node's device, region by region.
#
# WHY.  mkfs_mxfs takes 6.6-7.2 s on a 4K-native LUN against 0.2-0.3 s on 512e (mkfs_timing), which spends most of
# cluster_ops_timing's 10 s budget at 1/disk/caw/direct4k before its first mount (lapq_cng1).  run.sh keeps a row's
# RESULT line and not its other output, so the tool's own per-region times (MKFS_MXFS_PHASE_TIMES=1, one 'PHASE
# zero_region off= len= method= threads= zero_ms= verify_ms=' line per region) never reached the evidence when the
# row printed them (lapq_cng3).  This runs the tool directly on the first node of the queue's pool, after that
# configuration's prep has attached the device, and prints every PHASE line and the wall.
#
# Usage (from a lap queue with '#@pool 1' after a prep_cluster line): [PROBE_ENV="K=V ..."] [ROUNDS=2]
#   tests/mkfs_phase_probe.sh <label> [device, default /dev/sda]
# PROBE_ENV is passed to each mkfs run (e.g. "MKFS_MXFS_ZERO_THREADS=8"), PROBE_ARGS on its command line (e.g.
# "-L claim"); PHASE times are always on.
# Prints 'PROBE round=<r> wall_ms=<ms> rc=<rc>' and the round's PHASE lines; 'RESULT: PROBE label=... walls=...'.
#
# Which path the zeroing takes (D-1CAW4K-CLUSTER-OPS-TIMING-OVER-10S-WITH-A-5S-MOUNT-GAP Q1): once, the device's
# queue limits as the guest's block layer sees them ('PROBE_QUEUE' write_zeroes_max_bytes, write_same_max_bytes,
# discard_max_bytes, logical/physical block size, the sd driver's provisioning_mode and max_write_same_blocks), and per
# round the bytes the guest's NICs sent and the device's written sectors during the mkfs ('PROBE_IO tx_bytes=
# dev_wr_sectors='): a zeroing the target offloads (WRITE SAME carries one block) sends almost nothing; zeros sent as
# data send the region's bytes.
# Bound: ROUNDS x (the tool's 10 s row budget + 20 s of ssh and unmount) + 10 s for the limits -- the caller's queue
# line carries it.
set -u
LABEL=${1:?label}; DEV=${2:-/dev/sda}; ROUNDS=${ROUNDS:-2}
REPO=$(cd "$(dirname "$0")/.." && pwd)
cd "$REPO" || exit 2
. tools/mxfs_lab.sh
N=${MXFS_NODE_LIST%%,*}
[ -n "$N" ] || { echo "RESULT: INVALID no pool node (run from a lap queue with #@pool)"; exit 2; }
SSH=tools/mxfs_sshpass.sh
walls=""
B=$(basename "$(readlink -f "$DEV")")
timeout 10 "$SSH" "$(lab_addr "$N")" "b=\$(basename \$(readlink -f $DEV)); q=/sys/block/\$b/queue; s=\$(ls -d /sys/block/\$b/device/scsi_disk/* 2>/dev/null | head -1); echo PROBE_QUEUE dev=\$b write_zeroes_max_bytes=\$(cat \$q/write_zeroes_max_bytes 2>/dev/null) write_same_max_bytes=\$(cat \$q/write_same_max_bytes 2>/dev/null) discard_max_bytes=\$(cat \$q/discard_max_bytes 2>/dev/null) logical_block_size=\$(cat \$q/logical_block_size) physical_block_size=\$(cat \$q/physical_block_size) provisioning_mode=\$(cat \$s/provisioning_mode 2>/dev/null) max_write_same_blocks=\$(cat \$s/max_write_same_blocks 2>/dev/null) zeroing_mode=\$(cat \$s/zeroing_mode 2>/dev/null)" < /dev/null 2>&1 | grep -a '^PROBE_QUEUE'
# sums every NIC's tx_bytes and reads the device's written-sectors field (/proc/diskstats field 10)
IOSNAP="t=0; for f in /sys/class/net/*/statistics/tx_bytes; do t=\$((t + \$(cat \$f))); done; w=\$(awk -v d=$B '\$3 == d {print \$10}' /proc/diskstats); echo \$t \$w"
for r in $(seq 1 "$ROUNDS"); do
    out=$(timeout 60 "$SSH" "$(lab_addr "$N")" "grep -q ' /mnt/shared ' /proc/mounts && timeout 30 umount /mnt/shared; read tx0 wr0 <<EOF
\$($IOSNAP)
EOF
t0=\$(date +%s%3N); env MKFS_MXFS_PHASE_TIMES=1 ${PROBE_ENV:-} /src/mxfs/tools/mkfs_mxfs -f ${PROBE_ARGS:-} $DEV > /tmp/mkfs_phase_probe.out 2>&1; rc=\$?; t1=\$(date +%s%3N); read tx1 wr1 <<EOF
\$($IOSNAP)
EOF
echo PROBE round=$r wall_ms=\$((t1 - t0)) rc=\$rc; echo PROBE_IO round=$r tx_bytes=\$((tx1 - tx0)) dev_wr_sectors=\$((wr1 - wr0)); grep -a 'PHASE\|FAIL\|error' /tmp/mkfs_phase_probe.out; rm -f /tmp/mkfs_phase_probe.out" < /dev/null 2>&1 | grep -av '^Warning\|Unauthorized\|^If you\|^$')
    echo "$out"
    walls="$walls $(echo "$out" | grep -o 'wall_ms=[0-9]*' | cut -d= -f2)"
done
echo "RESULT: PROBE label=$LABEL node=$N dev=$DEV env='${PROBE_ENV:-}' args='${PROBE_ARGS:-}' walls_ms=[${walls# }]"
