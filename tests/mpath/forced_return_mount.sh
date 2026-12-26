#!/bin/sh
# tests/mpath/forced_return_mount.sh — run ON A NODE by
# tests/mpath/forced_return_lap.sh: one bounded mount of the volume, bracketed by
# two marks in the node's kernel log, its result as one VMOUNT line.
#
#   forced_return_mount.sh <dev> <mnt> <bound_s> <outfile|-> [<mount options>]
#
# <outfile> is on the evidence share the node mounts at the same path as the
# host, so a mount started detached leaves its result where the lap reads it;
# '-' prints the line instead (a mount the lap waits for).
# The bound is the caller's and is the lap's derivation; a mount that outlasts
# it is ended (TERM, KILL 5 s later) and reads rc=124 or 137.
dev=$1; mnt=$2; b=$3; out=$4; opt=${5:-}
echo "FR-VMOUNT-START dev=$dev bound_s=$b" > /dev/kmsg
s=$(date +%s%3N)
if [ -n "$opt" ]; then
    timeout -k 5 "$b" mount -t mxfs -o "$opt" "$dev" "$mnt" 2> /run/forced_return_mount.err
else
    timeout -k 5 "$b" mount -t mxfs "$dev" "$mnt" 2> /run/forced_return_mount.err
fi
m=$?
e=$(date +%s%3N)
k=$(grep -c " $mnt mxfs " /proc/mounts)
echo "FR-VMOUNT-END rc=$m mounted=$k" > /dev/kmsg
line="VMOUNT rc=$m ms=$((e - s)) mounted=$k start_ms=$s end_ms=$e err=[$(tr '\n' ' ' < /run/forced_return_mount.err | cut -c1-160)]"
if [ "$out" = - ]; then echo "$line"; else echo "$line" > "$out"; fi
