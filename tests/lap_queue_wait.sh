#!/bin/bash
# tests/lap_queue_wait.sh — block until a running lap queue has finished a
# given number of laps (or the whole queue), then print its result lines.
#
#   tests/lap_queue_wait.sh <label> <laps|done> <seconds>
#
# WHY IT EXISTS.  Waiting on a queue was an inline `until ... sleep` loop
# wrapped in `timeout ... bash -c`, retyped for every wait; a delegated agent
# cannot type that shape without risking a permission prompt nobody is there to
# answer.  This is the same wait as one plain command.
#
# <seconds> bounds THIS WAIT ONLY.  It is not a lap bound and expiring is not a
# lap failure: the queue keeps running and each lap ends at the bound its own
# queue line carries.  Derive it from the laps being waited for (their queue
# bounds, or the measured walls of the laps before them) and call again if the
# queue is still inside its bounds.
#
# Exit: 0 the count was reached or the queue is done; 3 the wait expired first;
#       2 usage, or no such queue log.
LABEL=${1:?usage: lap_queue_wait.sh <label> <laps|done> <seconds>}
WANT=${2:?laps to wait for, or 'done'}
SECS=${3:?seconds this wait may take}
LOG=/mxfs/evidence/lapq_$LABEL.log
[ -e "$LOG" ] || { echo "no $LOG"; exit 2; }

count_laps() { grep -a -c -E 'QUEUE lap=.* rc=' "$LOG"; }
is_done()    { [ "$(grep -a -c 'QUEUE DONE' "$LOG")" -gt 0 ]; }

end=$(( $(date +%s) + SECS ))
rc=3
while :; do
	if is_done; then rc=0; break; fi
	if [ "$WANT" != done ] && [ "$(count_laps)" -ge "$WANT" ]; then rc=0; break; fi
	[ "$(date +%s)" -ge "$end" ] && break
	sleep 10
done
echo "wait rc=$rc at $(date -u +%FT%TZ): laps_finished=$(count_laps) queue_done=$(grep -a -c 'QUEUE DONE' "$LOG") hostload=$(cut -d' ' -f1 /proc/loadavg)"
grep -a -E 'QUEUE lap=.* rc=|QUEUE DONE' "$LOG" | tail -12 | cut -c1-300
exit $rc
