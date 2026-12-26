#!/bin/bash
# tests/lap_queue_insert.sh — put a new lap queue into the chain of waiting
# queues at one place: it starts when the queue it follows finishes, the queue
# that followed that one now follows it, and every queue behind waits longer by
# exactly the new queue's lap-ceiling sum.
#
#   tests/lap_queue_insert.sh [--go] <label> <queue-file> <after-log> <next-label> <why>
#   tests/lap_queue_insert.sh [--go] --remove <label> <why>
#   tests/lap_queue_insert.sh --list      every waiter: label, pid, logs, bound, deadline
#
#   --remove      takes a queue still waiting to start out of the chain: its waiter
#                 is stopped, and every waiter that waits for its log waits instead
#                 for the log(s) it waited for, each keeping its own deadline (the
#                 chain ahead of it lost a queue, so it can only finish sooner; no
#                 bound is widened).  Its queue file stays and its .out says when
#                 and why.  The way to move a waiting label elsewhere: remove it,
#                 then insert it where it goes (a label has one waiter at a time,
#                 so an insert of a label still waiting is refused).
#
#   <after-log>   the log the new queue waits for, /mxfs/evidence/lapq_X.log, the
#                 queue now running or one still waiting
#   <next-label>  the queue whose waiter waits for <after-log> now: restarted to
#                 wait for /mxfs/evidence/lapq_<label>.log instead; - when
#                 nothing waits for it, to append at the end of the chain
#   <why>         one line, written into every restarted waiter's .out
#
# Without --go it prints the plan and changes nothing.
#
# WHY A SCRIPT.  Each insertion was done by hand, as a shell block typed into a
# session: kill seven waiters, recompute seven bounds, start eight.  The first
# such block matched its waiters with the wrong field numbers and refused; an
# earlier one, written as a loop over every process whose command line matched,
# also caught a waiter's own short-lived forked subshell (a forked bash keeps its
# parent's command line) and started the next queue's waiter twice — two queues
# that would both have started on the same fleet the moment their predecessor
# finished.
#
# WAITERS.  A waiter is a tests/lap_queue_chain.sh started under setsid: its
# parent is pid 1 and its command is exactly `bash tests/lap_queue_chain.sh
# <after-log> <bound> <label> <queue>`.  They are found from /proc/<pid>/stat
# alone (comm, state, parent), which never touches another task's memory; the
# command line is read only for a task already known to be one, not in D sleep
# (reading a wedged task's command line blocks the reader for good).  A forked
# subshell has the waiter as its parent, so it is never taken for one.  Two
# waiters on one label is refused outright: that is the duplicate above, and
# which of them is right is not this script's to guess.
#
# BOUNDS.  A waiter's bound is the longest its predecessor chain can still run
# (tests/lap_queue_chain.sh), so what matters is its DEADLINE: start + bound.
#   new queue   waits for <after-log> with the deadline <next-label>'s waiter had
#               for it: it takes that place in the line, and the queue it waits
#               for has to be done by the same time as before
#   next-label  waits for the new queue's log; deadline moved out by ADD
#   behind it   every waiter that waits, directly or through others, for
#               next-label: same logs, deadline moved out by ADD
# ADD is the new queue's lap-ceiling sum, each lap's ceiling as tests/lap_queue.sh
# computes it: bound + the line's MXFS_CONFIG_LOCK_WAIT_S + 240 + 60.  Nothing
# here widens a bound beyond that sum; a deadline already past is refused, since
# the waiter on it is about to refuse anyway and its predecessor is overdue.
#
# GATES.  A waiter may also wait for a ran-gate's log (lapq_<label>_gate.log,
# written by tests/lap_gate_ran.sh, which opens only when its own after-log's
# queue really ran and writes GATE REFUSED at its own deadline).  Every gate in
# the after-list of a waiter this script restarts is re-bounded with it: when
# the gate's deadline (its log's last 'QUEUE START gate=... bound=N <iso>') is
# short of the waiter's new deadline, the gate is restarted on its own after-log
# with the waiter's new bound, so it never gives up before its waiter does.  It
# once moved only waiters, and on 2026-11-13, after lig4 and csd7 went in, all 13
# live gates sat 32567 s short of their waiters: a predecessor finishing in that
# gap would have refused its queue and every queue behind it.  A gate whose
# after-log is the log the change takes out of that waiter's line (an insert:
# <after-log>, for <next-label>'s gate; a removal: the removed queue's log) is
# restarted on the log that replaces it, or it would keep proving the old
# predecessor ran (insert) or never open at all (removal).  A gate log with no
# process is fine only once it has opened (QUEUE DONE); otherwise the plan is
# refused before anything changes.
#
# RACE.  A waiter whose predecessor finishes execs tests/lap_queue.sh in place,
# keeping its pid.  Killing that pid's group then would stop a queue that is
# driving the fleet.  So the plan is refused when any waiter it would restart
# has a predecessor log already showing QUEUE DONE, and each pid is checked to
# still be a waiter immediately before its signal.
set -u
cd "$(dirname "$0")/.." || exit 2
GO=0
LIST=0
REMOVE=0
case ${1:-} in
    --go) GO=1; shift ;;
    --list) LIST=1 ;;
