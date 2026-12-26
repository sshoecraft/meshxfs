# lap_wait_bound.sh — bound a command by its own time, not by the time it spent
# waiting on locks other lanes hold.  Sourced.
#
# run.sh writes every wait on a lock another lane holds (the host lock behind a
# throughput row, the pool, a power-up, a run lock) to MXFS_LAP_WAIT_FILE when
# one is set ('begin <pid> <epoch> <cap s> <what>', 'end <pid> <epoch>'), and
# lap_wait_bounded below extends a lap's bound by them.  A lap script that bounded
# its prep with a bare `timeout` had them counted against its own bound: on
# 2026-10-25, with full_verify's six suites taking the host lock exclusive for
# their throughput rows, the preps of tests/fenced_ledger_rig_lap.sh waited
# 98-136 s before their first step and were killed at their 136/168 s bounds
# with the cluster formed or forming (sbk0a-c, rbz1b, rbz1c, rbzA0b, osr8a-b,
# ovd0a; D-FLEDGER-LAP-PREP-BOUND-LEAVES-NO-ROOM-FOR-THE-PREVIOUS-LAPS-WEDGED-NODES).
#
# lap_wait_bounded <bound s> <ceiling s> <wait file> <command...>
#   runs the command under `timeout -k 10 <ceiling>` with MXFS_LAP_WAIT_FILE set
#   to <wait file>, and ends it (TERM to timeout, which passes it on) once its
#   wall less the waits recorded passes <bound>.  An unended wait counts at most
#   its cap.  Returns the command's status, or 124 when either bound ended it.
#   Prints nothing; lap_wait_total <file> gives the seconds waited.
#   LAP_WAIT_BOUND=0 runs the command under `timeout -k 10 <bound>` alone, as
#   before: the control.  The control still records the waits in <wait file>, so
#   a lap it ends shows how much of its bound went to other lanes' locks.
#
# A bound inside a bound.  A lap that bounds its own prep this way runs under a
# queue that bounds the whole lap the same way (tests/lap_queue.sh over
# tests/fenced_ledger_rig_lap.sh).  The inner call points MXFS_LAP_WAIT_FILE at
# its own file, so without more the prep's waits never reached the outer file
# and the outer bound counted them against the lap: each complete line the inner
# file gains is appended to the file MXFS_LAP_WAIT_FILE named when the call was
# made, once a second while the command runs and once after it ends.  The outer
# bound sees a wait at most a second late, and the record carries its own begin
# time, so none of it is lost.  LAP_WAIT_MIRROR=0 keeps the inner waits from the
# outer file, as before: the control of that part.

lap_wait_mirror() {  # <from> <to> <lines copied>: append <from>'s complete new lines to <to>; prints the new count
    local n
    n=$(wc -l < "$1" 2>/dev/null) || n=$3
    case $n in ''|*[!0-9]*) n=$3 ;; esac
    [ "$n" -gt "$3" ] && sed -n "$(( $3 + 1 )),${n}p" "$1" >> "$2"
    echo "$n"
}

lap_wait_total() {  # <wait file>: whole seconds spent in recorded waits so far
    [ -s "$1" ] || { echo 0; return 0; }
    awk -v now="$(date +%s.%N)" '
        $1 == "begin" { b[$2] = $3; c[$2] = $4 }
        $1 == "end" && ($2 in b) { t += $3 - b[$2]; delete b[$2] }
        END {
            for (p in b) { d = now - b[p]; if (d > c[p]) d = c[p]; if (d > 0) t += d }
            printf "%d\n", t
        }' "$1"
}

# lap_wait_ext <wait file>: whole seconds by which recorded waits' caps were raised while they ran.  A taker that
#   extends its own bound (tests/lib/host_load_lock.sh: a loader after a turn) writes a fresh 'begin' line for the same
#   wait (same pid, same start) with the larger cap; the rise is what the run's hard ceiling must give it.
lap_wait_ext() {
    [ -s "$1" ] || { echo 0; return 0; }
    awk '
        $1 == "begin" { if (($2 in c) && open[$2]) { if ($4 > c[$2]) x += $4 - c[$2] } c[$2] = $4; open[$2] = 1 }
        $1 == "end" { open[$2] = 0 }
        END { printf "%d\n", x }' "$1"
}

# lap_wait_watch <deduct 1|0> <kill-after s, 0 none> <bound s> <ceiling s> <wait file> <command...>
#   the mechanism both callers share.  deduct=1 is lap_wait_bounded's bound; deduct=0 ends the
#   command at <bound> of wall alone (the ceiling is then the bound) and still records and
#   passes on its waits.  kill-after is timeout's -k: lap_wait_bounded's 10 s; 0 sends no
#   KILL, so a command ended at its bound runs its own cleanup to the end, as a bare
#   `timeout <bound>` let it.  Each caller keeps its own switch for its control.
#   LAP_WAIT_EXTENDABLE=1 (a shell variable the caller sets for a run whose lock wait can be extended, the loader laps
#   tests/lap_queue.sh runs): with deduct=1 the hard ceiling is <ceiling> + lap_wait_ext, enforced here instead of by
#   timeout's own clock (timeout then runs with duration 0 and still carries the signal to the command's group and the
#   kill-after); the bound on the run's own time is unchanged.
lap_wait_watch() {
    local deduct=$1 kafter=$2 bound=$3 ceiling=$4 wf=$5 outer=${MXFS_LAP_WAIT_FILE:-} pid t0 rc copied=0 tdur xc=0
    shift 5
    [ "$deduct" = 0 ] && ceiling=$bound
    [ "$outer" = "$wf" ] && outer=
    [ "${LAP_WAIT_MIRROR:-1}" = 0 ] && outer=
    [ "$deduct" != 0 ] && [ "${LAP_WAIT_EXTENDABLE:-0}" = 1 ] && xc=1
    tdur=$ceiling
    [ "$xc" = 1 ] && tdur=0
    : > "$wf"
    if [ "$kafter" = 0 ]; then
        MXFS_LAP_WAIT_FILE=$wf timeout "$tdur" "$@" &
    else
        MXFS_LAP_WAIT_FILE=$wf timeout -k "$kafter" "$tdur" "$@" &
    fi
    pid=$!
    t0=$(date +%s)
    while kill -0 "$pid" 2>/dev/null; do
        [ -n "$outer" ] && copied=$(lap_wait_mirror "$wf" "$outer" "$copied")
        if [ "$deduct" != 0 ] && [ $(( $(date +%s) - t0 - $(lap_wait_total "$wf") )) -gt "$bound" ]; then
            kill -TERM "$pid" 2>/dev/null
            wait "$pid"
            [ -n "$outer" ] && lap_wait_mirror "$wf" "$outer" "$copied" > /dev/null
            return 124
        fi
        if [ "$xc" = 1 ] && [ $(( $(date +%s) - t0 )) -gt $(( ceiling + $(lap_wait_ext "$wf") )) ]; then
            kill -TERM "$pid" 2>/dev/null
            wait "$pid"
            [ -n "$outer" ] && lap_wait_mirror "$wf" "$outer" "$copied" > /dev/null
            return 124
        fi
        sleep 1
    done
    wait "$pid"
    rc=$?
    [ -n "$outer" ] && lap_wait_mirror "$wf" "$outer" "$copied" > /dev/null
    return $rc
}

lap_wait_bounded() {  # <bound s> <ceiling s> <wait file> <command...>; LAP_WAIT_BOUND=0: the control
    local deduct=1
    [ "${LAP_WAIT_BOUND:-1}" = 0 ] && deduct=0
    lap_wait_watch "$deduct" 10 "$@"
}
