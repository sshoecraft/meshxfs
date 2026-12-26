#!/bin/bash
# tests/lap_chain_rebound.sh [--go] <head-label> -- re-arm everything in the waiting lap-queue chain downstream of
# <head-label> with deadlines that cover what now runs ahead of it, changing nothing else.
#
# WHY.  A waiter (tests/lap_queue_chain.sh) gives up at its deadline (its start + bound), and a ran-gate
# (tests/lap_gate_ran.sh) writes GATE REFUSED at its own.  Either way the queue behind it silently never runs.
# tests/lap_queue_insert.sh widens the chain behind an insertion; a queue placed by hand (killing one waiter and
# starting it elsewhere) does not, and on 2026-11-09 lapq_spm6 and lapq_rcb7 (about 59,000 s of lap ceilings) went in
# ahead of lapq_scd1 while frs1 .. rdf2 behind it kept deadlines set before them.
#
# WHAT.  <head-label> is a waiter left as it is.  The tool walks the chain from it BY ITSELF, to its end: every live
# waiter that waits, directly or through other waiters, for the head's log is re-checked, each after all of its
# predecessors (a topological order over the waiters' after-lists).  It once took a hand-typed label list, and a
# partial list twice left a waiter downstream of the change short (frs1 after gcr1w4, sssc7 after frs1, 2026-11-09);
# labels given after the head are now ignored, with a note.  A label's predecessors are read from its own waiter's
# after-list (each
# /mxfs/evidence/lapq_<p>.log in it; gate logs are not predecessors), so a queue that waits for two (pvb8 waits for
# dpq1w4 AND bir1) takes the latest of them:
#   new deadline = max over predecessors p that are still waiting of (p's deadline + p's lap-ceiling sum)
# where p's deadline is its new one if p was re-bounded earlier in this run, else its current one, and the ceiling sum
# is each lap line's bound + 300 s (as tests/lap_queue.sh enforces) from /mxfs/evidence/lapq_<p>.queue.  A predecessor
# that is not waiting (running, or done) adds no term; a label none of whose predecessors is waiting is left as it is.
# The deadline is never shortened: when the waiter's current deadline is later, it is kept and only carried forward.  When it grows,
# the waiter is restarted with exactly its after-list, label and queue file and the new bound (deadline - now), and
# every ran-gate in its after-list (a lap_gate_ran.sh whose gate log is one of the waiter's logs) is restarted with
# its own after-log and gate log and the same bound.  Each restarted process's .out gets one line saying so.
#
# A label that is not a waiter, has two waiters, or whose gate process is missing stops the whole run before anything
# is changed.  Processes are found from /proc/<pid>/stat; a command line is read only for a task already known to be
# one, and not in D sleep.  Without --go it prints the plan and changes nothing.
#
# --gates-only restarts no waiter at all: every waiter keeps the deadline it has, and only ran-gates whose deadline
# is short of that (their waiter's CURRENT deadline) are restarted, at the waiter's deadline.  It is the repair for
# gates left behind by tests/lap_queue_insert.sh before that script re-bounded gates itself (2026-11-13: 13 gates
# 32567 s short after lig4 and csd7 went in), where the waiters were already right and restarting one for a 1 s
# rounding difference in its computed start would only add risk.
#
# Usage: tests/lap_chain_rebound.sh scd1                     (the plan)
#        tests/lap_chain_rebound.sh --go scd1                (apply it)
#        tests/lap_chain_rebound.sh [--go] --gates-only scd1 (gates only; waiters untouched)
set -u
cd "$(dirname "$0")/.." || exit 2
E=/mxfs/evidence
GO=0
GATESONLY=0
while :; do
    case ${1:-} in
        --go) GO=1; shift ;;
        --gates-only) GATESONLY=1; shift ;;
        *) break ;;
    esac