esac
[ "${1:-}" = --remove ] && { REMOVE=1; shift; }
EV=/mxfs/evidence

die() { echo "REFUSED: $*" >&2; exit 2; }

# A log whose newest QUEUE START is followed by a QUEUE DONE: its queue has
# finished, and a waiter on it may be exec'ing its own queue right now.
done_after_start() {
    awk '/^QUEUE START/ { d = 0 } /^QUEUE DONE/ { d = 1 } END { exit d ? 0 : 1 }' "$1" 2>/dev/null
}

# After waiters are restarted (NEWPID: label -> pid): each new one is alive and a
# waiter, and every label has exactly one waiter.  Exits the script.
verify_new_waiters() {
    local l p s d rest bad=0
    local -a f a
    local -A CNT
    sleep 3
    for l in "${!NEWPID[@]}"; do
        p=${NEWPID[$l]}
        s=$(cat "/proc/$p/stat" 2>/dev/null) || { echo "FAILED: the new waiter for $l (pid $p) exited: $(tail -1 "$EV/lapq_$l.out")"; bad=1; continue; }
        case $s in *' (lap_queue_chain) '*) ;; *) echo "FAILED: pid $p for $l is not a waiter"; bad=1; continue ;; esac
        echo "started $l pid=$p: $(tail -1 "$EV/lapq_$l.out" | cut -c1-200)"
    done
    # One waiter per label, counted again from /proc.  The waiters started above are
    # this script's children until it exits (setsid makes a session, not a new
    # parent), so here a waiter's parent is pid 1 or this script.
    for d in /proc/[0-9]*; do
        s=$(cat "$d/stat" 2>/dev/null) || continue
        case $s in *' (lap_queue_chain) '*) ;; *) continue ;; esac
        rest=${s##*') '}
        read -r -a f <<< "$rest"
        [ "${f[1]}" = 1 ] || [ "${f[1]}" = $$ ] || continue
        mapfile -d '' -t a < "$d/cmdline" 2>/dev/null || continue
        [ "${#a[@]}" = 6 ] || continue
        CNT[${a[4]}]=$(( ${CNT[${a[4]}]:-0} + 1 ))
    done
    for l in "${!NEWPID[@]}"; do
        [ "${CNT[$l]:-0}" = 1 ] || { echo "FAILED: $l has ${CNT[$l]:-0} waiters"; bad=1; }
    done
    for l in "${!CNT[@]}"; do
        [ "${CNT[$l]}" = 1 ] || { echo "FAILED: $l has ${CNT[$l]} waiters"; bad=1; }
    done
    echo "waiters: $(for l in "${!CNT[@]}"; do printf '%s=%s ' "$l" "${CNT[$l]}"; done)"
    # every gate restarted: alive, a gate, and its log's newest START carries the new bound
    for g in "${!NEWGATE[@]}"; do
        p=${NEWGATE[$g]}
        s=$(cat "/proc/$p/stat" 2>/dev/null) || { echo "FAILED: the new gate on $g (pid $p) exited: $(tail -1 "$g")"; bad=1; continue; }
        case $s in *' (lap_gate_ran.s'*) ;; *) echo "FAILED: pid $p for $g is not a gate"; bad=1; continue ;; esac
        echo "started gate $(basename "$g") pid=$p: $(grep '^QUEUE START gate=' "$g" | tail -1)"
    done
    [ "$GFAIL" = 0 ] || bad=1
    exit $bad
}

