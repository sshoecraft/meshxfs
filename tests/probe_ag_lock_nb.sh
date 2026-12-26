#!/bin/bash
# probe_ag_lock_nb.sh -- which AG each create's non-blocking AG acquire asks for, and its answer.
#
# On 2/net/mesh/direct a create's stack showed a fresh non-blocking AG acquire
# (mxfs_ag_dlm_trylock -> mxfs_v5_dlm_ag_lock_nb -> the master) on every create, while the
# allocation itself landed in the node's cached AG.  This puts a kprobe on
# mxfs_v5_dlm_ag_lock_nb (arg 2: the AG number) and a kretprobe on it (the return value) on one
# mounted node, runs NFILES empty-file creates in a fresh directory, and tallies AG x return.
# Nothing in the module changes; the probes are removed at the end.
#
# Bound: NFILES creates at the worst measured pace (18.2 ms) is NFILES x 18.2 ms; 500 creates: 10 s.
#
# Usage: [NFILES=500] [MNT=/mnt/shared] tests/probe_ag_lock_nb.sh <node>
set -u
NODE=${1:?node}
NFILES=${NFILES:-500}
MNT=${MNT:-/mnt/shared}
cd "$(dirname "$0")/.." || exit 2
SSH=tools/mxfs_sshpass.sh
. tests/lib/rig.sh
BOUND=$(( NFILES * 182 / 10000 + 5 ))
rs $(( BOUND + 30 )) "$NODE" "
T=/sys/kernel/tracing
echo 0 > \$T/tracing_on; echo > \$T/trace
echo '-:agnb' >> \$T/kprobe_events 2>/dev/null; echo '-:agnbr' >> \$T/kprobe_events 2>/dev/null
echo 'p:agnb mxfs_v5_dlm_ag_lock_nb agno=%si:u32 demand=%r8:u8' >> \$T/kprobe_events || { echo KPROBE_FAILED; exit 1; }
echo 'r:agnbr mxfs_v5_dlm_ag_lock_nb ret=\$retval:s32' >> \$T/kprobe_events || { echo KRETPROBE_FAILED; exit 1; }
echo 1 > \$T/events/kprobes/agnb/enable; echo 1 > \$T/events/kprobes/agnbr/enable
d=$MNT/.probe_agnb.\$\$; mkdir -p \$d
echo 1 > \$T/tracing_on
s=\${EPOCHREALTIME/./}; i=0; timeout $BOUND bash -c 'i=0; while [ \$i -lt $NFILES ]; do : > \"\$0/f\$i\"; i=\$((i+1)); done' \$d; e=\${EPOCHREALTIME/./}
echo 0 > \$T/tracing_on
echo CREATES=$NFILES wall_us=\$((e-s))
echo AG_REQUESTS=\$(grep -c 'agnb:' \$T/trace)
grep -o -E 'agnb: .*agno=[0-9]+ demand=[0-9]+' \$T/trace | grep -o -E 'agno=[0-9]+ demand=[0-9]+' | sort | uniq -c | sort -rn | sed 's/^/REQ /'
grep -o -E 'agnbr: .*ret=-?[0-9]+' \$T/trace | grep -o -E 'ret=-?[0-9]+' | sort | uniq -c | sort -rn | sed 's/^/RET /'
grep -E 'agnb' \$T/trace | head -6 | sed 's/^/SAMPLE /'
echo 0 > \$T/events/kprobes/agnb/enable; echo 0 > \$T/events/kprobes/agnbr/enable
echo '-:agnb' >> \$T/kprobe_events; echo '-:agnbr' >> \$T/kprobe_events; echo > \$T/trace
"
