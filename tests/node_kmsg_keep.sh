#!/bin/bash
# tests/node_kmsg_keep.sh <out-dir> <node>[,<node>...] -- keep each node's whole kernel log and one round of its
# D-state / xfs-frame stacks in the evidence store, as a lap queue's LAST line.
#
# WHY.  A queue's laps read what they need, but the next queue in the chain re-preps the same pool VMs, and a prep
# reboots them: lapq_bul2d's file 2 create returned EIO on test1 right after file 1's held BAST release, and by the
# time anyone looked, test1 had been re-prepped (uptime 30 s) and the log that could say why was gone.  Run last, this
# copies every node's dmesg (dmesg_<node>.txt) and one tests/node_stack_dump.sh round (<node>_1.txt) into <out-dir>
# before the queue ends, so a following prep cannot erase them.
#
# Reads only dmesg and /proc/<pid>/stat, comm and stack (through node_stack_dump.sh): never cmdline or maps.  Each
# ssh is bounded (30 s); nodes run in parallel, each with its own output and exit code.
#
# HOST-LOAD LOCK: none.  It loads nothing (a few MB of log copied into the evidence store) and measures nothing a load
# could move, and the log it keeps is lost if it waits a loaded lap (lapq_ca4k2 lap 4 and 13 waited 1006 and 1429 s).
# host_load_lock: none
#
# THE RING WRAPS.  The node's ring is 1 MiB, and a 32-node prep with its debug print sites on fills it within the
# lap, so dmesg alone holds only the end of a long queue.  The prep starts a standing `dmesg --follow` into
# /root/dmesg.stream on every node (tests/setup/prep_node.sh), which holds every line since that prep: it is kept too,
# compressed on the node, as stream_<node>.txt.gz (stream_<node>.rc; absent on a node not prepped by prep_node.sh).
# Bound: 30 s (dmesg, in parallel with the stream copy's 60 s) + node_stack_dump.sh's one round (30 s): about 90 s.
#
# Usage (queue line):  90 tests/node_kmsg_keep.sh /mxfs/evidence/<dir> "$MXFS_NODE_LIST" < /dev/null
set -u
cd "$(dirname "$0")/.." || exit 2
OUTD=${1:?usage: $0 <out-dir> <node>[,<node>...]}
NODES=${2:?usage: $0 <out-dir> <node>[,<node>...]}
mkdir -p "$OUTD" || exit 2
SSH=tools/mxfs_sshpass.sh
for n in ${NODES//,/ }; do
    ( timeout 30 "$SSH" "$n" "dmesg" < /dev/null > "$OUTD/dmesg_$n.txt" 2> "$OUTD/dmesg_$n.err"; echo $? > "$OUTD/dmesg_$n.rc" ) &
    ( timeout 60 "$SSH" "$n" "test -s /root/dmesg.stream && gzip -c /root/dmesg.stream" < /dev/null \
          > "$OUTD/stream_$n.txt.gz" 2> "$OUTD/stream_$n.err"; echo $? > "$OUTD/stream_$n.rc" ) &
done
wait
tests/node_stack_dump.sh "$OUTD" 1 1 "$NODES" > "$OUTD/stack_dump.out" 2>&1
src=$?
bad=0
for n in ${NODES//,/ }; do
    rc=$(cat "$OUTD/dmesg_$n.rc" 2>/dev/null)
    lines=$(wc -l < "$OUTD/dmesg_$n.txt" 2>/dev/null)
    echo "KEPT $n dmesg_rc=${rc:-?} dmesg_lines=${lines:-0} stream_rc=$(cat "$OUTD/stream_$n.rc" 2>/dev/null) stream_bytes=$(stat -c %s "$OUTD/stream_$n.txt.gz" 2>/dev/null || echo 0) stacks=$([ -s "$OUTD/${n}_1.txt" ] && echo yes || echo no)"
    [ "${rc:-1}" = 0 ] && [ "${lines:-0}" -gt 0 ] || bad=$((bad + 1))
done
if [ "$bad" = 0 ] && [ "$src" = 0 ]; then
    echo "RESULT: PASS kept every node's kernel log and stacks in $OUTD"
else
    echo "RESULT: FAIL $bad node(s) without a kernel log, stack dump rc=$src ($OUTD)"
    exit 1
fi