# Ran-gates: one pass over /proc for every live tests/lap_gate_ran.sh (comm, state
# from stat; the command line read only for a task known to be one, not in D
# sleep).  GPID/GAFT: gate log -> its pid, its after-log.  Two on one gate log is
# refused, as two waiters on one label are.
declare -A GPID GAFT GB GNA GWHY NEWGATE
GFAIL=0
scan_gates() {
    local st p comm state
    local -a args
    for st in /proc/[0-9]*/stat; do
        p=${st#/proc/}; p=${p%/stat}
        read -r _ comm state _ 2>/dev/null < "$st" || continue
        [ "$comm" = "(lap_gate_ran.s)" ] || [ "$comm" = "(lap_gate_ran.sh)" ] || continue
        [ "$state" = D ] && continue
        mapfile -d '' -t args < "/proc/$p/cmdline" 2>/dev/null || continue
        [ -n "${args[3]:-}" ] || continue
        [ -n "${GPID[${args[3]}]:-}" ] && die "two gate processes on ${args[3]} (pids ${GPID[${args[3]}]} and $p): stop the wrong one first"
        GPID[${args[3]}]=$p
        GAFT[${args[3]}]=${args[2]:-}
    done
}
# a gate's deadline: its log's last 'QUEUE START gate=... bound=N <iso>' (start + bound); 0 when unreadable
gate_deadline() {
    local s b t
    s=$(grep '^QUEUE START gate=' "$1" 2>/dev/null | tail -1)
    b=$(sed -n 's/.* bound=\([0-9]*\) .*/\1/p' <<< "$s"); t=${s##* }
    [ -n "$b" ] && [ -n "$t" ] || { echo 0; return; }
    echo $(( $(date -u -d "$t" +%s) + b ))
}
# plan_gates <waiter> <its new after-list> <its new bound from $now> [<log taken out> <log replacing it>]
# Plans a restart (GB bound, GNA after-log) for every gate in the after-list that
# would give up before the waiter, or that waits for the log taken out.  Prints
# one GATE line per gate.  Refuses on a gate with no process that has not opened.
plan_gates() {
    local l=$1 after=$2 b=$3 old=${4:-} rep=${5:-} g na gd
    local -a logs
    IFS=, read -r -a logs <<< "$after"
    for g in "${logs[@]}"; do
        case $g in *_gate*.log) ;; *) continue ;; esac
        if [ -z "${GPID[$g]:-}" ]; then
            grep -q '^QUEUE DONE gate=' "$g" 2>/dev/null || die "$l waits for gate $g, which has no process and has not opened"
            echo "GATE $(basename "$g") open, no process: holds nothing for $l"
            continue
        fi
        na=${GNA[$g]:-${GAFT[$g]}}
        if [ -n "$old" ] && [ "${GAFT[$g]}" = "$old" ]; then
            [ -n "$rep" ] || die "gate $g (for $l) waits for $old, which leaves the chain, and no single log replaces it"
            na=$rep
        fi
        gd=$(gate_deadline "$g")
        if [ "$gd" -lt $(( now + b )) ] || [ "$na" != "${GAFT[$g]}" ]; then
            [ "${GB[$g]:-0}" -gt "$b" ] && b=${GB[$g]}
            # a restart for a new after-log alone never shortens the gate
            [ "$gd" -gt $(( now + b )) ] && b=$(( gd - now ))
            GB[$g]=$b
            GNA[$g]=$na
            GWHY[$g]="for $l, deadline $(date -u -d @$(( now + b )) +%FT%TZ)"
            echo "GATE $(basename "$g") pid=${GPID[$g]} after=${GAFT[$g]} deadline=$(date -u -d @"$gd" +%FT%TZ)"
            echo "     -> after=$na bound=$b deadline=$(date -u -d @$(( now + b )) +%FT%TZ) (its waiter $l's)"
        else
            echo "GATE $(basename "$g") pid=${GPID[$g]} deadline=$(date -u -d @"$gd" +%FT%TZ) already >= $l's $(date -u -d @$(( now + b )) +%FT%TZ): kept"
        fi
    done
}
# Restarts every planned gate on its (new) after-log with its planned bound,
# which counts from $now, so its deadline lands at or after its waiter's (whose
# bound was cut by the seconds spent stopping).  A gate that is gone or no longer
# a gate is reported and left, and the run exits 1.
restart_gates() {
    local g p s
    for g in "${!GB[@]}"; do
        p=${GPID[$g]}
        s=$(cat "/proc/$p/stat" 2>/dev/null) || { echo "FAILED: gate pid $p on $g is gone; not restarted"; GFAIL=1; continue; }
        case $s in *' (lap_gate_ran.s'*) ;; *) echo "FAILED: pid $p is no longer the gate on $g; not restarted"; GFAIL=1; continue ;; esac
        kill -TERM -- -"$p" 2>/dev/null || kill -TERM "$p"
        echo "re-bounded $ts by tests/lap_queue_insert.sh: gate $g restarted on ${GNA[$g]} (was ${GAFT[$g]}), bound ${GB[$g]} (${GWHY[$g]}): $WHY" >> "${g%.log}.out"
        nohup setsid tests/lap_gate_ran.sh "${GNA[$g]}" "$g" "${GB[$g]}" >> "${g%.log}.out" 2>&1 < /dev/null &
        NEWGATE[$g]=$!
    done
}

