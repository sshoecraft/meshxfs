#!/bin/bash
# tests/lap_queue_cut.sh — end a running lap queue after one of its laps, so the
# queue chained behind it starts next and this queue's later laps never run.
#
# WHY IT EXISTS.  tests/lap_queue.sh reads its whole queue when it starts and
# has no stop.  The only way to end it early is to end its process, and both
# obvious ways lose something: killed mid-lap it never writes that lap's rc
# line (and with '#@pool ... grace=0' its VM release fires at once, under the
# lap still running); killed between laps it races the next lap, which the
# loop starts the instant the previous lap's line is written.  A queue cut by
# hand also needs a QUEUE DONE line, or every queue chained behind it waits out
# its bound for a queue that will never finish.
#
# WHAT IT DOES.  While lap <n> runs: SIGSTOP the runner, so it can neither
# record lap <n> nor start lap <n+1>.  The lap itself is untouched: it runs to
# its own end under the runner's `timeout` child, which keeps enforcing the
# lap's ceiling, and its processes keep the queue's VM locks (inherited from
# the runner) until they exit, so no VM is released under it.  When that child
# has exited (a zombie the stopped runner cannot reap), its exit status is read
# from /proc/<pid>/stat, the stopped runner is killed, and lap <n>'s line and a
# 'QUEUE DONE ... cut=<why>' line are written to the queue's log exactly as
# tests/lap_queue.sh would have written them (tests/lap_queue_chain.sh waits
# for that line).  The runner's VM release then runs as it would at the
# queue's end.
#
# It refuses, and changes nothing, when lap <n> has not started (wait for it
# with --wait-start <s>), when lap <n> is already recorded, or when the pid is
# not that queue's runner.  If the stop lands after lap <n> was recorded (the
# lap ended in the instant before it), the runner is resumed and the cut is
# refused: lap <n+1> then runs and the cut can be retried for it.
#
# Processes are found from /proc/<pid>/stat and .../task/<pid>/children only;
# a command line is read only for a task already known not to be in D sleep
# (reading a wedged task's command line blocks the reader for good).
#
# Usage: tests/lap_queue_cut.sh [--wait-start <s>] <label> <runner-pid> <lap> <why>
#   <runner-pid>  the queue's tests/lap_queue.sh process (tools/vm_pool.sh
#                 status names it on the queue's VMs: 'run: <pid> ... lap_queue.sh <label>')
#   <lap>         the last lap that runs
#   <why>         one line: written into the QUEUE DONE line and the queue's .out
# Bound (derived): the wait for lap <n> to end is its own ceiling (from its
# 'starting' line) less the time it has run, plus 300 s for the cleanup a lap
# runs after its timeout's TERM; past that the runner is resumed and the cut
# refused, the queue as it was.
set -u
WAIT_START=0
if [ "${1:-}" = --wait-start ]; then
    WAIT_START=${2:?seconds}; shift 2
    case $WAIT_START in ''|*[!0-9]*) echo "REFUSED: --wait-start needs whole seconds" >&2; exit 2 ;; esac
fi
LABEL=${1:?usage: $0 [--wait-start <s>] <label> <runner-pid> <lap> <why>}
RPID=${2:?runner pid}
LAP=${3:?lap}
WHY=${4:?why}
case $RPID in ''|*[!0-9]*) echo "REFUSED: runner pid must be a number" >&2; exit 2 ;; esac
case $LAP in ''|*[!0-9]*|0) echo "REFUSED: lap must be a positive number" >&2; exit 2 ;; esac
cd "$(dirname "$0")/.." || exit 2
LOG=/mxfs/evidence/lapq_$LABEL.log
OUT=/mxfs/evidence/lapq_$LABEL.out
[ -r "$LOG" ] || { echo "REFUSED: no log $LOG" >&2; exit 2; }

stat_field() {  # <pid> <field number, 1-based as in proc(5)> -> value
    local f=$2 s rest n
    s=$(cat "/proc/$1/stat" 2>/dev/null) || return 1
    # past the last ') ' the fields start at field 3 (state); the comm before
    # it may hold spaces or parentheses of its own
    rest=${s##*) }
    # shellcheck disable=SC2086  # split into fields on purpose
    set -- $rest
    n=$(( f - 2 ))
    eval "echo \${$n}"
}
state_of() { stat_field "$1" 3; }

# the runner: alive, not in D sleep, comm lap_queue.sh, command line naming the label
st=$(state_of "$RPID") || { echo "REFUSED: no process $RPID" >&2; exit 2; }
[ "$st" != D ] || { echo "REFUSED: $RPID is in D sleep; not reading its command line" >&2; exit 2; }
comm=$(cat "/proc/$RPID/comm" 2>/dev/null)
[ "$comm" = lap_queue.sh ] || { echo "REFUSED: $RPID is '$comm', not lap_queue.sh" >&2; exit 2; }
cmdline=$(tr '\0' ' ' < "/proc/$RPID/cmdline" 2>/dev/null)
case " $cmdline " in
    *" tests/lap_queue.sh $LABEL "*|*"/tests/lap_queue.sh $LABEL "*) ;;
    *) echo "REFUSED: $RPID runs [$cmdline], not queue $LABEL" >&2; exit 2 ;;
