#!/bin/bash
# tests/node_stack_dump.sh <out-dir> <interval-s> <rounds> <node>[,<node>...]
#
# Records, every <interval-s> seconds for <rounds> rounds, the kernel stack of every task on each node that is
# in uninterruptible sleep (D) or has an xfs/mxfs frame on its stack: one file per node and round,
# <out-dir>/<node>_<round>.txt, each task as 'PID <pid> COMM <comm> STATE <s>' followed by its stack.
#
# WHY.  A hang whose waiters are not all in D sleep never reaches the hung-task detector: a task that loops on a
# short sleep (delay(1)) or waits interruptibly keeps switching, so the kernel log names only the tasks blocked
# behind it.  lapq_irs2 line 6 (D-INSERT-RELOAD-SPINS-ON-AN-INACTIVATING-HEAD-WHILE-HOLDING-THE-AGI-IT-NEEDS) hung
# a node with its reload spinning and logged no stack for the inodegc worker the hypothesis names; this records
# where every such task actually waits, while the node is still up.
#
# Reads only /proc/<pid>/stat, comm and stack: never cmdline or maps, which take the task's mmap_lock and block
# the reader for good on a wedged task.  Each node's round is one ssh bounded at 30 s, so a node that stopped
# answering costs a round, not the run.
#
# Run it beside a lap from a lap queue line with --beside, which starts the dump detached on the queue's nodes
# ($MXFS_NODE_LIST) and then runs the lap in its place, so the line's leading assignments still reach the lap and
# tests/lap_queue.sh still reads them:
#   1930 MXFS_CONFIG_LOCK_WAIT_S=1800 ... tests/node_stack_dump.sh --beside <out-dir> 60 25 -- tests/noino_reclaim_lap.sh <cfg>
# Bound: <rounds> x (<interval-s> + 30 s per node, run in parallel) -- 25 rounds of 60 s: at most 2250 s; detached,
# it bounds itself and the lap keeps its own bound.
set -u
if [ "${1:-}" = --beside ]; then
    shift
    BOUT=${1:?--beside out-dir}; BIV=${2:?interval-s}; BROUNDS=${3:?rounds}
    [ "${4:-}" = -- ] || { echo "node_stack_dump: --beside <out-dir> <interval-s> <rounds> -- <command...>" >&2; exit 2; }
    shift 4
    [ -n "${MXFS_NODE_LIST:-}" ] || { echo "node_stack_dump: --beside needs MXFS_NODE_LIST" >&2; exit 2; }
    setsid "$0" "$BOUT" "$BIV" "$BROUNDS" "$MXFS_NODE_LIST" > /dev/null 2>&1 < /dev/null &
    exec "$@"
fi
OUT=${1:?usage: $0 out-dir interval-s rounds node[,node...]}
IV=${2:?interval-s}; ROUNDS=${3:?rounds}; NODES=${4:?node list}
case "$IV$ROUNDS" in *[!0-9]*) echo "node_stack_dump: interval and rounds must be whole numbers" >&2; exit 2 ;; esac
cd "$(dirname "$0")/.." || exit 2
mkdir -p "$OUT" || exit 2
# Every thread, not only each process's main one: a workload's worker threads (stampio's names and counter
# threads) live under /proc/<pid>/task/<tid>, and lapq_irs3 line 7's spinning rename was one of them.
REMOTE='for p in /proc/[0-9]*/task/[0-9]*; do
  s=$(cat $p/stat 2>/dev/null) || continue
  st=${s##*) }; st=${st%% *}
  stk=$(cat $p/stack 2>/dev/null)
  case "$st:$stk" in D:*|*xfs_*|*mxfs_*) echo "PID ${p##*/} COMM $(cat $p/comm 2>/dev/null) STATE $st"; echo "$stk"; echo;; esac
done'
for r in $(seq 1 "$ROUNDS"); do
    for n in ${NODES//,/ }; do
        a=$(tools/mxfs_lab.sh addr "$n" 2>/dev/null) || continue
        ( { echo "ROUND $r NODE $n $(date -u +%FT%TZ)"; timeout 30 tools/mxfs_sshpass.sh "$a" "$REMOTE"; } \
              > "$OUT/${n}_$r.txt" 2>&1 < /dev/null ) &
    done
    wait
    [ "$r" -lt "$ROUNDS" ] && sleep "$IV"
done
echo "node_stack_dump: $ROUNDS rounds in $OUT"
