#!/bin/bash
# pool_first.sh — run one command on the first N of the VMs a lap queue holds.
#
# A lap queue that takes its VMs with '#@pool <n>' (tests/lap_queue.sh) hands every
# line all n of them in MXFS_POOL_NODES and MXFS_NODE_LIST, and run.sh refuses a
# handed-over set that is not exactly its configuration's node count.  A queue that
# runs configurations of several sizes holds the largest and gives each smaller
# line the first N through this program.  The VMs stay the pool's, held by the
# queue for its whole life (MXFS_POOL_HOLDER is unchanged): only the list the
# command sees is cut, in the queue's own order, so N=2 is its first two VMs.
#
# Usage (a queue line): <bound> [VAR=value ...] tests/lib/pool_first.sh <N> <command> [args ...]
# Exit: the command's own; 2 when N is not a whole number from 1 to the pool's
# size, no pool was handed over, or no command was given.
set -u
n=${1:-}
shift || true
case $n in ''|*[!0-9]*) echo "pool_first: N=[$n] is not a whole number" >&2; exit 2 ;; esac
[ -n "${MXFS_POOL_NODES:-}" ] || { echo "pool_first: no MXFS_POOL_NODES (run it from a lap queue with '#@pool <n>')" >&2; exit 2; }
IFS=, read -r -a all <<<"$MXFS_POOL_NODES"
if [ "$n" -lt 1 ] || [ "$n" -gt "${#all[@]}" ]; then
    echo "pool_first: N=$n, but the pool holds ${#all[@]}: [$MXFS_POOL_NODES]" >&2
    exit 2
fi
[ "$#" -ge 1 ] || { echo "pool_first: no command to run" >&2; exit 2; }
MXFS_POOL_NODES=$(IFS=,; echo "${all[*]:0:$n}")
MXFS_NODE_LIST=$MXFS_POOL_NODES
export MXFS_POOL_NODES MXFS_NODE_LIST
echo "pool_first: $n of ${#all[@]}: [$MXFS_POOL_NODES] held by pid ${MXFS_POOL_HOLDER:-unset}"
exec "$@"
