#!/bin/bash
# tests/lap_gate_audit.sh -- every ran-gate in the waiting lap-queue chain, its deadline next to its waiter's.
#
# WHY.  A waiter chained on '<pred>.log,<label>_gate.log' needs both logs done.  A ran-gate (tests/lap_gate_ran.sh)
# whose deadline falls before its waiter's writes GATE REFUSED when its predecessor finishes in the gap, and the
# waiter, and every queue behind it, then never runs.  tests/lap_queue_insert.sh once moved waiters and never gates,
# and on 2026-11-13 all 13 live gates sat 32567 s short of their waiters with nothing saying so.
#
# RULE.  A gate is OK when its deadline (its log's last 'QUEUE START gate=... bound=N <iso>': start + bound) is at
# or after its waiter's deadline (start + bound, from tests/lap_queue_insert.sh --list).  Nothing smaller is
# accepted: the waiter itself waits that long, so a gate that gives up sooner can only refuse a queue that would
# otherwise have run.  A gate log with QUEUE DONE and no process is OPEN (it holds nothing).  Anything else is a
# finding: SHORT (deadline before the waiter's), MISSING (no process and not open), DUP (two processes on one
# gate log), REFUSED (the log's newest line is GATE REFUSED).
#
# Processes are found from /proc/<pid>/stat; a command line is read only for a task already known to be a
# lap_gate_ran.sh and not in D sleep.  Read-only: it changes nothing.
#
# Usage: tests/lap_gate_audit.sh       one line per gate, then 'gates: N ok, M open, K findings'; exit 1 on a finding
set -u
cd "$(dirname "$0")/.." || exit 2
LIST=$(tests/lap_queue_insert.sh --list 2>&1) || { echo "lap_queue_insert.sh --list failed: $LIST" >&2; exit 2; }
epoch() { date -u -d "$1" +%s; }
iso() { date -u -d "@$1" +%FT%TZ; }

# gate log -> its live lap_gate_ran.sh pids (space separated)
declare -A GPIDS
for st in /proc/[0-9]*/stat; do
    p=${st#/proc/}; p=${p%/stat}
    read -r _ comm state _ 2>/dev/null < "$st" || continue
    [ "$comm" = "(lap_gate_ran.s)" ] || [ "$comm" = "(lap_gate_ran.sh)" ] || continue
    [ "$state" = D ] && { echo "note: lap_gate_ran.sh pid $p is in D sleep; its command line is not read" >&2; continue; }
    mapfile -d '' args < "/proc/$p/cmdline" 2>/dev/null || continue
    g=${args[3]:-}
    [ -n "$g" ] && GPIDS[$g]="${GPIDS[$g]:-}${GPIDS[$g]:+ }$p"
done

ok=0; open=0; bad=0
declare -A SEEN
printf '%-8s %-38s %-8s %-21s %-21s %s\n' waiter gate-log pid gate-deadline waiter-deadline verdict
while read -r w; do
    wdl=$(awk -v l="$w" '$1 == "WAITER" && $2 == l { for (i = 3; i <= NF; i++) if (index($i, "deadline=") == 1) print substr($i, 10) }' <<<"$LIST")
    after=$(awk -v l="$w" '$1 == "WAITER" && $2 == l { for (i = 3; i <= NF; i++) if (index($i, "after=") == 1) print substr($i, 7) }' <<<"$LIST")
    we=$(epoch "$wdl")
    IFS=, read -r -a logs <<<"$after"
    for g in "${logs[@]}"; do
        case $g in *_gate*.log) ;; *) continue ;; esac
        SEEN[$g]=1
        pids=${GPIDS[$g]:-}
        last=$(tail -1 "$g" 2>/dev/null)
        s=$(grep '^QUEUE START gate=' "$g" 2>/dev/null | tail -1)
        b=$(sed -n 's/.* bound=\([0-9]*\) .*/\1/p' <<<"$s"); t=${s##* }
        if [ -n "$b" ] && [ -n "$t" ]; then ge=$(( $(epoch "$t") + b )); gd=$(iso "$ge"); else ge=0; gd=-; fi
        if [ -z "$pids" ]; then
            if grep -q '^QUEUE DONE gate=' "$g" 2>/dev/null; then v=OPEN; open=$((open + 1))
            else v=MISSING; bad=$((bad + 1)); fi
            pids=-
        elif [ "$pids" != "${pids%% *}" ]; then v=DUP; bad=$((bad + 1))
        else
            case $last in
                'GATE REFUSED'*) v=REFUSED; bad=$((bad + 1)) ;;
                *) if [ "$ge" -ge "$we" ]; then v="OK (+$((ge - we)) s)"; ok=$((ok + 1))
                   else v="SHORT ($((we - ge)) s before its waiter)"; bad=$((bad + 1)); fi ;;
            esac
        fi
        printf '%-8s %-38s %-8s %-21s %-21s %s\n' "$w" "$(basename "$g")" "$pids" "$gd" "$wdl" "$v"
    done
done < <(awk '$1 == "WAITER" { print $2 }' <<<"$LIST" | sort)
# a gate process no waiter names holds nothing; listed so it is seen
for g in "${!GPIDS[@]}"; do
    [ -n "${SEEN[$g]:-}" ] || echo "note: gate process(es) ${GPIDS[$g]} on $(basename "$g") are named by no waiter (they hold nothing)"
done
echo "gates: $ok ok, $open open, $bad findings"
[ "$bad" = 0 ]