# A queue file's lines, parsed as tests/lap_queue.sh parses them, with the same
# refusals, so a bad line is found now and not after the wait.  Sets QSUM, the
# queue's lap-ceiling sum, and QLAPS, its number of laps.
queue_ceiling_sum() {
    local line stripped bound cmd lw script w ceiling
    QSUM=0
    QLAPS=0
    [ -r "$1" ] || die "no such queue file: $1"
    while IFS= read -r line || [ -n "$line" ]; do
        stripped=${line#"${line%%[![:space:]]*}"}
        case $stripped in ''|'#'*) continue ;; esac
        case $stripped in *[[:space:]]*) ;; *) die "queue line is a bound with no command: [$line]" ;; esac
        bound=${stripped%%[[:space:]]*}
        cmd=${stripped#*[[:space:]]}
        cmd=${cmd#"${cmd%%[![:space:]]*}"}
        case $bound in ''|*[!0-9]*) die "queue line has no numeric bound: [$line]" ;; esac
        lw=${MXFS_CONFIG_LOCK_WAIT_S:-0}
        script=$cmd
        while :; do
            w=${script%% *}
            case ${w%%=*} in
                "$w"|''|[!A-Za-z_]*|*[!A-Za-z0-9_]*) break ;;
            esac
            [ "${w%%=*}" = MXFS_CONFIG_LOCK_WAIT_S ] && lw=${w#*=}
            [ "$w" = "$script" ] && break
            script=${script#* }
        done
        script=${script%% *}
        [ -x "$script" ] || die "queue line names a script that is not executable: [$script] from [$line]"
        case $lw in ''|*[!0-9]*) lw=0 ;; esac
        ceiling=$(( bound + lw + 240 + 60 ))
        [ "${LAPQ_WAIT_BOUND:-1}" = 0 ] && ceiling=$bound
        QSUM=$(( QSUM + ceiling ))
        QLAPS=$(( QLAPS + 1 ))
    done < "$1"
    [ "$QLAPS" -gt 0 ] || die "queue file has no laps: $1"
}

# FIRST PREP AFTER A POOL OF ANOTHER SIZE.  The first forced prep of a queue
# (a line running `--pool prep_cluster`) starts by releasing the pool LUN the
# queue before it held: tools/lun_pool.sh logs out every node of that LUN's
# group, in parallel, each bounded at 150 s.  A same-size predecessor's release
# is a few seconds, and is already inside a prep's measured wall; a release of a
# group of another size is not, and it runs on the prep lap's clock.  lapq_rva1's
# first prep, after qds1's 16-node queue, spent 69 s before its preflight
# (release of lun12 55 s, logout of 16 nodes 54 s), and its 150 s bound, derived
# from 8-node preps that held their LUN already, expired in the prep's last step:
# the lap and the row behind it were void, and the A/B lost a pair.
# So when the queue followed runs a different number of VMs, the first prep
# line's bound must be at least the queue's own steady prep bound (the smallest
# bound among its other prep lines) plus 1.25 x the p90 release time
# tools/lun_pool.sh recorded in its lock.log for a group of the predecessor's
# size (the largest p90 of any size when that size has no record, 150 s when
# the log cannot be read).  The plan is refused when it is short, saying the
# number to write.  A queue with one prep line has no steady bound to read: it
# is noted, and that line's bound has to be derived by hand.
# pool_count_of <queue-file>: its '#@pool <count>', empty when it has none
pool_count_of() {
    sed -n 's/^[[:space:]]*#@pool[[:space:]]\{1,\}\([0-9]\{1,\}\).*/\1/p' "$1" 2>/dev/null | head -1
}
# release_allowance <node count>: 1.25 x the p90 recorded release, whole seconds
release_allowance() {
    local pooldir
    pooldir=$( . tools/mxfs_lab.sh >/dev/null 2>&1 && lab_need paths pool 2>/dev/null )
    if [ -z "$pooldir" ] || [ ! -r "$pooldir/lock.log" ]; then
        echo "150 (no readable tools/lun_pool.sh lock.log: the logout's own 150 s bound)"
        return
    fi
    grep -a 'release of lun' "$pooldir/lock.log" | python3 -I -c '
import re, sys, math, collections
want = int(sys.argv[1])
d = collections.defaultdict(list)
for l in sys.stdin:
    m = re.search(r"took (\d+) s: logout of \[([^\]]*)\]", l)
    if m:
        d[len(m.group(2).split())].append(int(m.group(1)))
def p90(v):
    v = sorted(v)
    return v[int(len(v) * 0.9)]
if d.get(want):
    p, how = p90(d[want]), "p90 of %d recorded %d-node releases" % (len(d[want]), want)
elif d:
    k = max(d, key=lambda k: p90(d[k]))
    p, how = p90(d[k]), "no %d-node release recorded; the largest p90, %d-node, of %d" % (want, k, len(d[k]))
else:
    print("150 (no release recorded in lock.log: the logout\x27s own 150 s bound)")
    sys.exit(0)
print("%d (1.25 x %d s, %s)" % (math.ceil(p * 1.25), p, how))
' "$1"
}
# first_prep_check <queue-file> <predecessor's VM count>: refuses a short first prep
first_prep_check() {
    local q=$1 pc=$2 nc line stripped bound first="" steady="" nprep=0 al alw
    nc=$(pool_count_of "$q")
    [ -n "$nc" ] && [ -n "$pc" ] || { echo "first prep: no #@pool count on one side (new ${nc:-none}, before it ${pc:-none}): no pool LUN changes hands, not checked"; return 0; }
    [ "$nc" != "$pc" ] || { echo "first prep: the queue before it runs $pc VMs as this one does: its LUN release is inside a prep's measured wall, not checked"; return 0; }
    while IFS= read -r line || [ -n "$line" ]; do
        stripped=${line#"${line%%[![:space:]]*}"}
        case $stripped in ''|'#'*) continue ;; esac
        case $stripped in *'--pool prep_cluster'*) ;; *) continue ;; esac
        bound=${stripped%%[[:space:]]*}
        nprep=$(( nprep + 1 ))
        if [ -z "$first" ]; then first=$bound
        elif [ -z "$steady" ] || [ "$bound" -lt "$steady" ]; then steady=$bound; fi
    done < "$q"
    [ -n "$first" ] || { echo "first prep: no '--pool prep_cluster' line: not checked"; return 0; }
    [ -n "$steady" ] || { echo "NOTE first prep: one prep line (bound ${first}s) after a $pc-VM queue, no steady prep bound to add the release to: derive it by hand"; return 0; }
    al=$(release_allowance "$pc")
    alw=${al%% *}
    if [ "$first" -lt $(( steady + alw )) ]; then
        die "the first prep line's bound ${first}s is short: the queue before it runs $pc VMs and this one $nc, so its pool LUN's release runs on that lap's clock; write at least $(( steady + alw ))s = steady prep ${steady}s + release $al"
    fi
    echo "first prep: bound ${first}s >= steady prep ${steady}s + release $al after a $pc-VM queue: ok"
}
# pred_pool_count <after-log>: the VM count of the queue that log belongs to: its
# newest QUEUE START's pool= when it has started, else its waiting queue file's
pred_pool_count() {
    local s x
    s=$(grep '^QUEUE START ' "$1" 2>/dev/null | tail -1)
    case $s in
        *' pool='*) s=${s##*' pool='}; s=${s%% *}; tr ',' '\n' <<< "$s" | grep -c . ; return ;;
    esac
    x=${1#"$EV/lapq_"}; x=${x%.log}
    [ -n "${QF[$x]:-}" ] && pool_count_of "${QF[$x]}"
}

ADD=0
n=0
if [ "$REMOVE" = 1 ]; then
RMLABEL=${1:?label of the waiting queue to take out of the chain}
WHY=${2:?one line saying why it comes out}
elif [ "$LIST" = 0 ]; then
LABEL=${1:?label for the queue to insert}
QFILE=${2:?queue file for the queue to insert}
AFTER=${3:?the log the new queue waits for, /mxfs/evidence/lapq_X.log}
NEXT=${4:?the label whose waiter waits for that log now}
WHY=${5:?one line saying why the queue goes here}

[ -r "$QFILE" ] || die "no such queue file: $QFILE"
[ -e "$EV/lapq_$LABEL.log" ] && die "$EV/lapq_$LABEL.log exists: a label is used once"
case $AFTER in
    "$EV"/lapq_*.log) ;;
    *) die "the log to follow must be $EV/lapq_<label>.log: [$AFTER]" ;;
