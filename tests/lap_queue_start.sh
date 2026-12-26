#!/bin/bash
# tests/lap_queue_start.sh — pre-check a lap queue file and start it detached,
# as one plain command a session or a delegated agent can run by path.
#
#   tests/lap_queue_start.sh <label> [<queue-file>]
#
# <queue-file> defaults to /mxfs/evidence/lapq_<label>.queue.
#
# WHY IT EXISTS.  Starting a queue by hand took a subshell, nohup, setsid and a
# redirect typed inline, and two checks that were skipped more than once: a
# label that had already run (its log and consoles are overwritten or mixed),
# and a lap script that is not executable (every lap of it ends rc=126 without
# measuring anything).  This does the checks first and refuses on either.
#
# It refuses (exit 2, nothing started) when:
#   - the queue file is missing or has no lap line;
#   - /mxfs/evidence/lapq_<label>.log or .out exists;
#   - a tests/, scripts/ or tools/ program named on a lap line is not
#     executable.
#
# budget: the checks are local file tests (under 1 s).  It then waits
# LAPQ_START_SETTLE_S (20 s: the runner prints QUEUE START and takes its VMs
# from the pool in 3-15 s measured) and prints what the runner wrote.  It puts
# no bound on the laps; each lap carries its own from the queue file.
LABEL=${1:?usage: lap_queue_start.sh <label> [<queue-file>]}
QUEUE=${2:-/mxfs/evidence/lapq_$LABEL.queue}
SETTLE=${LAPQ_START_SETTLE_S:-20}
cd "$(dirname "$0")/.." || exit 2

[ -r "$QUEUE" ] || { echo "REFUSED: no queue file $QUEUE"; exit 2; }
laps=$(grep -c -E '^[0-9]+ ' "$QUEUE")
[ "$laps" -gt 0 ] || { echo "REFUSED: $QUEUE has no lap line"; exit 2; }
for f in "/mxfs/evidence/lapq_$LABEL.log" "/mxfs/evidence/lapq_$LABEL.out"; do
	[ -e "$f" ] && { echo "REFUSED: $f exists; label $LABEL already ran, pick another"; exit 2; }
done
bad=0
for s in $(grep -E '^[0-9]+ ' "$QUEUE" | grep -oE '(tests|scripts|tools)/[A-Za-z0-9_./-]+' | sort -u); do
	[ -e "$s" ] || continue          # a word that only looks like a path (an evidence label)
	[ -d "$s" ] && continue
	[ -x "$s" ] || { echo "REFUSED: $s is named on a lap line and is not executable"; bad=1; }
done
[ "$bad" = 0 ] || exit 2

echo "queue $QUEUE: laps=$laps $(grep -E '^#@' "$QUEUE" | tr '\n' ' ')"
( nohup setsid tests/lap_queue.sh "$LABEL" "$QUEUE" > "/mxfs/evidence/lapq_$LABEL.out" 2>&1 < /dev/null & )
sleep "$SETTLE"
grep -a -E 'QUEUE START|VMPOOL' "/mxfs/evidence/lapq_$LABEL.log" 2>/dev/null | cut -c1-240
tail -2 "/mxfs/evidence/lapq_$LABEL.out" 2>/dev/null | cut -c1-240
[ -e "/mxfs/evidence/lapq_$LABEL.log" ] || { echo "NOT STARTED: no /mxfs/evidence/lapq_$LABEL.log after ${SETTLE}s"; exit 1; }
exit 0
