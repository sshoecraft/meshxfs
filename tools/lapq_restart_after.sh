#!/bin/bash
#
# lapq_restart_after.sh — stop a running lap queue once a given lap has ended,
# then start a queue under a new label, without cutting a lap in half.
#
# A board killed mid-row finalizes that row ABORTED, so a queue whose remaining
# laps are wrong (a row list missing a prerequisite, a superseded build) is
# stopped between laps: this waits for the queue log's "QUEUE lap=<n> rc="
# line, signals the queue's process group (the lap that would start next may
# already be in its first seconds; it is in prep, before any row), and then
# starts tests/lap_queue.sh <new-label> <queue-file> detached.
#
# Usage: nohup setsid tools/lapq_restart_after.sh <old-label> <old-pgid> <lap-n> \
#            <bound-s> <new-label> <queue-file> > <log> 2>&1 &
#   <bound-s>  the old lap's own bound from its queue file: how long to wait for
#              its rc line before giving up (an overrun is the lap's failure and
#              the queue records it; this script then stops the queue anyway).
#   <new-label> of "-" only stops the queue: no queue file, nothing is started.
#              That is for a queue whose build is about to be replaced, where
#              the module must not be rebuilt while a lap can still deploy it.
set -u
OLD=${1:?old label}; PGID=${2:?old pgid}; LAPN=${3:?lap number}
BOUND=${4:?bound s}; NEW=${5:?new label or -}; QFILE=${6:-}
cd "$(dirname "$0")/.." || exit 2
LOG=/mxfs/evidence/lapq_$OLD.log
if [ "$NEW" != "-" ]; then
    [ -r "$QFILE" ] || { echo "no queue file $QFILE"; exit 2; }
fi
grep -q "QUEUE lap=$LAPN rc=" "$LOG" 2>/dev/null \
    || timeout "$BOUND" tail -n0 -F "$LOG" | grep -m1 -q "QUEUE lap=$LAPN rc="
kill -TERM -- "-$PGID" 2>/dev/null
# lap_queue.sh runs each lap under `timeout`, which puts the lap in a process
# group of its own, so the signal above does not reach a lap the queue started
# in the instant between its rc line and that signal.  That lap is in its prep;
# it is stopped too, or it holds the configuration's run lock and the new queue
# is refused on every lap.
sleep 1
next=$(grep -E "QUEUE lap=$((LAPN + 1)) starting" "$LOG" | sed -E 's/.*cmd=\[([^]]*)\].*/\1/')
if [ -n "$next" ]; then
    tag=$(awk '{print $2}' <<<"$next")
    ps -o pgid=,args= -C timeout | grep -F -- " $tag " | awk '{print $1}' | sort -u \
        | while read -r g; do
            kill -TERM -- "-$g" 2>/dev/null && echo "stopped lap $((LAPN + 1)) ($tag), process group $g"
        done
    # The lap's own prep runs under a `timeout` of its own (run.sh ... --group
    # <g> prep_cluster), so it is in yet another process group: the signal to
    # the lap's group orphans it and it goes on deploying and holding the
    # configuration's run lock.  It carries the lap's group on its command line.
    grp=$(grep -oE 'MXFS_GROUP=[^ ]+' <<<"$next" | head -1 | cut -d= -f2)
    if [ -n "$grp" ]; then
        sleep 1
        ps -o pgid=,args= -C timeout | grep -F -- " --group $grp " | awk '{print $1}' | sort -u \
            | while read -r g; do
                kill -TERM -- "-$g" 2>/dev/null && echo "stopped lap $((LAPN + 1))'s run.sh on group $grp, process group $g"
            done
    fi
    echo "QUEUE lap=$((LAPN + 1)) stopped by operator in its prep ($(date -u +%FT%TZ))" >> "$LOG"
fi
if [ "$NEW" = "-" ]; then
    echo "QUEUE STOPPED by operator after lap $LAPN ($(date -u +%FT%TZ)); not continued" >> "$LOG"
    echo "stopped $OLD after lap $LAPN"
    exit 0
fi
echo "QUEUE STOPPED by operator after lap $LAPN ($(date -u +%FT%TZ)); continued as label $NEW from $QFILE" >> "$LOG"
sleep 5
nohup setsid tests/lap_queue.sh "$NEW" "$QFILE" > "/mxfs/evidence/lapq_$NEW.out" 2>&1 < /dev/null &
echo "started $NEW pid=$!"