esac

queue_ceiling_sum "$QFILE"
ADD=$QSUM
n=$QLAPS
fi

# The waiters, from one pass over /proc.
btime=$(awk '$1 == "btime" {print $2}' /proc/stat)
hz=$(getconf CLK_TCK)
declare -A PID AFT BND ST QF
labels=()
for d in /proc/[0-9]*; do
    s=$(cat "$d/stat" 2>/dev/null) || continue
    case $s in *' (lap_queue_chain) '*) ;; *) continue ;; esac
    rest=${s##*') '}
    read -r -a f <<< "$rest"
    [ "${f[0]}" = D ] && continue
    [ "${f[1]}" = 1 ] || continue
    mapfile -d '' -t a < "$d/cmdline" 2>/dev/null || continue
    [ "${#a[@]}" = 6 ] && [ "${a[1]}" = tests/lap_queue_chain.sh ] || {
        echo "note: pid ${d#/proc/} is a lap_queue_chain of another shape: ${a[*]}" >&2; continue; }
    l=${a[4]}
    [ -n "${PID[$l]:-}" ] && die "two waiters for label $l (pids ${PID[$l]} and ${d#/proc/}): stop the wrong one first"
    PID[$l]=${d#/proc/}
    AFT[$l]=${a[2]}
    BND[$l]=${a[3]}
    QF[$l]=${a[5]}
    ST[$l]=$(( btime + f[19] / hz ))
    labels+=("$l")
done
if [ "$LIST" = 1 ]; then
    for l in "${labels[@]}"; do
        echo "WAITER $l pid=${PID[$l]} after=${AFT[$l]} bound=${BND[$l]} started=$(date -u -d @"${ST[$l]}" +%FT%TZ) deadline=$(date -u -d @$(( ST[$l] + BND[$l] )) +%FT%TZ)"
    done
    echo "waiters: ${#labels[@]}, one per label"
    exit 0
fi

# Removing (--remove <label>).  Only a queue whose waiter is still waiting can be
# taken out: one that has started has no waiter (the waiter execs the queue), and
# stopping a running queue is not this script's job.  Every waiter whose logs
# include the removed queue's log gets that one entry replaced by the removed
# waiter's own logs, and keeps its deadline.  The same race rule as an insert:
# refused while any log a stopped waiter waits for shows QUEUE DONE.
if [ "$REMOVE" = 1 ]; then
    [ -n "${PID[$RMLABEL]:-}" ] || die "no waiter for $RMLABEL: only a queue still waiting to start can be taken out"
    RMLOG=$EV/lapq_$RMLABEL.log
    IFS=, read -r -a rmafter <<< "${AFT[$RMLABEL]}"
    pending=0
    for g in "${rmafter[@]}"; do done_after_start "$g" || pending=1; done
    [ "$pending" = 1 ] || die "every log $RMLABEL waits for shows QUEUE DONE: its waiter may be starting its queue now"
    now=$(date +%s)
    dlr=$(( ST[$RMLABEL] + BND[$RMLABEL] ))
    [ "$dlr" -gt "$now" ] || die "the waiter for $RMLABEL is past its deadline ($(date -u -d @"$dlr" +%FT%TZ))"
    declare -A NB NA
    deps=()
    for l in "${labels[@]}"; do
        [ "$l" = "$RMLABEL" ] && continue
        IFS=, read -r -a logs <<< "${AFT[$l]}"
        hit=0
        out=""
        for g in "${logs[@]}"; do
            if [ "$g" = "$RMLOG" ]; then
                hit=1
                for r in "${rmafter[@]}"; do
                    case ",$out," in *",$r,"*) ;; *) out=${out:+$out,}$r ;; esac
                done
            else
                case ",$out," in *",$g,"*) ;; *) out=${out:+$out,}$g ;; esac
            fi
        done
        [ "$hit" = 1 ] || continue
        pending=0
        for g in "${logs[@]}"; do done_after_start "$g" || pending=1; done
        [ "$pending" = 1 ] || die "every log $l waits for shows QUEUE DONE: its waiter may be starting its queue now"
        dl=$(( ST[$l] + BND[$l] ))
        [ "$dl" -gt "$now" ] || die "the waiter for $l is past its deadline ($(date -u -d @"$dl" +%FT%TZ))"
        NB[$l]=$(( dl - now ))
        NA[$l]=$out
        deps+=("$l")
    done
    echo "remove $RMLABEL pid=${PID[$RMLABEL]} after=${AFT[$RMLABEL]} deadline=$(date -u -d @"$dlr" +%FT%TZ)"
    for l in "${deps[@]}"; do
        echo "OLD  $l pid=${PID[$l]} after=${AFT[$l]} deadline=$(date -u -d @$(( ST[$l] + BND[$l] )) +%FT%TZ)"
        echo "     -> after=${NA[$l]} deadline unchanged"
    done
    [ "${#deps[@]}" -gt 0 ] || echo "no waiter waits for $RMLOG: nothing restarted"
    # a gate that waits for the removed queue's log would never open: it waits for
    # what the removed queue waited for instead, which must be one queue log
    rmplain=""
    nplain=0
    for r in "${rmafter[@]}"; do
        case $r in *_gate*.log) ;; *) rmplain=$r; nplain=$(( nplain + 1 )) ;; esac
    done
    [ "$nplain" = 1 ] || rmplain=""
    scan_gates
    for l in "${deps[@]}"; do plan_gates "$l" "${NA[$l]}" "${NB[$l]}" "$RMLOG" "$rmplain"; done
    [ "$GO" = 1 ] || { echo "dry run: nothing changed (--go to apply)"; exit 0; }
    for l in "$RMLABEL" "${deps[@]}"; do
        p=${PID[$l]}
        s=$(cat "/proc/$p/stat" 2>/dev/null) || die "the waiter for $l (pid $p) is gone; nothing more stopped"
        case $s in *' (lap_queue_chain) '*) ;; *) die "pid $p is no longer a waiter ($l): nothing more stopped" ;; esac
        kill -TERM -- -"$p" 2>/dev/null
    done
    sleep 2
    for l in "$RMLABEL" "${deps[@]}"; do
        kill -0 "${PID[$l]}" 2>/dev/null && die "the waiter for $l (pid ${PID[$l]}) is still alive after TERM; none restarted"
    done
    ts=$(date -u +%FT%TZ)
    lost=$(( $(date +%s) - now ))
    echo "removed from the chain $ts by tests/lap_queue_insert.sh --remove (waiter pid ${PID[$RMLABEL]}, which waited for ${AFT[$RMLABEL]}): $WHY" >> "$EV/lapq_$RMLABEL.out"
    echo "removed $RMLABEL (pid ${PID[$RMLABEL]} stopped)"
    declare -A NEWPID
    for l in "${deps[@]}"; do
        echo "re-chained $ts by tests/lap_queue_insert.sh: lapq_$RMLABEL taken out of the chain ($WHY); deadline kept (old pid ${PID[$l]}, old bound ${BND[$l]} from $(date -u -d @"${ST[$l]}" +%FT%TZ)); waits for ${NA[$l]}" >> "$EV/lapq_$l.out"
        nohup setsid tests/lap_queue_chain.sh "${NA[$l]}" "$(( NB[$l] - lost ))" "$l" "${QF[$l]}" >> "$EV/lapq_$l.out" 2>&1 < /dev/null &
        NEWPID[$l]=$!
    done
    restart_gates
    verify_new_waiters
