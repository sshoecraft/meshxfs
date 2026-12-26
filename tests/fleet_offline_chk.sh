#!/bin/bash
# tests/fleet_offline_chk.sh -- audit, cold, the volume a two-node lap queue left behind, then mount
# it again: both nodes unmount, tools/chk_mxfs -n reads the platter from node A, and both nodes mount
# the same volume again (tests/remount_node.sh) so the queue's later laps run on it.
#
# WHY.  run.sh's chk_clean formats a fresh volume, mounts it, writes a little and checks that: it
# says nothing about what the laps before it wrote.  A queue whose READ rules grade the laps' own
# volume (no free lost, no inode left on an AGI unlinked bucket once every node has unmounted
# cleanly) needs the check run on that volume, unformatted.
#
#   RESULT: CLEAN     chk_mxfs rc 0 and its orphan audit says 0 inodes on unlinked buckets
#   RESULT: UNLINKED  chk_mxfs rc 0 but inodes still on unlinked buckets after every node
#                     unmounted cleanly: an inactivation that never ran before the unmount
#   RESULT: ERRORS    chk_mxfs rc not 0 (its own lines say what; an orphan, allocated with nlink 0
#                     on no bucket, is space no node will ever reap)
#   RESULT: ABORT ... A has no mxfs mount, an unmount failed, or chk_mxfs printed no verdict
# The line also carries each node's remount result (remount_a=, remount_b=): a remount that did not
# PASS leaves the queue's later laps to ABORT on their own mount check.
#
# Usage: tests/fleet_offline_chk.sh <node-A> <node-B> <label>
# Bound, derived: the device read (20 s) + two unmounts (each capped at 25 s, ~1 s healthy) +
# chk_mxfs -n (capped at 120 s; tens of seconds on the rig's LUN) + two remounts (tests/remount_node.sh
# derives 85 s each, ~5 s healthy): ~60 s typical, 335 s at every cap; a queue line bounds it at 400 s.
# Evidence: /mxfs/evidence/offline_chk/<UTC stamp>_<label>/
# Exit: 0 CLEAN, 1 UNLINKED or ERRORS, 2 ABORT.
set -u
A=${1:?node A}
B=${2:?node B}
LABEL=${3:?label}
cd "$(dirname "$0")/.." || exit 2
REPO=$PWD
SSH="$REPO/tools/mxfs_sshpass.sh"
NR=/src/$(basename "$REPO")
MNT=/mnt/shared
OUT="/mxfs/evidence/offline_chk/$(date -u +%Y%m%dT%H%M%SZ)_$LABEL"
mkdir -p "$OUT" || { echo "RESULT: ABORT no evidence directory"; exit 2; }

on() {  # <host> <timeout> <cmd>
    timeout "$2" "$SSH" "$1" "$3" </dev/null 2>/dev/null | grep -avE '^Warning:|^Unauthorized|^If you'
    return "${PIPESTATUS[0]}"
}

dev=$(on "$A" 20 "awk '\$2 == \"$MNT\" && \$3 == \"mxfs\" {print \$1; exit}' /proc/mounts")
[ -n "$dev" ] || { echo "RESULT: ABORT $A has no mxfs mount on $MNT evidence=$OUT"; exit 2; }
echo "OFFCHK_DEV A=$A B=$B dev=$dev srcversion=$(on "$A" 20 "cat /sys/module/mxfs/srcversion")" | tee "$OUT/dev.txt"

on "$B" 30 "timeout 25 umount $MNT; echo urc=\$?" > "$OUT/umount_$B.txt"
on "$A" 30 "timeout 25 umount $MNT; echo urc=\$?" > "$OUT/umount_$A.txt"
if ! grep -q '^urc=0$' "$OUT/umount_$B.txt" || ! grep -q '^urc=0$' "$OUT/umount_$A.txt"; then
    echo "RESULT: ABORT an unmount failed: $B[$(tr '\n' ' ' < "$OUT/umount_$B.txt")] $A[$(tr '\n' ' ' < "$OUT/umount_$A.txt")] evidence=$OUT"
    exit 2
fi

on "$A" 130 "timeout 120 $NR/tools/chk_mxfs -n $dev; echo CHKRC=\$?" > "$OUT/chk.txt"
crc=$(grep -ao '^CHKRC=[0-9]*' "$OUT/chk.txt" | cut -d= -f2)
zomb=$(grep -ao 'allocated inodes, [0-9]* on unlinked buckets' "$OUT/chk.txt" | grep -o ', [0-9]*' | tr -dc '0-9')
errline=$(grep -a '^ERRORS  (' "$OUT/chk.txt" | head -1)

MXFS_DEV=$dev MXFS_NODE_LIST="$A,$B" tests/remount_node.sh "$LABEL" "$A" > "$OUT/remount_$A.txt" 2>&1
MXFS_DEV=$dev MXFS_NODE_LIST="$A,$B" tests/remount_node.sh "$LABEL" "$B" > "$OUT/remount_$B.txt" 2>&1
ra=$(grep -ao '^RESULT: [A-Z]*' "$OUT/remount_$A.txt" | tail -1 | cut -d' ' -f2)
rb=$(grep -ao '^RESULT: [A-Z]*' "$OUT/remount_$B.txt" | tail -1 | cut -d' ' -f2)

tail="chk_rc=${crc:-none} unlinked=${zomb:-none} remount_a=${ra:-none} remount_b=${rb:-none} dev=$dev evidence=$OUT"
if [ -z "$crc" ]; then
    echo "RESULT: ABORT chk_mxfs printed no verdict $tail"; exit 2
elif [ "$crc" != 0 ]; then
    echo "RESULT: ERRORS ${errline:+[$errline] }$tail"; exit 1
elif [ -z "$zomb" ]; then
    echo "RESULT: ABORT chk_mxfs rc 0 without its orphan audit line $tail"; exit 2
elif [ "$zomb" != 0 ]; then
    echo "RESULT: UNLINKED $tail"; exit 1
fi
echo "RESULT: CLEAN $tail"
exit 0
