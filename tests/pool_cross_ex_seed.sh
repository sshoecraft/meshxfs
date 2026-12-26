#!/bin/bash
# tests/pool_cross_ex_seed.sh <label> — leave the LAST pool node holding EX grants on many inodes the FIRST node made.
#
# WHY.  D-4NETMESH-CLEAN-UNMOUNT-LEAVES-SLICE-ACTIVE-REMOUNT-REFUSED's two 2-node board failures needed the slower
# departing node to still have hundreds of releases outstanding at the end of its release-all (P-RELALL-ACKS
# pending_now=368 / 184), from EX grants the board's rows left it holding; a read-back working set leaves only PR
# grants, and the slower node had one release outstanding (lapq_cus6).  Here the first node creates NFILES empty files
# in one directory, then the last node changes the mode of every one of them: each chmod takes the inode's EX grant
# from the creator, so the last node unmounts holding NFILES EX grants on the creator's inodes.
#
# Run as a '#@pool 2' lap-queue line on a mounted pool.  NFILES (default 20000).  Prints per step its count and wall,
# and 'RESULT: PASS label=... files=N ex_node=<last> creator=<first>' or 'RESULT: FAIL ...' when a step fell short.
# Bound: two steps of NFILES metadata operations each, run on the nodes; the caller's queue line carries it.
set -u
LABEL=${1:?label}; NFILES=${NFILES:-20000}
REPO=$(cd "$(dirname "$0")/.." && pwd)
cd "$REPO" || exit 2
. tools/mxfs_lab.sh
SSH=tools/mxfs_sshpass.sh
FIRST=${MXFS_NODE_LIST%%,*}; LAST=${MXFS_NODE_LIST##*,}
[ -n "$FIRST" ] && [ "$FIRST" != "$LAST" ] || { echo "RESULT: INVALID label=$LABEL needs two pool nodes (MXFS_NODE_LIST=${MXFS_NODE_LIST:-})"; exit 2; }
MNT=/mnt/shared; DIR=$MNT/xex_$LABEL
on() { timeout "$2" "$SSH" "$(lab_addr "$1")" "$3" < /dev/null 2>&1 | grep -av '^Warning\|Unauthorized\|^If you\|^$'; }
r=$(on "$FIRST" 600 "grep -q ' $MNT mxfs ' /proc/mounts || { echo NOT_MOUNTED; exit 1; }; mkdir -p $DIR && cd $DIR || exit 1; t0=\$(date +%s%N); n=0; for i in \$(seq 1 $NFILES); do : > f\$i && n=\$((n+1)); done; sync; echo CREATED n=\$n ms=\$(( (\$(date +%s%N) - t0) / 1000000 ))")
echo "  $FIRST: $r"
created=$(echo "$r" | grep -o 'CREATED n=[0-9]*' | cut -d= -f2)
r2=$(on "$LAST" 900 "grep -q ' $MNT mxfs ' /proc/mounts || { echo NOT_MOUNTED; exit 1; }; cd $DIR || exit 1; t0=\$(date +%s%N); n=0; for i in \$(seq 1 $NFILES); do chmod 600 f\$i && n=\$((n+1)); done; echo CHMODDED n=\$n ms=\$(( (\$(date +%s%N) - t0) / 1000000 ))")
echo "  $LAST: $r2"
chm=$(echo "$r2" | grep -o 'CHMODDED n=[0-9]*' | cut -d= -f2)
if [ "${created:-0}" = "$NFILES" ] && [ "${chm:-0}" = "$NFILES" ]; then
    echo "RESULT: PASS label=$LABEL files=$NFILES ex_node=$LAST creator=$FIRST"
    exit 0
fi
echo "RESULT: FAIL label=$LABEL created=${created:-0} chmodded=${chm:-0} of $NFILES"
exit 1
