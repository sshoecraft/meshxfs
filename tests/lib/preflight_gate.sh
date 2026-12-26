#!/bin/bash
# tests/lib/preflight_gate.sh -- run the host-safety preflight once, and with an opt-in wait out a refusal that is
# only a busy host.  Sourced by run.sh (its preflight call) and by tests/preflight_wait_selftest.sh.
#
# WHY.  A prep refused by scripts/clyde_preflight.sh ends rc 3, and a lap queue moves on: lapq_agt13 (2026-11-19) lost
# the control arm and one fix arm of a six-arm A/B when its preps at 08:19:39Z met '115 tasks already in
# uninterruptible sleep (max 20)' while a 16-node board's heavy phase saturated sda; the same queue's prep a minute
# later passed.  The gate was right, and stays as it is: same script, same thresholds, never skipped.
#
# WHAT IS WAITED ON.  Only a refusal whose EVERY 'FAIL' line is a sampled load reading that clears by itself:
#   - '<n> tasks already in uninterruptible sleep (max <m>)'   (the D-state count)
#   - 'kernel log is producing ~<r> lines/s' and its continuation line   (the log rate)
# Any other FAIL line -- the rig HALTED, the guard not active, a tainted kernel, an SCST build or trace mask, a
# filesystem short of headroom, an unreadable log -- ends at once with the gate's status, exactly as without this.
# A busy reading that never clears (a real wedge never drops its count) ends with the gate's status after the wait,
# the last gate output printed.
#
# THE WAIT.  Opt-in only: MXFS_PREFLIGHT_BUSY_WAIT=1 (tests/lap_queue.sh exports it for its laps); without it the first
# refusal returns, as before.  Bounded by MXFS_PREFLIGHT_BUSY_WAIT_S, default the bound a lane's power-up -- the thing
# that most often makes the host busy -- holds the host for (scripts/lab_power.sh BOOT_S, 240 s), which every lap's
# ceiling already carries (tests/lap_queue.sh: bound + lock wait + 240 + 60); no number of its own.  Attempts every
# MXFS_PREFLIGHT_BUSY_POLL_S (default 15).  The wait is written to MXFS_LAP_WAIT_FILE in run.sh's format ('begin <pid>
# <epoch> <cap> preflight_busy', 'end <pid> <epoch>'), so the lap's bound does not count it and the queue's waited=
# shows it; every attempt prints a '--- preflight busy-wait:' line in the console.
#
# preflight_gate <command...>: the command's status (0 = passed, possibly after waiting).

pfg_busy_only() {  # stdin: a gate's output -> 0 when it has FAIL lines and every one is a busy-host reading
    awk '/^  FAIL  / { n++; l = substr($0, 9)
                       if (l ~ /tasks already in uninterruptible sleep/ || l ~ /^kernel log is producing ~/ ||
                           l ~ /^  something is flooding dmesg/) b++ }
         END { exit !(n > 0 && n == b) }'
}

pfg_bound() {  # the default wait: lab_power.sh's BOOT_S
    local here b
    here=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
    b=$(sed -n 's/^BOOT_S=\${[A-Z_]*:-\([0-9]*\)}.*/\1/p; s/^BOOT_S=\([0-9][0-9]*\).*/\1/p' "$here/scripts/lab_power.sh" 2>/dev/null | head -1)
    case $b in ''|*[!0-9]*) b=240 ;; esac
    echo "$b"
}

pfg_rec() {  # <begin|end> [cap]
    [ -n "${MXFS_LAP_WAIT_FILE:-}" ] || return 0
    if [ "$1" = begin ]; then echo "begin $$ $(date +%s.%N) $2 preflight_busy" >> "$MXFS_LAP_WAIT_FILE"
    else echo "end $$ $(date +%s.%N)" >> "$MXFS_LAP_WAIT_FILE"; fi
}

preflight_gate() {
    local out rc cap poll t0 now n=1 why
    out=$("$@" 2>&1); rc=$?
    printf '%s\n' "$out"
    [ "$rc" = 0 ] && return 0
    [ "${MXFS_PREFLIGHT_BUSY_WAIT:-0}" = 1 ] || return "$rc"
    if ! pfg_busy_only <<<"$out"; then
        echo "--- preflight busy-wait: refused for a cause that is not a busy host; not waited on ---"
        return "$rc"
    fi
    cap=${MXFS_PREFLIGHT_BUSY_WAIT_S:-$(pfg_bound)}
    poll=${MXFS_PREFLIGHT_BUSY_POLL_S:-15}
    case $cap in ''|*[!0-9]*) cap=$(pfg_bound) ;; esac
    case $poll in ''|*[!0-9]*|0) poll=15 ;; esac
    t0=$(date +%s)
    pfg_rec begin "$cap"
    while :; do
        why=$(grep -E '^  FAIL  ' <<<"$out" | head -2 | sed 's/^  FAIL  //' | tr '\n' ' ')
        now=$(date +%s)
        if [ $(( now - t0 + poll )) -gt "$cap" ]; then
            pfg_rec end
            echo "--- preflight busy-wait: the busy host did not clear within ${cap} s ($n attempts); last gate output: ---"
            printf '%s\n' "$out" | tail -6
            return "$rc"
        fi
        echo "--- preflight busy-wait: attempt $n refused at +$(( now - t0 )) s for a busy host only ($why); retrying in ${poll} s (bound ${cap} s) ---"
        sleep "$poll"
        n=$(( n + 1 ))
        out=$("$@" 2>&1); rc=$?
        if [ "$rc" = 0 ]; then
            pfg_rec end
            echo "--- preflight busy-wait: the gate passed on attempt $n after $(( $(date +%s) - t0 )) s ---"
            printf '%s\n' "$out" | tail -2
            return 0
        fi
        if ! pfg_busy_only <<<"$out"; then
            pfg_rec end
            echo "--- preflight busy-wait: attempt $n refused for a cause that is not a busy host; not waited on further ---"
            printf '%s\n' "$out"
            return "$rc"
        fi
    done
}
