#!/bin/bash
# tests/mpath/path_late_fenced_lap.sh — run tests/mpath/path_late_fenced.sh,
# which is not a board row, on a group run.sh has prepped, with the
# environment run.sh hands a host row: the group's nodes, the configuration,
# and the device the cluster is mounted from with its WWID.  The device is
# read from the victim's /proc/mounts, because a pool run's LUN is not
# /dev/mapper/mpatha on every group, and the WWID from node 1 the way run.sh
# reads it (tests/setup/dev_identity.sh).
#
# The module's pr_fill_register is printed from every node before the row, so
# a lap says which arm it ran (1: a late path registered while the key is
# still on another nexus, the default; 0: late paths taken offline, the
# control).
#
# Usage: tests/mpath/path_late_fenced_lap.sh <configuration> <group> <label>
#   tests/mpath/path_late_fenced_lap.sh 2/disk/caw/mpath g2b lf1
# Budget: the row's own derivation (its header), about 280 s at 2 nodes, plus
# 20 s for the reads here.
set -u
cd /src/mxfs || { echo "RESULT: ABORT label=${3:-} stage=setup reason=not-on-clyde"; exit 1; }
. tools/mxfs_lab.sh
CFG=$1 G=$2 L=$3
nodes=$(lab_group "$G") || { echo "RESULT: ABORT label=$L stage=group"; exit 1; }
list=$(tr ' ' ',' <<<"$nodes")
n=$(wc -w <<<"$nodes")
first=${list%%,*}
victim=${list##*,}
dev=$(timeout 20 tools/mxfs_sshpass.sh "$victim" "awk '\$2 == \"/mnt/shared\" && \$3 == \"mxfs\" {print \$1}' /proc/mounts | head -1" 2>/dev/null | grep -a '^/dev/' | tail -1)
[ -n "$dev" ] || { echo "RESULT: ABORT label=$L stage=device reason=no-mxfs-mount-on-$victim"; exit 1; }
wwid=$(timeout 20 tools/mxfs_sshpass.sh "$first" "echo $(base64 -w0 < tests/setup/dev_identity.sh) | base64 -d | sh -s '$dev'" 2>/dev/null \
       | grep -a '^IDENT ' | tail -1 | sed -n 's/.* wwid=\([^ ]*\).*/\1/p')
case "$wwid" in none) wwid="" ;; esac
for h in $nodes; do
    echo "INFO $h pr_fill_register=$(timeout 15 tools/mxfs_sshpass.sh "$h" 'cat /sys/module/mxfs/parameters/pr_fill_register; cat /sys/module/mxfs/srcversion' 2>/dev/null | grep -aE '^[0-9A-F]+$' | tr '\n' ' ')"
done
echo "INFO configuration=$CFG group=$G nodes=$list dev=$dev wwid=${wwid:-unknown}"
MXFS_NODES=$n MXFS_NODE_LIST=$list MXFS_CONFIG=$CFG MXFS_DEV=$dev MXFS_LUN_WWID=$wwid \
    MXFS_RUN_ID="$L-$G" timeout -k 5 300 bash tests/mpath/path_late_fenced.sh
