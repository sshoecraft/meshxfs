#!/bin/bash
# tests/lap_gate_ran.sh <after-log> <gate-log> <bound-s> — open a gate only when a lap queue really ran.
#
# WHY.  tests/lap_queue.sh prints 'QUEUE DONE laps=0 ... refused=pool' when the pool cannot hand it its
# VMs, and tests/lap_queue_chain.sh counts that as done: a refused queue released rdf1 early on
# 2026-11-09 (lapq_dpr1w4: 'QUEUE DONE laps=0 pass=0 wall=1s refused=pool').  The chain script cannot be
# edited in place while waiters run it (bash reads a running script by byte offset), so this gate sits
# beside it: chain the next queue on '<after-log>,<gate-log>' and start this, and the next queue starts
# only after <after-log>'s newest QUEUE DONE (newer than its newest QUEUE START) carries laps>0 and no
# 'refused='.
#
# The gate writes 'QUEUE START gate=...' at once (so a stale DONE in <gate-log> never counts) and
# 'QUEUE DONE gate=... laps=1 from=<that DONE line>' when it opens.  If <bound-s> passes first it writes
# 'GATE REFUSED ...' and exits 1, and the chained queue's own bound then refuses it: nothing is started
# on a queue that did not run.
#
# Usage: nohup setsid tests/lap_gate_ran.sh /mxfs/evidence/lapq_<prev>.log /mxfs/evidence/lapq_<next>_gate.log <bound-s> \
#            > /mxfs/evidence/lapq_<next>_gate.out 2>&1 < /dev/null &
set -u
AFTER=${1:?after-log}; GATE=${2:?gate-log}; BOUND=${3:?bound-s}
case $BOUND in ''|*[!0-9]*) echo "bound is not whole seconds: $BOUND" >&2; exit 2 ;; esac
echo "QUEUE START gate=$(basename "$GATE") after=$AFTER bound=$BOUND $(date -u +%FT%TZ)" >> "$GATE"
ran() {
    awk '/^QUEUE START/ { d = 0; l = "" }
         /^QUEUE DONE/  { d = ($0 ~ / laps=[1-9][0-9]*/ && $0 !~ /refused=/); l = $0 }
         END { if (d) { print l; exit 0 } exit 1 }' "$AFTER" 2>/dev/null
}
t0=$(date +%s)
until line=$(ran); do
    if [ $(( $(date +%s) - t0 )) -ge "$BOUND" ]; then
        echo "GATE REFUSED gate=$(basename "$GATE") after=$AFTER: no QUEUE DONE with laps>0 and no refused= in ${BOUND}s $(date -u +%FT%TZ)" >> "$GATE"
        exit 1
    fi
    sleep 30
done
echo "QUEUE DONE gate=$(basename "$GATE") laps=1 from=[$line] $(date -u +%FT%TZ)" >> "$GATE"