done
[ $# -ge 1 ] || { echo "usage: $0 [--go] [--gates-only] <head-label>" >&2; exit 2; }
HEAD=$1; shift
[ $# -gt 0 ] && echo "note: the chain is walked from $HEAD by itself; the labels given after it ($*) are not used"

LIST=$(tests/lap_queue_insert.sh --list 2>&1) || { echo "lap_queue_insert.sh --list failed: $LIST" >&2; exit 2; }
field() {  # <label> <key> -> that key's value on the label's WAITER line
    awk -v l="$1" -v k="$2" '$1 == "WAITER" && $2 == l { for (i = 3; i <= NF; i++) if (index($i, k "=") == 1) { print substr($i, length(k) + 2); exit } }' <<<"$LIST"
}
nwait() { awk -v l="$1" '$1 == "WAITER" && $2 == l' <<<"$LIST" | grep -c .; }
ceiling() {  # <label> -> its queue's lap-ceiling sum
    # Each lap's ceiling as tests/lap_queue.sh enforces it: bound + the line's leading MXFS_CONFIG_LOCK_WAIT_S + 300.
    # It once summed bound + 300 alone, so every queue whose preps carry MXFS_CONFIG_LOCK_WAIT_S=600 came out short
    # (lapq_drc32c: 6680 s against the 8360 s its laps may really take), and a waiter behind it would refuse while
    # its predecessor was still legitimately running.
    local q=$E/lapq_$1.queue
    # A queue file need not live under $E: lapq_bfw's waiter runs tests/queues/boot_fence_wait_bound.queue, and
    # with only $E/lapq_<label>.queue tried every rebound whose walk reached bfw exited 2 having applied nothing
    # (2026-11-15).  The waiter's own command line names its queue (lap_queue_chain.sh <after> <bound> <label>
    # <queue>); it is read only for a live waiter not in D sleep, as gate_pid does.
    [ -r "$q" ] || q=$(waiter_queue "$1")
    [ -n "$q" ] && [ -r "$q" ] || { echo "no queue file for $1 ($E/lapq_$1.queue, nor one named by its waiter)" >&2; return 1; }
    awk '/^[[:space:]]*#/ || NF == 0 { next }
         $1 ~ /^[0-9]+$/ {
             lw = 0
             for (i = 2; i <= NF; i++) {
                 if ($i !~ /^[A-Za-z_][A-Za-z0-9_]*=/) break
                 if (index($i, "MXFS_CONFIG_LOCK_WAIT_S=") == 1) { v = substr($i, 25); if (v ~ /^[0-9]+$/) lw = v }
             }
             s += $1 + lw + 300
         }
         END { print s + 0 }' "$q"
}
# waiter_queue <label>: the queue file argument of the label's live waiter (its pid from --list), or nothing
waiter_queue() {
    local p state args
    p=$(field "$1" pid)
    [ -n "$p" ] && [ -r "/proc/$p/stat" ] || return 0
    read -r _ _ state _ 2>/dev/null < "/proc/$p/stat" || return 0
    [ "$state" = D ] && return 0
    mapfile -d '' args < "/proc/$p/cmdline" 2>/dev/null || return 0
    case ${args[0]##*/} in lap_queue_chain.sh) echo "${args[4]:-}" ;; bash|sh) echo "${args[5]:-}" ;; esac
}
epoch() { date -u -d "$1" +%s; }
iso() { date -u -d "@$1" +%FT%TZ; }
# pid of the lap_gate_ran.sh whose second argument is <gate-log>, or nothing
gate_pid() {
    local g=$1 p st comm state args
    for st in /proc/[0-9]*/stat; do
        p=${st#/proc/}; p=${p%/stat}
        read -r _ comm state _ 2>/dev/null < "$st" || continue
        [ "$comm" = "(lap_gate_ran.s)" ] || [ "$comm" = "(lap_gate_ran.sh)" ] || continue
        [ "$state" = D ] && continue
        mapfile -d '' args < "/proc/$p/cmdline" 2>/dev/null || continue
        [ "${args[3]:-}" = "$g" ] && { echo "$p"; return 0; }
    done
    return 0
}
# a gate's deadline: its log's last 'QUEUE START gate=... bound=N <iso>' line (tests/lap_gate_ran.sh writes it at start)
gate_deadline() {
    local s b t
    s=$(grep '^QUEUE START gate=' "$1" 2>/dev/null | tail -1)
    b=$(sed -n 's/.* bound=\([0-9]*\) .*/\1/p' <<<"$s"); t=${s##* }
    [ -n "$b" ] && [ -n "$t" ] || { echo 0; return; }
    echo $(( $(epoch "$t") + b ))
}

case $(nwait "$HEAD") in
    1) ;;
    0) echo "note: $HEAD is not waiting (running or done): its dependents get no term from it, and the walk goes on below them" ;;
    *) echo "head $HEAD has more than one waiter: refused" >&2; exit 2 ;;
esac
# every waiter's deadline as --list has it; a label re-bounded below gets its new one here, so a later label that
# waits for it computes from the new value
declare -A DL
for w in $(awk '$1 == "WAITER" { print $2 }' <<<"$LIST"); do DL[$w]=$(epoch "$(field "$w" deadline)"); done
# THE WALK: every waiter's predecessors (the lapq_<p>.log entries of its after-list, gate logs excluded); the set of
# waiters downstream of the head (any predecessor already in the set, repeated until nothing joins); then a
# topological order over that set (a waiter is placed once every predecessor of it that is in the set is placed).
declare -A PREDS INSET DONE
for w in "${!DL[@]}"; do
    ps=""
    IFS=, read -r -a logs <<<"$(field "$w" after)"
    for g in "${logs[@]}"; do
        case $g in *_gate*.log) continue ;; esac
        p=$(basename "$g" .log); ps="$ps ${p#lapq_}"
    done
    PREDS[$w]=$ps
done
INSET[$HEAD]=1; DONE[$HEAD]=1
# A queue already running or done is not a waiter, so the walk could not cross it (agn1 -> dpq1w4+bir1 running ->
# pvb8 ...).  Every such queue named in a waiter's after-list is a root as well: nothing ahead of it can be
# re-bounded, and re-checking what waits on it only ever extends a deadline.
for w in "${!PREDS[@]}"; do
    for p in ${PREDS[$w]}; do
        [ -z "${DL[$p]:-}" ] && { INSET[$p]=1; DONE[$p]=1; }
    done
done
grew=1
while [ "$grew" = 1 ]; do
    grew=0
    for w in "${!PREDS[@]}"; do
        [ -n "${INSET[$w]:-}" ] && continue
        for p in ${PREDS[$w]}; do
            if [ -n "${INSET[$p]:-}" ]; then INSET[$w]=1; grew=1; break; fi
        done
    done
done
ORDER=()
left=0
for w in "${!INSET[@]}"; do [ -z "${DONE[$w]:-}" ] && left=$((left + 1)); done
while [ "$left" -gt 0 ]; do
    placed=0
    for w in $(printf '%s\n' "${!INSET[@]}" | sort); do
        [ -n "${DONE[$w]:-}" ] && continue
        ok=1
        for p in ${PREDS[$w]}; do
            [ -n "${INSET[$p]:-}" ] && [ -z "${DONE[$p]:-}" ] && { ok=0; break; }
        done
        [ "$ok" = 1 ] || continue
        ORDER+=("$w"); DONE[$w]=1; left=$((left - 1)); placed=1
    done
    [ "$placed" = 1 ] || { echo "the waiters downstream of $HEAD wait on each other in a cycle: refused, nothing changed" >&2; exit 2; }
done
echo "chain from $HEAD (${#ORDER[@]} waiter(s)): ${ORDER[*]}"
now=$(date +%s)
PLAN=()
for l in "${ORDER[@]}"; do
    [ "$(nwait "$l")" = 1 ] || { echo "$l is not exactly one waiter: refused, nothing changed" >&2; exit 2; }
    pid=$(field "$l" pid); after=$(field "$l" after); cur=${DL[$l]}
    # predecessors: the lapq_<p>.log entries of the after-list that are still waiting
    want=0; why=""
    IFS=, read -r -a logs <<<"$after"
    for g in "${logs[@]}"; do
        case $g in *_gate*.log) continue ;; esac
        p=$(basename "$g" .log); p=${p#lapq_}
        if [ -z "${DL[$p]:-}" ]; then
            # not waiting: running (its log's last QUEUE START is newer than its last QUEUE DONE) ends by its start
            # plus its ceiling sum; done adds no term
            st=$(grep -a '^QUEUE START' "$g" 2>/dev/null | tail -1 | grep -o '[0-9-]*T[0-9:]*Z$')
            dn=$(grep -a -n '^QUEUE DONE' "$g" 2>/dev/null | tail -1 | cut -d: -f1)
            sn=$(grep -a -n '^QUEUE START' "$g" 2>/dev/null | tail -1 | cut -d: -f1)
            if [ -n "$st" ] && [ "${sn:-0}" -gt "${dn:-0}" ]; then
                c=$(ceiling "$p") || exit 2
                t=$(( $(epoch "$st") + c ))
                why="$why $p:running-since-$st+${c}s"
                [ "$t" -gt "$want" ] && want=$t
            else
                why="$why $p:not-waiting"
            fi
            continue
        fi
        c=$(ceiling "$p") || exit 2
        t=$(( DL[$p] + c ))
        why="$why $p:$(iso "${DL[$p]}")+${c}s"
        [ "$t" -gt "$want" ] && want=$t
    done
    if [ "$want" = 0 ]; then
        echo "$l: no predecessor still waiting ($why ); deadline $(iso "$cur") left as it is"
        continue
    fi
    pred=$why; pdl=$want
    q=$E/lapq_$l.queue
    mapfile -d '' args < "/proc/$pid/cmdline" 2>/dev/null
    [ "${args[2]:-}" = "$after" ] && [ "${args[4]:-}" = "$l" ] || { echo "$l: waiter $pid's command line does not match --list ([${args[*]:-}]): refused" >&2; exit 2; }
    q=${args[5]:-$q}
    if [ "$want" -gt "$cur" ] && [ "$GATESONLY" = 0 ]; then D=$want; rw=1; else D=$cur; rw=0; fi
    gates=""; gnote=""
    IFS=, read -r -a logs <<<"$after"
    for g in "${logs[@]}"; do
        case $g in *_gate*.log)
            gp=$(gate_pid "$g")
            if [ -z "$gp" ]; then
                if grep -q '^QUEUE DONE gate=' "$g" 2>/dev/null; then gnote="$gnote $(basename "$g")=open"; continue; fi
                echo "$l: no gate process for $g and it has not opened: refused, nothing changed" >&2; exit 2
            fi
            gdl=$(gate_deadline "$g")
            if [ "$gdl" -lt "$D" ]; then gates="$gates $gp:$g"; gnote="$gnote $(basename "$g")=$(iso "$gdl")->restart"
            else gnote="$gnote $(basename "$g")=$(iso "$gdl")-ok"; fi ;;
        esac
    done
    if [ "$rw" = 1 ]; then
        echo "$l: deadline $(iso "$cur") -> $(iso "$D") (max of$pred); bound $((D - now)); gates:${gnote:- none}"
    elif [ "$want" -gt "$cur" ]; then
        echo "$l: deadline $(iso "$cur") kept (--gates-only; the walk wants $(iso "$want"), $((want - cur)) s later, max of$pred); gates:${gnote:- none}"
    else
        echo "$l: deadline $(iso "$cur") kept (already >= $(iso "$want"), max of$pred); gates:${gnote:- none}"
    fi
    [ "$rw" = 1 ] || [ -n "$gates" ] && PLAN+=("$l|$pid|$after|$q|$((D - now))|$D|$rw|$gates")
    DL[$l]=$D