fi

first_prep_check "$QFILE" "$(pred_pool_count "$AFTER")"

# Appending (<next-label> is -): nothing waits for <after-log>, which belongs to
# a queue still waiting to start; the new queue's deadline is that queue's
# waiter's deadline plus that queue's own lap-ceiling sum, the longest it can
# run once started.  Nothing else is restarted.
if [ "$NEXT" = - ]; then
    x=${AFTER#"$EV/lapq_"}
    x=${x%.log}
    [ -n "${PID[$x]:-}" ] || die "to append after $x its queue must still be waiting to start (no waiter for $x)"
    for l in "${labels[@]}"; do
        case ",${AFT[$l]}," in
            *",$AFTER,"*) die "the waiter for $l waits for $AFTER already: insert ahead of it ($l as <next-label>)" ;;
        esac
    done
    queue_ceiling_sum "${QF[$x]}"
    now=$(date +%s)
    newb=$(( ST[$x] + BND[$x] + QSUM - now ))
    [ "$newb" -gt 0 ] || die "the waiter for $x is past its deadline"
    echo "append $LABEL ($n laps, lap-ceiling sum ${ADD}s) after $AFTER, the chain's last"
    echo "NEW  $LABEL after=$AFTER bound=$newb (the $x waiter's deadline $(date -u -d @$(( ST[$x] + BND[$x] )) +%FT%TZ) + $x's lap-ceiling sum ${QSUM}s)"
    [ "$GO" = 1 ] || { echo "dry run: nothing changed (--go to apply)"; exit 0; }
    echo "chained $(date -u +%FT%TZ) by tests/lap_queue_insert.sh after $AFTER, at the end of the chain: $WHY; bound ${newb}s is the $x waiter's deadline plus its queue's lap-ceiling sum ${QSUM}s" >> "$EV/lapq_$LABEL.out"
    nohup setsid tests/lap_queue_chain.sh "$AFTER" "$newb" "$LABEL" "$QFILE" >> "$EV/lapq_$LABEL.out" 2>&1 < /dev/null &
    p=$!
    sleep 3
    s=$(cat "/proc/$p/stat" 2>/dev/null) || { echo "FAILED: the new waiter for $LABEL (pid $p) exited: $(tail -1 "$EV/lapq_$LABEL.out")"; exit 1; }
    case $s in *' (lap_queue_chain) '*) ;; *) echo "FAILED: pid $p for $LABEL is not a waiter"; exit 1 ;; esac
    echo "started $LABEL pid=$p: $(tail -1 "$EV/lapq_$LABEL.out" | cut -c1-200)"
    exit 0
