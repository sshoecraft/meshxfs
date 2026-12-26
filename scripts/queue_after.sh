#!/bin/bash
# queue_after.sh — start a comparison-benchmark queue once another process (a
# running queue) has exited, detached so it outlives the session that started
# it: a platform's follow-up rows begin the moment its current queue ends.
#
#   scripts/queue_after.sh <pid> <queue-file> <log>
#
# Env: CMPBENCH_RESULTS (passed through to bench/cmpbench/queue.sh).
set -u
PID=${1:?pid}; Q=${2:?queue file}; LOG=${3:?log}
REPO="$(cd "$(dirname "$(readlink -f "$0")")/.." && pwd)"
[ -f "$Q" ] || { echo "queue_after: no queue file $Q"; exit 2; }
echo "QUEUE_AFTER $(date -u +%FT%TZ) waiting for pid $PID ($(cat /proc/$PID/comm 2>/dev/null || echo gone)) before $Q" >> "$LOG"
tail --pid="$PID" -f /dev/null
echo "QUEUE_AFTER $(date -u +%FT%TZ) pid $PID ended; starting $Q" >> "$LOG"
exec "$REPO/harness/queue.sh" "$Q" >> "$LOG" 2>&1
