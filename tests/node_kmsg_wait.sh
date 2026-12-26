#!/bin/bash
# tests/node_kmsg_wait.sh <node> <ere-pattern> <bound-s> -- wait, bounded, until <node>'s kernel log holds a line
# matching <ere-pattern>, as a lap-queue line between a row and the line that keeps the logs.
#
# WHY.  Some verdicts land on a node after the row that provokes them has ended: a recovery completion's 120 s
# deadline withdrawal falls ~120 s after the replayer's first failure, which in a 4-node crash_audit is after the
# row's own oracle has given up.  A log keep that runs straight after the row then misses the event it was kept for
# (lapq_ca4k1 B1/B2).  This holds the queue until the line is there, or the bound passes, and says which.
#
# Polls `dmesg` on the node every 5 s, each ssh bounded at 20 s; reads nothing but the kernel ring.  A node that
# stops answering is reported as such (NODE-GONE): that is a measurement, not a timeout.
# Exit 0 FOUND, 1 NOT-FOUND within the bound, 3 the node stopped answering.
#
# HOST-LOAD LOCK: none.  It reads a node's kernel ring over ssh and nothing else; waiting a loaded lap behind the lock
# defeats it (lapq_ca4k2 lap 17: 3 s of work, waited 994 s).
# host_load_lock: none
#
# Usage (queue line):  <bound+30> tests/node_kmsg_wait.sh test1 'WITHDRAWING this mount' 180 < /dev/null
set -u
N=${1:?usage: $0 <node> <ere-pattern> <bound-s>}
P=${2:?usage: $0 <node> <ere-pattern> <bound-s>}
B=${3:?usage: $0 <node> <ere-pattern> <bound-s>}
cd /src/mxfs || exit 2
# shellcheck source=tests/lib/rig.sh
. tests/lib/rig.sh
t0=$(date +%s)
gone=0
while :; do
    out=$(timeout 20 "$SSH" "$N" "dmesg 2>/dev/null | grep -aE -m1 -- '$P'; echo NODE-ANSWERED" < /dev/null 2>/dev/null)
    if printf '%s' "$out" | grep -q 'NODE-ANSWERED'; then
        gone=0
        hit=$(printf '%s\n' "$out" | grep -v 'NODE-ANSWERED' | head -1)
        if [ -n "$hit" ]; then
            echo "RESULT: PASS FOUND node=$N after=$(( $(date +%s) - t0 ))s line=[${hit:0:300}]"
            exit 0
        fi
    else
        gone=$((gone + 1))
        if [ "$gone" -ge 3 ]; then
            echo "RESULT: FAIL NODE-GONE node=$N after=$(( $(date +%s) - t0 ))s -- three ssh attempts in a row got no answer"
            exit 3
        fi
    fi
    if [ $(( $(date +%s) - t0 )) -ge "$B" ]; then
        echo "RESULT: FAIL NOT-FOUND node=$N pattern=[$P] bound=${B}s"
        exit 1
    fi
    sleep 5
done