done
[ "$GO" = 1 ] || { echo "plan only (no --go): nothing changed"; exit 0; }

stamp=$(date -u +%FT%TZ)
for p in "${PLAN[@]}"; do
    IFS='|' read -r l pid after q bound want rw gates <<<"$p"
    for gg in $gates; do
        gp=${gg%%:*}; g=${gg#*:}
        mapfile -d '' ga < "/proc/$gp/cmdline" 2>/dev/null
        ga_after=${ga[2]:-}
        [ -n "$ga_after" ] || { echo "$l: gate $gp for $g vanished before its restart; the waiter is left unchanged" >&2; continue 2; }
        kill -TERM -- "-$gp" 2>/dev/null || kill -TERM "$gp"
        echo "re-bounded $stamp by tests/lap_chain_rebound.sh: gate $g restarted on $ga_after, bound $bound" >> "${g%.log}.out"
        setsid nohup tests/lap_gate_ran.sh "$ga_after" "$g" "$bound" >> "${g%.log}.out" 2>&1 < /dev/null &
    done
    [ -n "$gates" ] && echo "$l: gate(s) restarted (bound $bound)"
    [ "$rw" = 1 ] || continue
    kill -TERM -- "-$pid" 2>/dev/null || kill -TERM "$pid"
    echo "re-bounded $stamp by tests/lap_chain_rebound.sh: deadline $(iso "$want"), bound $bound, after unchanged" >> "$E/lapq_$l.out"
    setsid nohup tests/lap_queue_chain.sh "$after" "$bound" "$l" "$q" >> "$E/lapq_$l.out" 2>&1 < /dev/null &
    echo "$l: waiter restarted (bound $bound)"
done
# tests/lap_queue_insert.sh --list counts a waiter only once its parent is pid 1, i.e. after this script exits:
# listed from here, the waiters just restarted would be missing.
echo "done: run tests/lap_queue_insert.sh --list now to see the restarted waiters"
