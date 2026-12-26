#!/bin/bash
# tests/lap_queue_stagger.sh — start several lap queues, each a set number of
# seconds after the one before it, every one detached with its own output file.
#
#   cd <checkout> && nohup setsid tests/lap_queue_stagger.sh <gap-s> \
#       <label>:<queue-file> [<label>:<queue-file> ...] \
#       > /mxfs/evidence/lapq_stagger_<tag>.log 2>&1 < /dev/null &
#
# An entry may carry its own gap, overriding <gap-s> before it:
# <seconds>@<label>:<queue-file>.  Two queues meant to start together (two lanes
# that contend for one configuration lock on purpose) are the first entry and a
# second written  0@<label>:<queue-file>.
#
# WHY THE GAP.  Two lanes started seconds apart let one lane's pool-LUN
# allocation (an SCST device with one command thread per CPU, a burst of iSCSI
# logins) flood the host kernel log while the other lane's prep runs
# scripts/clyde_preflight.sh, which then refuses that prep, and every later step
# of the lane refuses in seconds on a stale prep marker.  A minute between starts
# keeps the burst out of the next lane's preflight window.
#
# Each queue runs as tests/lap_queue.sh <label> <queue-file> with its output in
# /mxfs/evidence/lapq_<label>.out, as a hand launch would.  A queue whose log
# /mxfs/evidence/lapq_<label>.log already exists is refused (a label is one run),
# and so is a queue file that is not readable; neither stops the entries after it.
#
# budget: the whole script takes the sum of the gaps it is given (it only sleeps
# between starts, detached, and starts nothing it waits for); every lap of every
# queue it starts carries its own bound from its queue file.
set -u
GAP=${1:?usage: lap_queue_stagger.sh <gap-s> <label>:<queue-file> ...}
shift
case $GAP in ''|*[!0-9]*) echo "the gap must be a number of seconds: [$GAP]" >&2; exit 2 ;; esac
[ $# -gt 0 ] || { echo "no queue given" >&2; exit 2; }
cd "$(dirname "$0")/.." || exit 2
first=1
for entry in "$@"; do
    gap=$GAP
    case $entry in
        [0-9]*@*) gap=${entry%%@*}; entry=${entry#*@} ;;
    esac
    label=${entry%%:*}
    qfile=${entry#*:}
    if [ "$first" = 0 ] && [ "$gap" -gt 0 ]; then
        echo "$(date -u +%FT%TZ) waiting ${gap}s before $label"
        sleep "$gap"
    fi
    first=0
    if [ -e "/mxfs/evidence/lapq_$label.log" ]; then
        echo "$(date -u +%FT%TZ) REFUSED $label: /mxfs/evidence/lapq_$label.log exists; a label is one run"
        continue
    fi
    if [ ! -r "$qfile" ]; then
        echo "$(date -u +%FT%TZ) REFUSED $label: no readable queue file $qfile"
        continue
    fi
    if [ "$(systemctl is-active mxfs-clyde-guard.service 2>/dev/null)" != active ] || [ -e .rig_halt ]; then
        echo "$(date -u +%FT%TZ) REFUSED $label and every entry after it: mxfs-clyde-guard is not active or .rig_halt is present"
        exit 3
    fi
    nohup setsid tests/lap_queue.sh "$label" "$qfile" > "/mxfs/evidence/lapq_$label.out" 2>&1 < /dev/null &
    echo "$(date -u +%FT%TZ) started $label pid=$! queue=$qfile"
done
echo "$(date -u +%FT%TZ) stagger done"
