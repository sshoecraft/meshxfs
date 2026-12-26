#!/bin/bash
# tests/lap_queue_chain.sh — wait for a running lap queue to finish, then start
# the next one.  The rig is serial and a lap re-preps the whole fleet, so two
# queues must never overlap; this is the gate that enforces that and nothing
# else.
#
# WHY IT IS A SEPARATE FILE AND NOT AN OPTION ON lap_queue.sh.  The chaining
# need arises exactly while a queue is RUNNING, and bash re-reads a script file
# by byte offset as it executes: inserting lines into tests/lap_queue.sh while
# an instance of it is driving a three-hour queue shifts every offset after the
# insertion and can make that instance resume mid-file.  A new file cannot do
# that to a running one.
#
# THE WAIT IS BOUNDED AND THE BOUND IS NOT THIS SCRIPT'S TO INVENT.  It is the
# SUM OF THE PRECEDING QUEUE'S OWN LAP CEILINGS: every lap there ends by its
# ceiling (tests/lap_queue.sh: its bound + the line's MXFS_CONFIG_LOCK_WAIT_S +
# 300 s for a power-up's hold and the pool lock, printed on its 'starting'
# line), so that sum is the longest that queue can possibly take, and a wait
# that outlives it is waiting for something that can no longer arrive.
# Reaching the bound is a REFUSAL, never a start — beginning a lap while
# another queue may still be driving the fleet would run two at once, which
# every harness in this directory is written on the assumption cannot happen.
# A refusal leaves the rig alone and says so; it never widens itself.
#
# THE PRECEDING QUEUE MUST ACTUALLY BE THE ONE NAMED.  The log is appended to,
# so a stale 'QUEUE DONE' from an earlier run of the same label would let this
# start immediately while the current one is still going.  The line this waits
# for must therefore come AFTER the newest 'QUEUE START', and that is what is
# tested.
#
# SEVERAL QUEUES MAY BE WAITED FOR.  <after-log> may name several logs joined
# by commas, for a queue that must not share the pool disk with any of the
# queues running in parallel before it; it starts when every one of them has
# written its 'QUEUE DONE'.  Those queues run side by side, so the bound is
# then the LARGEST of their lap-ceiling sums, not their total.
#
# Usage: nohup setsid tests/lap_queue_chain.sh \
#            <after-log>[,<after-log>...] <after-bound-s> <label> <queue-file> \
#            > /mxfs/evidence/lapq_<label>.out 2>&1 &
set -u
cd "$(dirname "$0")/.." || exit 2
. tests/lib/lap_wait_bound.sh
# THE BOUND ALSO COVERS THE PREDECESSOR'S LOCK WAITS.  A lap's ceiling does not count the time it waits on another
# lane's lock (a configuration's run lock, the host-load lock behind a loaded lap); its queue records those waits
# (waited= on each lap's line, the running lap's <log>_<n>.waits), and the predecessor's laps run that much longer
# than their ceilings sum.  The waiter's deadline is therefore the given bound plus the waits the predecessor has
# recorded so far (the largest such sum of several logs, which run side by side).  Without that, lapq_sen2's waiter
# was REFUSED at 2026-11-20T08:15Z while lapq_mlp3, a queue of 1-9 s probes each waiting 724-1633 s behind a loaded
# lane's laps, was still running normally (D-HOST-LOAD-LOCK-GIVES-EVERY-OTHER-LANE-ONE-LAP-PER-LOADED-LAP).
# LAPQC_WAIT_EXTEND=0: the given bound alone, the control.  --pred-waits <log>[,<log>...] prints the seconds.
pred_waits() {  # <log>[,<log>...]: the largest recorded-wait sum since each log's newest QUEUE START
    local f n best=0 t lw
    IFS=, read -r -a pw_logs <<< "$1"
    for f in "${pw_logs[@]}"; do
        [ -f "$f" ] || continue
        t=$(awk '/^QUEUE START/ { s = 0; run = "" }
                 /^QUEUE lap=[0-9]+ starting/ { sub(/^QUEUE lap=/, ""); split($0, a, " "); run = a[1] }
                 /^QUEUE lap=[0-9]+ rc=/ { if (match($0, / waited=[0-9]+s/)) s += substr($0, RSTART + 8, RLENGTH - 9); run = "" }
                 END { printf "%d %s\n", s, run }' "$f")
        n=${t#* }; t=${t%% *}
        if [ -n "$n" ]; then
            lw=$(lap_wait_total "${f%.log}_$n.waits")
            t=$(( t + ${lw:-0} ))
        fi
        [ "$t" -gt "$best" ] && best=$t
    done
    echo "$best"
}
if [ "${1:-}" = --pred-waits ]; then pred_waits "${2:?log}"; exit 0; fi
# No apostrophe in any of these messages.  The word after ':?' goes through
# quote removal, so a lone ' in it opens a quote that runs on into the NEXT
# line and swallows the assignment there: written as "the running queue's log"
# this consumed the AFTER_BOUND line entirely and the script died on an unbound
# variable it appeared to set two lines earlier.
AFTER_LOG=${1:?the log of the queue to wait for, /mxfs/evidence/lapq_LABEL.log, or several joined by commas}
AFTER_BOUND=${2:?the sum of the lap ceilings in that queue, or the largest such sum of several, in seconds}
LABEL=${3:?label for the queue to start}
QFILE=${4:?queue file for the queue to start}
case $AFTER_BOUND in
    ''|*[!0-9]*) echo "the after-bound must be a number of seconds: [$AFTER_BOUND]" >&2; exit 2 ;;
esac
[ -r "$QFILE" ] || { echo "no such queue file: $QFILE" >&2; exit 2; }

# The queue file is validated by lap_queue.sh itself, which refuses a queue
# whose entries are not all runnable BEFORE it starts any of them.  Discovering
# a bad queue file three hours from now, after the wait, would waste the whole
# gap; so run that validation here too, on a queue of zero laps it cannot
# start, by checking the same two things for each line.
n=0
while IFS= read -r line || [ -n "$line" ]; do
    stripped=${line#"${line%%[![:space:]]*}"}
    case $stripped in ''|'#'*) continue ;; esac
    case $stripped in
        *[[:space:]]*) ;;
        *) echo "queue line is a bound with no command: [$line]" >&2; exit 2 ;;
    esac
    bound=${stripped%%[[:space:]]*}
    cmd=${stripped#*[[:space:]]}
    # the same strip lap_queue.sh does: a bound padded with two spaces
    # ("950  tests/...") otherwise leaves the command starting with a blank,
    # the VAR=value skip below never matches, and the script name reads as
    # empty — refused here as unrunnable while lap_queue.sh would run it.
    cmd=${cmd#"${cmd%%[![:space:]]*}"}
    case $bound in
        ''|*[!0-9]*) echo "queue line has no numeric bound: [$line]" >&2; exit 2 ;;
    esac
    # the script is the first word that is not VAR=value, the parse
    # tests/lap_queue.sh uses: only the leading word is tested.  Matched against
    # the whole remaining command, an '=' anywhere later in the line made every
    # word before it look like an assignment ("scripts/lab_power.sh down a b <
    # /dev/null; NAME=v tests/x.sh" named '<' as the script and was refused).
    # LAPQC_LEADING_WORD=0 is the old whole-line match, the control.
    script=$cmd
    if [ "${LAPQC_LEADING_WORD:-1}" = 0 ]; then
        while :; do
            case $script in
                [A-Za-z_]*=*) script=${script#* } ;;
                *) break ;;
            esac
        done
    else
        while :; do
            w=${script%% *}
            case ${w%%=*} in
                "$w"|''|[!A-Za-z_]*|*[!A-Za-z0-9_]*) break ;;
            esac
            [ "$w" = "$script" ] && break
            script=${script#* }
        done
    fi
    script=${script%% *}
    [ -x "$script" ] || { echo "queue line names a script that is not executable: [$script] from [$line]" >&2; exit 2; }
    n=$((n+1))
done < "$QFILE"
[ "$n" -gt 0 ] || { echo "queue file has no laps: $QFILE" >&2; exit 2; }
echo "chain: $QFILE holds $n runnable lap(s); waiting for $AFTER_LOG to finish (bound ${AFTER_BOUND}s)" >&2

# 'QUEUE DONE' counts only if it is newer than the newest 'QUEUE START': the
# log is append-only across runs of the same label.  Every log named must
# show one.
IFS=, read -r -a AFTER_LOGS <<< "$AFTER_LOG"
[ "${#AFTER_LOGS[@]}" -gt 0 ] || { echo "no log to wait for: [$AFTER_LOG]" >&2; exit 2; }
done_after_start() {
    local f
    for f in "${AFTER_LOGS[@]}"; do
        awk '/^QUEUE START/ { d = 0 } /^QUEUE DONE/ { d = 1 } END { exit d ? 0 : 1 }' "$f" 2>/dev/null || return 1
    done
    return 0
}
w0=$(date +%s)
until done_after_start; do
    ext=0
    [ "${LAPQC_WAIT_EXTEND:-1}" != 0 ] && ext=$(pred_waits "$AFTER_LOG")
    if [ $(( $(date +%s) - w0 )) -ge $(( AFTER_BOUND + ext )) ]; then
        echo "REFUSED: $AFTER_LOG has written no 'QUEUE DONE' in ${AFTER_BOUND}s plus the ${ext}s its laps recorded waiting on other lanes' locks, which is the longest that queue can run under its own lap ceilings.  The fleet may still be in use, so nothing is started here; find out what that queue is doing." >&2
        exit 2
    fi
    sleep 30
done
# A queue file carrying a '#@after-ran' line starts only when every queue it
# waited for actually ran: its newest 'QUEUE DONE' counts at least one lap and
# no 'refused='.  A queue the pool refused writes 'QUEUE DONE laps=0 ...
# refused=pool' at once, and a queue meant to run beside it (sharing its window)
# would otherwise start into the fleet the refused queue still needs.  The
# directive lives in the queue file, not in this waiter's environment, so a
# waiter restarted by tests/lap_queue_insert.sh keeps it.
if grep -q '^#@after-ran' "$QFILE"; then
    for f in "${AFTER_LOGS[@]}"; do
        last=$(grep '^QUEUE DONE' "$f" | tail -1)
        case $last in
            *' laps=0 '*|*refused=*)
                echo "REFUSED: $f ended without running ($last) and $QFILE requires it to have run (#@after-ran); nothing is started" >&2
                exit 2 ;;
        esac
    done
fi
echo "chain: $AFTER_LOG reached QUEUE DONE after $(( $(date +%s) - w0 ))s — starting $LABEL" >&2
exec tests/lap_queue.sh "$LABEL" "$QFILE"
