#!/bin/bash
# tests/dfet_counters.sh <group> [label]
#
# dir_force_evict_tenure's counters on every node of <group>, so a lap that ran with the switch on
# can say whether the switch's gate ever opened on its workload.  One line per node:
#   DFET_NODE label= node= srcversion= switch= skip_lookup= skip_modify= evict_run= recorded= rc=
# then
#   DFET_GROUP label= group= nodes= read=<nodes that answered with the counters> skip_total= evict_total= recorded_total=
# switch=absent: that node's module has no such switch.  rc != 0: the node did not answer.
#
# How to read it: the counters count since the module was loaded (a prep reloads it), so read
# them after the rows of one prep and before the next.  With the switch on, skip_total > 0 means
# refreshes skipped the whole-directory evict on that workload, so the rows tested the switch;
# skip_total = 0 means the gate never opened and the rows tested only the evict path, which is
# no evidence about the switch.  With the switch off, any skip is a defect in the switch.
#
# Bound: one ssh per node, one after another, each at 10 s: 10 s x nodes (g8: 80 s).
set -u
GROUP=${1:-}
LABEL=${2:--}
[ -n "$GROUP" ] || { echo "DFET_FAIL usage: $0 <group> [label]"; exit 2; }
cd "$(dirname "$0")/.." || exit 2
SSH=tools/mxfs_sshpass.sh
nodes=$(tools/mxfs_lab.sh group "$GROUP")
[ -n "$nodes" ] || { echo "DFET_FAIL group $GROUP has no nodes"; exit 2; }
n_nodes=0 n_read=0 skip_total=0 evict_total=0 rec_total=0
for n in $nodes; do
    n_nodes=$((n_nodes + 1))
    a=$(tools/mxfs_lab.sh addr "$n") || { echo "DFET_NODE label=$LABEL node=$n rc=noaddr"; continue; }
    out=$(timeout 10 "$SSH" "$a" "P=/sys/module/mxfs/parameters; echo \$(cat /sys/module/mxfs/srcversion 2>/dev/null || echo -) \$(cat \$P/dir_force_evict_tenure 2>/dev/null || echo absent) \$(cat \$P/dfet_skip_lookup \$P/dfet_skip_modify \$P/dfet_evict_run \$P/dfet_recorded 2>/dev/null)" < /dev/null 2>/dev/null)
    rc=$?
    set -- $out
    if [ "$rc" = 0 ] && [ $# = 6 ]; then
        echo "DFET_NODE label=$LABEL node=$n srcversion=$1 switch=$2 skip_lookup=$3 skip_modify=$4 evict_run=$5 recorded=$6 rc=0"
        n_read=$((n_read + 1))
        skip_total=$((skip_total + $3 + $4))
        evict_total=$((evict_total + $5))
        rec_total=$((rec_total + $6))
    else
        echo "DFET_NODE label=$LABEL node=$n srcversion=${1:--} switch=${2:-absent} rc=$rc"
    fi
done
echo "DFET_GROUP label=$LABEL group=$GROUP nodes=$n_nodes read=$n_read skip_total=$skip_total evict_total=$evict_total recorded_total=$rec_total"
[ "$n_read" = "$n_nodes" ] || exit 4
exit 0