fi
[ -n "${PID[$NEXT]:-}" ] || die "no waiter for $NEXT"
# The log followed exists, or is that of a queue still waiting to start (whose
# log does not exist yet: a waiter reads a missing log as not done)
x=${AFTER#"$EV/lapq_"}
x=${x%.log}
[ -r "$AFTER" ] || [ -n "${PID[$x]:-}" ] || die "no such log, and no waiter for $x: $AFTER"
[ -z "${PID[$LABEL]:-}" ] || die "a waiter for $LABEL exists already (pid ${PID[$LABEL]})"
case ",${AFT[$NEXT]}," in
    *",$AFTER,"*) ;;
    *) die "the waiter for $NEXT waits for ${AFT[$NEXT]}, not $AFTER" ;;
esac

# Everything that waits on NEXT, directly or through others.
declare -A DOWN
DOWN[$NEXT]=1
grew=1
while [ "$grew" = 1 ]; do
    grew=0
    for l in "${labels[@]}"; do
        [ -n "${DOWN[$l]:-}" ] && continue
        IFS=, read -r -a logs <<< "${AFT[$l]}"
        for g in "${logs[@]}"; do
            x=${g#"$EV/lapq_"}
            x=${x%.log}
            if [ -n "${DOWN[$x]:-}" ]; then DOWN[$l]=1; grew=1; break; fi
        done
    done
done

now=$(date +%s)
declare -A NB NA
for l in "${!DOWN[@]}"; do
    IFS=, read -r -a logs <<< "${AFT[$l]}"
    pending=0
    for g in "${logs[@]}"; do done_after_start "$g" || pending=1; done
    [ "$pending" = 1 ] || die "every log $l waits for shows QUEUE DONE: its waiter may be starting its queue now"
    dl=$(( ST[$l] + BND[$l] ))
    [ "$dl" -gt "$now" ] || die "the waiter for $l is past its deadline ($(date -u -d @"$dl" +%FT%TZ))"
    NB[$l]=$(( dl - now + ADD ))
    NA[$l]=${AFT[$l]}
done
IFS=, read -r -a logs <<< "${AFT[$NEXT]}"
out=""
for g in "${logs[@]}"; do
    [ "$g" = "$AFTER" ] && g=$EV/lapq_$LABEL.log
    out=${out:+$out,}$g
done
NA[$NEXT]=$out
newb=$(( ST[$NEXT] + BND[$NEXT] - now ))

echo "insert $LABEL ($n laps, lap-ceiling sum ADD=${ADD}s) after $AFTER, ahead of $NEXT"
echo "NEW  $LABEL after=$AFTER bound=$newb (the deadline the $NEXT waiter had, $(date -u -d @$((now + newb)) +%FT%TZ))"
for l in "${!DOWN[@]}"; do
    echo "OLD  $l pid=${PID[$l]} after=${AFT[$l]} bound=${BND[$l]} started=$(date -u -d @"${ST[$l]}" +%FT%TZ) deadline=$(date -u -d @$(( ST[$l] + BND[$l] )) +%FT%TZ)"
    echo "     -> after=${NA[$l]} bound=${NB[$l]} deadline=$(date -u -d @$(( now + NB[$l] )) +%FT%TZ)"
done
for l in "${labels[@]}"; do
    [ -n "${DOWN[$l]:-}" ] || echo "KEEP $l pid=${PID[$l]} after=${AFT[$l]} (not behind $NEXT)"
done
# the gates of every waiter restarted: NEXT's gate on <after-log> moves to the new
# queue's log (the queue NEXT now follows is the one that must have run)
scan_gates
plan_gates "$LABEL" "$AFTER" "$newb"
for l in "${!DOWN[@]}"; do
    if [ "$l" = "$NEXT" ]; then plan_gates "$l" "${NA[$l]}" "${NB[$l]}" "$AFTER" "$EV/lapq_$LABEL.log"
    else plan_gates "$l" "${NA[$l]}" "${NB[$l]}"; fi
done
[ "$GO" = 1 ] || { echo "dry run: nothing changed (--go to apply)"; exit 0; }

for l in "${!DOWN[@]}"; do
    p=${PID[$l]}
    s=$(cat "/proc/$p/stat" 2>/dev/null) || die "the waiter for $l (pid $p) is gone; nothing more stopped"
    case $s in *' (lap_queue_chain) '*) ;; *) die "pid $p is no longer a waiter ($l): nothing more stopped" ;; esac
    kill -TERM -- -"$p" 2>/dev/null
