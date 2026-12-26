#!/bin/bash
# pool_seed_readback.sh — is every file tests/rig_depart_wall.sh's seed wrote
# still there, with what was written, as each pool node reads it?
#
# The seed (rig_depart_wall.sh, KEEP_SEED=1 keeps it) is NFILES files
# $MNT/rdw-seed/s1..sN, each holding "x\n", written by the node that departs
# first.  After a departure the survivor took over unclean (a barrier that
# expired with dl_relall_barrier_expiry_unclean=1: fence, replay of the
# departer's journal slice, purge), what the departer committed before it left
# must read back intact from every node: a replay or a purge that rolled any of
# it back, or wrote over it, shows here as a missing file or wrong bytes.
#
# Run as a '#@pool' lap-queue line right after a rig_depart_wall.sh lap with
# KEEP_SEED=1 (every node mounted again):
#        NFILES=<n> tests/pool_seed_readback.sh <label>
# Exit: 0 PASS, 1 FAIL, 2 ABORT.
#
# Bound (derived): per node, NFILES opens and 2-byte reads; this rig's create
# pace for the same files was ~500-700 a second (rig_depart_wall seeds of
# 100,000 in 135-203 s), and a read is cheaper than a create, so 112,000 files
# take under 230 s; 300 s per node, the nodes in turn, plus ssh.
set -u
LABEL=${1:?label}
NFILES=${NFILES:?NFILES: the file count of the seed}
[ -n "${MXFS_POOL_NODES:-}" ] || { echo "RESULT: ABORT label=$LABEL no pool nodes: run it from a lap queue with '#@pool'"; exit 2; }
cd "$(dirname "$0")/.." || exit 2
OUT=/mxfs/evidence/$(date -u +%Y%m%dT%H%M%SZ)_readback_$LABEL
mkdir -p "$OUT" || exit 2
. tests/lib/rig.sh
MNT=/mnt/shared
IFS=, read -r -a NODES <<<"$MXFS_POOL_NODES"
failed=""
for n in "${NODES[@]}"; do
    measure "$n" 320 "$OUT/readback_$n.txt" '^READBACK ' "the seed read-back on $n" \
        "python3 -c 'import os,time,sys
d=\"$MNT/rdw-seed\"; n=$NFILES; miss=bad=0; first=\"\"; t=time.monotonic()
for i in range(1,n+1):
    p=d+\"/s%d\"%i
    try:
        b=open(p,\"rb\").read()
    except FileNotFoundError:
        miss+=1; first=first or p; continue
    if b!=b\"x\\n\":
        bad+=1; first=first or p+\" got=\"+repr(b[:16])
extra=len(os.listdir(d))-(n-miss)
print(\"READBACK files=%d missing=%d bad=%d extra=%d ms=%d first=%s\"%(n,miss,bad,extra,(time.monotonic()-t)*1000,first or \"-\"))'"
    r=$(grep -a '^READBACK ' "$OUT/readback_$n.txt")
    echo "  $n: $r"
    case "$r" in *" missing=0 bad=0 extra=0 "*) ;; *) failed="$failed $n: $r;" ;; esac
done
if [ -n "$failed" ]; then
    echo "RESULT: FAIL label=$LABEL:$failed evidence=$OUT"
    exit 1
fi
echo "RESULT: PASS label=$LABEL files=$NFILES intact on ${#NODES[@]} node(s) evidence=$OUT"
exit 0
