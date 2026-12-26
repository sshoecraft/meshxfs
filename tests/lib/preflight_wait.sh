#!/bin/bash
# tests/lib/preflight_wait.sh — wait, bounded, for the host-safety preflight to
# pass, then run the command.  For lap-queue lines.
#
# WHY.  run.sh runs scripts/clyde_preflight.sh before every fleet run and aborts
# the run when it fails (rc 3).  On a host shared by several lanes the gate's
# D-state check fails for minutes at a time while another lane's prep or LUN
# bind saturates the pool drive, then passes again: lapq_spm3 (2026-11-09) lost
# its 8-node lines at 02:16Z to '70 tasks already in uninterruptible sleep (max
# 20)' and its 16-node line at 02:21Z to the same, each in under 40 s, while
# sar showed sda at 97-100 % util in exactly those minutes and at 60-80 % either
# side of them.  A lap queue moves on past such a line, so the measurement is
# simply lost.
#
# WHAT IT DOES NOT DO.  It never skips, widens or overrides the gate: it runs
# the same preflight, unchanged, and only waits for it to pass.  run.sh then
# runs its own preflight again before the fleet run, as always.  When the gate
# has not passed within the cap, the command is NOT run and this exits 3, the
# same status run.sh gives a refused preflight, with the last failure printed.
#
# The wait is another lane's load, not the lap's work, so it is written to
# MXFS_LAP_WAIT_FILE in run.sh's format ('begin <pid> <epoch> <cap s> <what>',
# 'end <pid> <epoch>'), which tests/lap_queue.sh's bound deducts
# (tests/lib/lap_wait_bound.sh).
#
# Usage: tests/lib/preflight_wait.sh <cap s> <command...>
#   PREFLIGHT_WAIT_POLL_S  seconds between attempts (default 30)
set -u
CAP=${1:?cap seconds}
shift
[ $# -gt 0 ] || { echo "preflight_wait: no command" >&2; exit 2; }
case $CAP in ''|*[!0-9]*) echo "preflight_wait: cap is not whole seconds: $CAP" >&2; exit 2 ;; esac
cd "$(dirname "$0")/../.." || exit 2
POLL=${PREFLIGHT_WAIT_POLL_S:-30}
t0=$(date +%s)
wf=${MXFS_LAP_WAIT_FILE:-}
began=0
attempt=0
while :; do
    attempt=$((attempt + 1))
    out=$(scripts/clyde_preflight.sh 2>&1)
    rc=$?
    now=$(date +%s)
    if [ "$rc" = 0 ]; then
        [ "$began" = 1 ] && [ -n "$wf" ] && echo "end $$ $(date +%s.%N)" >> "$wf"
        echo "--- preflight_wait: preflight PASS on attempt $attempt after $((now - t0)) s ---"
        break
    fi
    if [ "$began" = 0 ]; then
        began=1
        [ -n "$wf" ] && echo "begin $$ $(date +%s.%N) $CAP preflight" >> "$wf"
    fi
    reason=$(grep -E '^\s*FAIL' <<<"$out" | head -3 | tr '\n' ' ')
    echo "--- preflight_wait: attempt $attempt refused at +$((now - t0)) s: ${reason:-rc=$rc} ---"
    if [ $((now - t0 + POLL)) -gt "$CAP" ]; then
        [ -n "$wf" ] && echo "end $$ $(date +%s.%N)" >> "$wf"
        echo "--- preflight_wait: preflight did not pass within $CAP s; the command was NOT run ---"
        echo "$out" | tail -5
        exit 3
    fi
    sleep "$POLL"
done
exec "$@"