esac

started() { grep -a -q "^QUEUE lap=$LAP starting" "$LOG"; }
recorded() { grep -a -q "^QUEUE lap=$LAP rc=" "$LOG"; }

if ! started; then
    [ "$WAIT_START" -gt 0 ] || { echo "REFUSED: lap $LAP of $LABEL has not started (--wait-start <s> to wait for it)" >&2; exit 2; }
    w=0
    while ! started && [ "$w" -lt "$WAIT_START" ]; do sleep 5; w=$((w + 5)); done
    started || { echo "REFUSED: lap $LAP of $LABEL did not start within ${WAIT_START}s" >&2; exit 2; }
fi
recorded && { echo "REFUSED: lap $LAP of $LABEL is already recorded; the cut is too late for it" >&2; exit 2; }

sline=$(grep -a "^QUEUE lap=$LAP starting" "$LOG" | tail -1)
ceiling=$(echo "$sline" | sed -n 's/.* ceiling=\([0-9]*\)s .*/\1/p')
sutc=${sline##* }
[ -n "$ceiling" ] && [ -n "$sutc" ] || { echo "REFUSED: cannot read lap $LAP's ceiling and start from [$sline]" >&2; exit 2; }
s0=$(date -u -d "$sutc" +%s 2>/dev/null) || { echo "REFUSED: unreadable start time [$sutc]" >&2; exit 2; }

kill -STOP "$RPID" || { echo "REFUSED: could not stop $RPID" >&2; exit 2; }
echo "CUT stopped runner $RPID during lap $LAP of $LABEL $(date -u +%FT%TZ)"
if recorded; then
    kill -CONT "$RPID"
    echo "REFUSED: lap $LAP was recorded before the stop landed; runner resumed (lap $((LAP + 1)) runs)" >&2
    exit 3
fi

# the lap's timeout child (comm 'timeout'), started by lap_wait_watch
tpid=""
for t in /proc/"$RPID"/task/*/children; do
    for c in $(cat "$t" 2>/dev/null); do
        [ "$(cat "/proc/$c/comm" 2>/dev/null)" = timeout ] && tpid=$c
    done
done
if [ -z "$tpid" ]; then
    kill -CONT "$RPID"
    echo "REFUSED: runner $RPID has no timeout child (lap $LAP not running under it?); runner resumed" >&2
    exit 3
fi
echo "CUT lap $LAP runs under timeout pid $tpid; waiting for it to end (ceiling ${ceiling}s from $sutc, plus 300s)"

limit=$(( s0 + ceiling + 300 ))
while :; do
    tst=$(state_of "$tpid") || tst=gone
    [ "$tst" = Z ] && break
    if [ "$tst" = gone ]; then
        kill -CONT "$RPID"
        echo "REFUSED: timeout pid $tpid vanished without the runner reaping it; runner resumed" >&2
        exit 3
    fi
    if [ "$(date +%s)" -gt "$limit" ]; then
        kill -CONT "$RPID"
        echo "REFUSED: lap $LAP still running past its ceiling plus 300s; runner resumed, the queue as it was" >&2
        exit 3
    fi
    sleep 2
done

# exit status of the zombie: field 52 holds the wait status
ws=$(stat_field "$tpid" 52) || ws=""
case $ws in
    ''|*[!0-9]*) rc=unknown ;;
    *) if [ $(( ws & 127 )) = 0 ]; then rc=$(( (ws >> 8) & 255 )); else rc=$(( 128 + (ws & 127) )); fi ;;
esac

kill -KILL "$RPID"
end=$(date +%s)
con=/mxfs/evidence/lapq_${LABEL}_$LAP.console
wf=/mxfs/evidence/lapq_${LABEL}_$LAP.waits
waited=0
if [ -r "$wf" ]; then
    . tests/lib/lap_wait_bound.sh
    waited=$(lap_wait_total "$wf")
fi
r=$(grep -a '^RESULT' "$con" 2>/dev/null | tail -1 | cut -c1-300)
echo "QUEUE lap=$LAP rc=$rc wall=$(( end - s0 ))s waited=${waited}s ${r:-no RESULT line} console=$con" >> "$LOG"
pass=$(grep -a -c '^QUEUE lap=[0-9]* rc=0 ' "$LOG")
n=$(grep -a -c '^QUEUE lap=[0-9]* rc=' "$LOG")
qstart=$(grep -a '^QUEUE START' "$LOG" | tail -1)
q0=$(date -u -d "${qstart##* }" +%s 2>/dev/null) || q0=$end
echo "QUEUE DONE laps=$n pass=$pass wall=$(( end - q0 ))s $(date -u +%FT%TZ) cut=$WHY" >> "$LOG"
echo "cut $(date -u +%FT%TZ) by tests/lap_queue_cut.sh after lap $LAP (rc=$rc): $WHY" >> "$OUT"
echo "CUT DONE $LABEL after lap $LAP rc=$rc; runner $RPID killed; QUEUE DONE written $(date -u +%FT%TZ)"
