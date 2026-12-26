#!/bin/bash
# Unmount the filesystem under test on every node, then mount it again, node 1 first, as the
# driver formed it (cmpbench.sh form_fs).  Runs on clyde, inside a workload.
#
#   wl/remount.sh <outdir> <mnt> <node>...
#
# A workload that reads on one node what another just wrote calls it between the two, so every
# node starts the read from the same cold state.  Dropping caches does not give that on a
# clustered filesystem: the writer keeps the locks it took, and the reader then has to take each
# one from it, at a pace set by the writer's lock hold times (2-node GFS2 tree-walk: find 2.2 s
# on the extracting node in one run, 7.8 s in the next).  Prints REMOUNT_OK, or REMOUNT_FAIL and
# exits 1; each node's output is in <outdir>/remount.<node>.

set -u
OUT="$1"; MNT="$2"; shift 2
NODES=("$@")
: "${CB_SSH:?}"
# The fsid and wwid are MeshXFS's and empty on the other rows, as in the driver's own mount.
: "${CB_FS:?}" "${CB_ROW:?}" "${CB_DEV:?}" "${CB_FSID?}" "${CB_WWID?}" "${CB_KOMD5:?}"

on() { local t="$1" h="$2"; shift 2; timeout "$t" "$CB_SSH" "$h" "$*" < /dev/null 2>&1 | grep -vE '^Warning:|^Unauthorized|^If you'; return "${PIPESTATUS[0]}"; }
fail() { echo "REMOUNT_FAIL: $*"; exit 1; }

pids=()
for n in "${NODES[@]}"; do
    ( on 180 "$n" "$CB_FS umount $MNT" > "$OUT/remount.$n" ) &
    pids+=($!)
done
for p in "${pids[@]}"; do wait "$p"; done
for n in "${NODES[@]}"; do
    grep -q UMOUNT_OK "$OUT/remount.$n" || fail "unmount on $n: $(tail -2 "$OUT/remount.$n" | tr '\n' ' ')"
done
for n in "${NODES[@]}"; do
    on 300 "$n" "$CB_FS mount $CB_ROW $CB_DEV $MNT $CB_FSID $CB_WWID $CB_KOMD5" >> "$OUT/remount.$n"
    grep -q MOUNT_OK "$OUT/remount.$n" || fail "mount on $n: $(tail -2 "$OUT/remount.$n" | tr '\n' ' ')"
done
echo REMOUNT_OK