done
sleep 2
for l in "${!DOWN[@]}"; do
    kill -0 "${PID[$l]}" 2>/dev/null && die "the waiter for $l (pid ${PID[$l]}) is still alive after TERM; none restarted"
done
ts=$(date -u +%FT%TZ)
now2=$(date +%s)
# the seconds spent stopping come off every bound, so no deadline moves by more than ADD
lost=$(( now2 - now ))
echo "chained $ts by tests/lap_queue_insert.sh after $AFTER and ahead of lapq_$NEXT: $WHY; bound $(( newb - lost ))s is the deadline the lapq_$NEXT waiter had (pid ${PID[$NEXT]})" >> "$EV/lapq_$LABEL.out"
nohup setsid tests/lap_queue_chain.sh "$AFTER" "$(( newb - lost ))" "$LABEL" "$QFILE" >> "$EV/lapq_$LABEL.out" 2>&1 < /dev/null &
declare -A NEWPID
NEWPID[$LABEL]=$!
for l in "${!DOWN[@]}"; do
    echo "re-chained $ts by tests/lap_queue_insert.sh: lapq_$LABEL inserted after $AFTER and ahead of lapq_$NEXT ($WHY); bound raised by its lap-ceiling sum ${ADD}s against the old deadline (old pid ${PID[$l]}, old bound ${BND[$l]} from $(date -u -d @"${ST[$l]}" +%FT%TZ)); waits for ${NA[$l]}" >> "$EV/lapq_$l.out"
    nohup setsid tests/lap_queue_chain.sh "${NA[$l]}" "$(( NB[$l] - lost ))" "$l" "${QF[$l]}" >> "$EV/lapq_$l.out" 2>&1 < /dev/null &
    NEWPID[$l]=$!
done
restart_gates
verify_new_waiters
