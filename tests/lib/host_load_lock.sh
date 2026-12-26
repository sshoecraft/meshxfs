#!/bin/bash
# host_load_lock.sh — one host-wide reader/writer lock that keeps an injected load on clyde's sda and every other
# lane's laps apart.  Sourced (hll_* functions), or run as
#     tests/lib/host_load_lock.sh with <shared|exclusive> <who> <command...>
# which takes the lock, runs the command with HOSTLOAD_LOCK_HELD=<mode> in its environment, and lets go when it ends.
#
# WHY.  A lap that saturates sda on purpose (tests/with_host_load.sh LOAD=1, read or write) ran beside every other
# lane's laps with nothing to stop it: the `clyde-sda` lease keeps two loads apart and nothing else.  On 2026-11-18
# lapq_hsl1's write load (16:53-18:08Z) aborted lapq_gbd8w4b's volume checks twice, failed lapq_pta1's unmount and
# overran its writers, hit both of lapq_pta2's preps at their bound, and ran under lapq_cre14: voided or confounded laps
# on blocking records (D-HOST-LOAD-LAP-RUNS-BESIDE-OTHER-LANES-LAPS-WITH-NO-EXCLUSION).
#
# THE RULE.  Every lap tests/lap_queue.sh runs holds the lock SHARED for its run; every injected load holds it
# EXCLUSIVE from before its lap's prep to the lap's end.  A loader script carries the line '# host_load_lock: self'
# and takes the lock itself (exclusive when it loads, shared when it does not); lap_queue.sh leaves the lock to such a
# lap instead of holding it around it, so a loader never waits on its own queue's shared hold.  A lap that neither
# loads sda nor measures anything a load could move carries '# host_load_lock: none' (or its queue line sets
# HOSTLOAD_LAP=none) and takes no lock at all (hll_lap_mode; the list and the reason for each are on
# D-HOST-LOAD-LOCK-GIVES-EVERY-OTHER-LANE-ONE-LAP-PER-LOADED-LAP).
#
# THE EXCLUSION IS THE rw FLOCK.  An exclusive holder holds flock -x on <base>.rw and a shared one flock -s; the kernel
# never grants one beside the other.  Everything below about the GATE only orders who gets there first, so no change
# to it can let a loader overlap a lap, whatever mix of takers (older or newer copies of this file) is running.
#
# FAIR, WITH TURNS.  flock alone lets back-to-back readers starve a writer.  So every taker first takes a GATE
# (exclusive flock on <base>.gate), then the lock itself (<base>.rw, shared or exclusive), then lets the gate go.  A
# waiting loader keeps the gate while the readers drain, so a reader arriving after it waits on the gate.  Alone that
# gave every other lane exactly ONE lap per loaded lap, however short its laps (a 3 s log capture waited 994 s, a
# module build 1092 s: D-HOST-LOAD-LOCK-GIVES-EVERY-OTHER-LANE-ONE-LAP-PER-LOADED-LAP).  So an exclusive hold, as it
# ends, opens a TURN of 1/HOSTLOAD_TURN_DIV of the time it held (default 3: a 20-minute loaded lap gives about 7
# minutes; recorded in <base>.turn as until=, len=, from=).  During the turn:
#   - a loader that holds the gate while a shared lap holds or waits gives the gate back and waits, so the shared laps
#     that are waiting or arrive are admitted;
#   - a shared taker arriving while the turn is open is admitted whatever its own hold (HOSTLOAD_LOCK_HOLD_S).  An
#     earlier rule admitted only takers whose hold fitted the turn, and a lap's hold is its whole ceiling (bound +
#     configuration-lock wait + power-up hold + pool lock, 600-2000 s) against a turn of a third of a loaded lap
#     (~300 s): no real lap ever fitted, and lapq_bc1's neighbours still waited 971-1146 s for one lap each;
#   - outside a turn, a shared taker never goes ahead of a waiting loader (the old order);
#   - with no shared lap holding or waiting, the loader proceeds at once, as before.
# HOSTLOAD_TURN_DIV=0 opens no turn: the control, the old order.
#
# LOADERS IN THE ORDER THEY ASKED.  A loader that gives the gate back (in a turn) sleeps 0.2 s before it asks again,
# while another loader blocked on the gate is woken the moment it is free, so with nothing ordering them a loader that
# asked later was granted first whenever a turn closed, and the earlier one, overtaken again and again, aborted at its
# cap without running (lapq_cmb1 lap 4, 2026-11-23: asked 06:10:27Z, cap 1840 s, while lapq_ocr1's laps 6-8, asked from
# 06:12:48Z, were each granted after a turn: D-HOST-LOAD-LOCK-LATER-LOADER-OVERTAKES-A-WAITING-LOADER-WHICH-ABORTS-AT-
# ITS-CAP).  Its cap was never extended either: the extension reads the holders' records, and an overtaking loader's
# record is written just after its grant.  So every waiting record carries asked=<its wait's start, sub-second>, and a
# loader that holds the gate while a live loader that asked before it still waits gives the gate back (hll_older_loader;
# equal times go to the lower pid; a copy of this file that writes only since= is taken as earlier only when a whole
# second earlier).  The order among loaders is then total, so the earlier one keeps the gate and is never overtaken, and
# its cap, which counted every loader already waiting when it began (their holds) and now one turn after each exclusive
# hold ahead of it, covers what it really meets.  Shared takers are ordered as before: they still run in a turn ahead
# of a waiting loader, and outside a turn never ahead of one.  A waiting record whose pid is dead is removed where the
# order check meets it.  HOSTLOAD_LOADER_ORDER=0 is the control: loaders not ordered, as before.
#
# WHAT A LOADER MEETS AFTER A TURN.  A lap admitted late in a turn can run to its full ceiling, so a waiting loader's
# bound computed before the turn no longer covers what it meets.  It is EXTENDED from what was actually admitted: once
# the turn has closed (after it closes nothing more is admitted ahead of the loader), the loader recomputes its
# remaining bound from the holders' recorded deadlines, max over live holders (deadline - now) + 1 s per holder, and
# keeps the larger of that and what it had.  It prints 'HOSTLOAD-LOCK exclusive bound extended to <s> s (...)' and
# writes the extended cap into its wait file as a fresh 'begin' line for the same wait (same pid, same start), which
# tests/lib/lap_wait_bound.sh reads as the wait's cap, so the lap's own bound does not count the extra wait.  A loader's
# worst-case wait is therefore its cap at the start + the turn + the longest ceiling a lap admitted in that turn
# carries; still no fixed number, and a holder past its own deadline still ends the loader in 'RESULT: ABORT', never
# an unlocked run.
#
# THE BOUND ON A WAIT, DERIVED.  What can hold the lock against a taker is the set of holders and the loaders waiting
# ahead of it, and nothing else.  Every holder records its deadline: its grant time plus its own run ceiling
# (HOSTLOAD_LOCK_HOLD_S; tests/lap_queue.sh passes each lap's ceiling, bound + configuration-lock wait + 240 s power-up
# hold + 60 s pool lock).  Every waiting loader records its hold.  So a taker that finds the lock held waits at most
#     cap = max over live holders (deadline - now) + sum over live waiting takers ahead (their hold) + 1 s per record
#           + the turn left now + (an exclusive taker) max(2, exclusive holders and waiters ahead + 1) x the longest
#           turn it can meet
# (the 1 s: a holder notices its release within its 0.2 s poll, and the flock handoff; the longest turn: the open
# turn's length, or the hold of an exclusive holder or waiter divided by HOSTLOAD_TURN_DIV, the turn its end opens).
# A holder still holding past its own deadline has overrun its ceiling, and the taker that outwaits the cap ends with
#     RESULT: ABORT host_load_lock: <mode> for [<who>] not granted inside <cap> s ...; holders: ...
# and never runs unlocked.  tests/lap_queue.sh computes the same cap as a lap starts (hll_cap with the lap's mode),
# adds it to the lap's ceiling and hands it to the lap as HOSTLOAD_LOCK_MAX_WAIT_S, which bounds the taker inside it; a
# taker with no such value computes the cap itself at the moment it finds itself blocked.  No fixed number.
#
# THE WAIT IS ANOTHER LANE'S TIME.  With MXFS_LAP_WAIT_FILE set, the wait is written there as run.sh writes its lock
# waits ('begin <pid> <epoch> <cap> host_load_lock_<mode>', 'end <pid> <epoch>'; tests/lib/lap_wait_bound.sh), so the
# lap's bound does not count it and the queue's waited= shows it.
#
# HOLDERS ARE NAMED.  <base>.d/holders/<pid> and <base>.d/waiting/<pid>, one line each: pid, holder pid, who, mode,
# since, deadline, hold_s (a waiting record also asked= and bound_s=, its wait's bound).  hll_names prints them (a dead
# pid is marked dead and is not counted in a cap).  A taker that finds the lock held or others waiting prints them once,
# 'HOSTLOAD-LOCK <mode> for [<who>] waits (bound <s> s) on: ...', so a waiting lap's console names what it waits for.
# A taker's holder record replaces its waiting record while its holder process still holds the gate (THE HOLD IS
# PUBLISHED UNDER THE GATE, hll_hold), so whoever takes the gate next sees it.
#
# ARMS: A SHARED HOLD ACROSS SEVERAL LAPS.  Taken per lap, the lock kept a loader from starting beside another lane's
# lap, but not from running over a cluster that lane had MOUNTED across laps (a tree walk or prep, a hold, switches, a
# volume check): its next lap waited behind the loader with the mounts idle, and the write storm reset the guests'
# iSCSI sessions under them.  On 2026-11-23 lapq_cq1 lap 6's storm voided an arm on lapq_rcl3 and on lapq_dpf1 at once
# (D-HOST-LOAD-LOCK-LEAVES-MULTI-LAP-ARMS-MOUNTED-UNDER-ANOTHER-LANES-STORM).  So tests/lap_queue.sh can take the lock
# SHARED once for an arm, mode 'arm' here (hll_acquire arm), from its first lap to its last; the arm's laps run under it
# (HOSTLOAD_LOCK_HELD=shared) and take nothing themselves.  Its record is a shared one (a copy of this file that knows
# no arms sees a shared lap) carrying arm=<name>:laps<first>-<last>:bounds<summed lap bounds>s:hold<summed ceilings>s,
# and its hold (deadline) is the arm's laps' ceilings summed.  The rules that keep a stream of arms from starving a
# loader:
#   - arms and loaders are served in the order they asked (asked=, as LOADERS IN THE ORDER THEY ASKED), at any time,
#     turn or not: an arm waits for every live loader that asked before it, and a loader for every live arm that asked
#     before it.  An arm that asks while a loader waits, in a turn or out of one, starts after that loader; so a loader
#     waits at most for the arms already held or asked before it, one per lane (a queue runs one arm at a time).
#   - in a turn a loader gives way to shared laps holding or waiting as before, but not to a WAITING arm: an older one
#     it has already given way to by order, a younger one waits for it (hll_lap_present).
#   - an arm never starts beside an exclusive holder: the rw flock, as for any shared taker.
#   - an arm's end opens no turn (it is a shared hold); a loader's end still opens one for the other lanes.
# An arm's wait is bounded like any other: its cap is an exclusive taker's (hll_cap arm), and while it gives way to an
# older loader it is extended to what that can still take: until every live holder reaches its deadline and every
# older loader has been granted (its asked + bound_s) and has held (hold_s), + 1 s per record (hll_arm_need), printed as
# 'HOSTLOAD-LOCK arm bound extended to ...' and written to the wait file as a fresh 'begin' line.  Past it the arm
# ends 'RESULT: ABORT' and its laps are not run.
# A HOLD OUTLIVES ITS CALLER ONLY WHILE ITS LAP RUNS.  The holder process lets go when its caller exits.  An arm's lap
# runs through 'host_load_lock.sh keep <file> <command>', which writes its pid and start time to <file> (the holder's
# <st>.keep) and execs the command; a holder whose caller died (the queue killed, even by SIGKILL) keeps the hold while
# that process still runs, and no longer than its own deadline, so a lap the queue left behind never runs unlocked,
# and then lets go and removes its caller's holder record.  A taker with no keep file lets go as before.
#
# ENVIRONMENT
#   HOSTLOAD_LOCK=0             the control: take nothing, print that, run as before
#   HOSTLOAD_LOCK_BASE          lock path prefix (default /run/lock/mxfs-host-load; never under /mxfs/evidence).
#                               tests/host_load_lock_selftest.sh points it at a mktemp path.
#   HOSTLOAD_LOCK_HOLD_S        this taker's own run ceiling, for its deadline (default 7200: with_host_load.sh's
#                               fio runtime cap, the longest a load runs)
#   HOSTLOAD_LOCK_MAX_WAIT_S    the bound on this taker's wait (default: the cap above, computed when blocked)
#   HOSTLOAD_TURN_DIV           the turn an exclusive hold opens is its held time divided by this (default 3; 0 = no
#                               turn, the control)
#   HOSTLOAD_LOADER_ORDER       1 (default): waiting loaders are granted in the order they asked; 0 = the control, no
#                               order between them
#   HOSTLOAD_LOCK_HELD          set by 'with' for the command it runs (shared, exclusive or off): the hold a nested
#                               taker runs under.  A shared need under it runs as it is; an exclusive need under a
#                               shared hold is refused with 'RESULT: ABORT' (no upgrade); under exclusive, anything runs.
#   HOSTLOAD_LOCK_SELF          set by 'with' to the command it runs: a self-locking script's prologue
#                               (if [ "${HOSTLOAD_LOCK_SELF:-}" != "$0" ]; then exec .../host_load_lock.sh with ...)
#                               sees its own name and does not take the lock again
#   MXFS_LAP_WAIT_FILE          where the wait is recorded
#   HOSTLOAD_LOCK_ARM           an arm's descriptor (no spaces), written as arm=<it> in its records (hll_acquire arm)
#   HOSTLOAD_ARM_ORDER          1 (default): arms are ordered with loaders by when they asked (ARMS); 0 = the control: an
#                               arm is ordered as any shared lap (admitted in a turn ahead of a waiting loader, outside
#                               one behind any waiting loader) and loaders ignore arms in their order
#   HLL_DEBUG                   a file: each holder process appends one line per gate decision (hll_dbg; the
#                               instrument tests/lap_queue_arm_selftest.sh reads); unset, nothing is written

HLL_BASE=${HOSTLOAD_LOCK_BASE:-/run/lock/mxfs-host-load}
HLL_HOLDER_PID=""; HLL_ST=""; HLL_REC=""; HLL_MODE=""; HLL_T1=""; HLL_WHO=""

hll_init() {
    mkdir -p "$HLL_BASE.d/holders" "$HLL_BASE.d/waiting" 2>/dev/null
    chmod 1777 "$HLL_BASE.d" "$HLL_BASE.d/holders" "$HLL_BASE.d/waiting" 2>/dev/null
    local f
    for f in "$HLL_BASE.gate" "$HLL_BASE.rw"; do
        [ -e "$f" ] || { : >> "$f"; chmod 666 "$f" 2>/dev/null; }
    done
    [ -w "$HLL_BASE.rw" ] && [ -w "$HLL_BASE.gate" ] && [ -w "$HLL_BASE.d/holders" ]
}

hll_now() { date +%s.%N; }

# hll_dbg <text>: with HLL_DEBUG=<file>, one line per gate decision of a holder process (the instrument behind the
# selftests' timing cases); unset, nothing
hll_dbg() { [ -z "${HLL_DEBUG:-}" ] || echo "$(date +%s.%N) parent=$parent $*" >> "$HLL_DEBUG"; }

hll_turn_div() {
    local d=${HOSTLOAD_TURN_DIV:-3}
    case $d in ''|*[!0-9]*) d=3 ;; esac
    echo "$d"
}

# hll_turn: prints '<seconds left> <length>' of the open turn, '0 0' when none is open
hll_turn() {
    local f=$HLL_BASE.turn
    [ -f "$f" ] || { echo "0 0"; return 0; }
    awk -v now="$(hll_now)" '
        { for (i = 1; i <= NF; i++) { split($i, kv, "="); if (kv[1] == "until") u = kv[2]; if (kv[1] == "len") l = kv[2] } }
        END { r = u - now; if (u == "" || r <= 0) { print "0 0"; exit } printf "%.2f %d\n", r, l }' "$f" 2>/dev/null || echo "0 0"
}

# hll_present <mode> [self pid] [max hold s]: 0 when a live taker of <mode> (other than self) holds, or waits with a
# hold of at most <max hold s> (any hold when not given)
hll_present() {
    local want=$1 self=${2:-$$} maxh=${3:-} f p hs
    for f in "$HLL_BASE.d/holders"/* "$HLL_BASE.d/waiting"/*; do
        [ -f "$f" ] || continue
        grep -q " mode=$want " "$f" 2>/dev/null || continue
        p=$(basename "$f")
        [ "$p" = "$self" ] && continue
        kill -0 "$p" 2>/dev/null || continue
        if [ -n "$maxh" ] && [ "$(basename "$(dirname "$f")")" = waiting ]; then
            hs=$(sed -n 's/.* hold_s=\([0-9]*\).*/\1/p' "$f")
            [ -n "$hs" ] && [ "$hs" -gt "$maxh" ] && continue
        fi
        return 0
    done
    return 1
}

# hll_waiting_exclusive [self pid]: 0 when a live loader (other than self) waits
hll_waiting_exclusive() {
    local self=${1:-$$} f p
    for f in "$HLL_BASE.d/waiting"/*; do
        [ -f "$f" ] || continue
        grep -q " mode=exclusive " "$f" 2>/dev/null || continue
        p=$(basename "$f")
        [ "$p" = "$self" ] && continue
        kill -0 "$p" 2>/dev/null && return 0
    done
    return 1
}

# hll_loader_order: 1 (default) = waiting loaders are served in the order they asked; 0 = the control, no order
# between them (header, 'LOADERS IN THE ORDER THEY ASKED')
hll_loader_order() {
    case ${HOSTLOAD_LOADER_ORDER:-1} in 0) echo 0 ;; *) echo 1 ;; esac
}

# hll_older_loader <self pid> <asked>: 0 when a live loader other than self asked before <asked> (its record's asked=,
# or since= from a copy of this file that writes no asked=, then only when a whole second earlier; equal times go to
# the lower pid).  A waiting record whose pid is dead is removed where it is met: it can never be granted, and a pid
# the kernel reuses would otherwise make it look alive.
hll_older_loader() { hll_older_waiter "$1" "$2" exclusive; }

# hll_older_arm <self pid> <asked>: 0 when a live ARM other than self waits that asked before <asked> (ARMS, header).
# A loader runs this on every pass of its 0.2 s gate loop, so with no arm waiting it forks nothing: the extra time per
# pass shifted the loaders' gate race (tests/host_load_lock_selftest.sh loader_order's control stopped reproducing)
hll_older_arm() {
    local f l
    for f in "$HLL_BASE.d/waiting"/*; do
        [ -f "$f" ] || continue
        read -r l < "$f" 2>/dev/null || continue
        case $l in *" arm="*) hll_older_waiter "$1" "$2" arm; return $? ;; esac
    done
    return 1
}

# hll_older_waiter <self pid> <asked> <exclusive|arm>: the two above.  A waiting record whose pid is dead is removed.
hll_older_waiter() {
    local self=$1 mine=$2 want=$3 f p
    for f in "$HLL_BASE.d/waiting"/*; do
        [ -f "$f" ] || continue
        p=$(basename "$f")
        [ "$p" = "$self" ] && continue
        if ! kill -0 "$p" 2>/dev/null; then
            rm -f "$f"
            continue
        fi
        case $want in
            arm) grep -q " arm=" "$f" 2>/dev/null || continue ;;
            *) grep -q " mode=exclusive " "$f" 2>/dev/null || continue ;;
        esac
        if awk -v mine="$mine" -v me="$self" -v p="$p" '
            { a = ""; s = ""
              for (i = 1; i <= NF; i++) { split($i, kv, "="); if (kv[1] == "asked") a = kv[2]; if (kv[1] == "since") s = kv[2] } }
            END { if (a != "") { if (a + 0 < mine + 0 || (a + 0 == mine + 0 && p + 0 < me + 0)) exit 0; exit 1 }
                  if (s != "" && s + 0 < int(mine)) exit 0
                  exit 1 }' "$f" 2>/dev/null; then
            return 0
        fi
    done
    return 1
}

# hll_lap_present [self pid]: 0 when a live shared holder other than self holds (an arm's hold included), or a live
# shared lap that is not an arm waits: what a loader gives way to in a turn.  A waiting arm is ordered with the loaders
# by when it asked (ARMS, header), so a turn does not admit it ahead of a loader that asked before it.
hll_lap_present() {
    local self=${1:-$$} f p l
    for f in "$HLL_BASE.d/holders"/* "$HLL_BASE.d/waiting"/*; do
        [ -f "$f" ] || continue
        # read with builtins only: a loader runs this every 0.2 s (hll_older_arm)
        read -r l < "$f" 2>/dev/null || continue
        case $l in *" mode=shared "*) ;; *) continue ;; esac
        p=${f##*/}
        [ "$p" = "$self" ] && continue
        kill -0 "$p" 2>/dev/null || continue
        case $f in "$HLL_BASE.d/waiting/"*) case $l in *" arm="*) continue ;; esac ;; esac
        return 0
    done
    return 1
}

# hll_busy [self pid]: 0 when a live holder, or a live waiter other than self, has a record
hll_busy() {
    local self=${1:-$$} f p
    for f in "$HLL_BASE.d/holders"/* "$HLL_BASE.d/waiting"/*; do
        [ -f "$f" ] || continue
        p=$(basename "$f")
        [ "$p" = "$self" ] && continue
        kill -0 "$p" 2>/dev/null && return 0
    done
    return 1
}

# hll_arm_need <self pid> <asked>: whole seconds an arm that asked at <asked> can still wait from now (ARMS, header):
# until every live holder reaches its deadline, and every live loader that asked before it has been granted (by its
# asked + bound_s) and has held (hold_s); + 1 s per record.  A loader record with no bound_s (a copy of this file that
# writes none) adds its hold_s on top.
hll_arm_need() {
    local self=$1 mine=$2 f
    for f in "$HLL_BASE.d/holders"/* "$HLL_BASE.d/waiting"/*; do
        [ -f "$f" ] || continue
        echo "$(basename "$(dirname "$f")") $(cat "$f" 2>/dev/null)"
    done | awk -v now="$(hll_now)" -v self="$self" -v mine="$mine" '
        { kind = $1; pid = ""; dl = ""; hs = 0; md = ""; a = ""; s = ""; b = ""
          for (i = 2; i <= NF; i++) { split($i, kv, "="); k = kv[1]; v = kv[2]
              if (k == "pid") pid = v; else if (k == "deadline") dl = v; else if (k == "hold_s") hs = v
              else if (k == "mode") md = v; else if (k == "asked") a = v; else if (k == "since") s = v
              else if (k == "bound_s") b = v }
          if (pid == "" || pid == self) next
          if (system("kill -0 " pid " 2>/dev/null") != 0) next
          if (kind == "holders") { n++; r = dl - now; if (r > m) m = r; next }
          if (md != "exclusive") next
          if (a != "") { if (!(a + 0 < mine + 0 || (a + 0 == mine + 0 && pid + 0 < self + 0))) next; t = a }
          else { if (!(s != "" && s + 0 < int(mine))) next; t = s }
          n++
          if (b != "") { e = t + b + hs - now; if (e > l) l = e } else extra += hs }
        END { if (l > m) m = l; c = m + extra + n; if (c < 0) c = 0; printf "%d\n", (c > int(c)) ? int(c) + 1 : c }'
}

# hll_rec_bound <pid> <bound s>: rewrite a waiting record's bound_s= (a loader whose bound was extended), so an arm
# behind it reads the bound it really has
hll_rec_bound() {
    local f=$HLL_BASE.d/waiting/$1 t=$HLL_BASE.d/rec.tmp.$1
    [ -f "$f" ] || return 0
    grep -q ' bound_s=' "$f" 2>/dev/null || return 0
    sed "s/ bound_s=[0-9]*/ bound_s=$2/" "$f" > "$t" 2>/dev/null && mv -f "$t" "$f" 2>/dev/null
    return 0
}

# hll_starttime <pid>: the process's start time in clock ticks (/proc/<pid>/stat field 22; comm may hold spaces, so
# counted after its closing parenthesis), to tell a process from a later one given its pid
hll_starttime() {
    sed 's/.*) //' "/proc/$1/stat" 2>/dev/null | cut -d' ' -f20
}

# hll_keep_alive <keep file>: 0 while the process the file names (pid and start time, written by 'keep') still runs
hll_keep_alive() {
    local p s
    [ -s "$1" ] || return 1
    read -r p s < "$1" 2>/dev/null || return 1
    [ -n "$p" ] && [ -n "$s" ] || return 1
    [ "$(hll_starttime "$p")" = "$s" ]
}

# hll_holders_need [self pid]: whole seconds until every live holder (other than self) reaches its recorded deadline,
# plus 1 s per holder: what a waiting loader can still meet once a turn has closed (header)
hll_holders_need() {
    local self=${1:-$$} f
    for f in "$HLL_BASE.d/holders"/*; do
        [ -f "$f" ] || continue
        cat "$f" 2>/dev/null; echo
    done | awk -v now="$(hll_now)" -v self="$self" '
        { pid = ""; dl = ""
          for (i = 1; i <= NF; i++) { split($i, kv, "="); if (kv[1] == "pid") pid = kv[2]; if (kv[1] == "deadline") dl = kv[2] }
          if (pid == "" || pid == self || dl == "") next
          if (system("kill -0 " pid " 2>/dev/null") != 0) next
          n++; r = dl - now; if (r > m) m = r }
        END { c = m + n; printf "%d\n", (c > int(c)) ? int(c) + 1 : c }'
}

# hll_cap [mode]: the bound on a wait that starts now (header).  mode exclusive (and arm) adds the turns a loader can
# meet.
hll_cap() {
    local mode=${1:-shared} now f turn div
    now=$(hll_now)
    turn=$(hll_turn)
    div=$(hll_turn_div)
    for f in "$HLL_BASE.d/holders"/* "$HLL_BASE.d/waiting"/*; do
        [ -f "$f" ] || continue
        echo "$(basename "$(dirname "$f")") $(cat "$f" 2>/dev/null)"
    done | awk -v now="$now" -v self="$$" -v tl="${turn% *}" -v tlen="${turn#* }" -v div="$div" -v mode="$mode" '
        { kind = $1; pid = ""; dl = ""; hs = ""; md = ""
          for (i = 2; i <= NF; i++) { split($i, kv, "="); if (kv[1] == "pid") pid = kv[2]; if (kv[1] == "deadline") dl = kv[2]; if (kv[1] == "hold_s") hs = kv[2]; if (kv[1] == "mode") md = kv[2] }
          if (pid == "" || pid == self) next
          if (system("kill -0 " pid " 2>/dev/null") != 0) next
          n++
          if (kind == "holders") { r = dl - now; if (r > m) m = r }
          else w += hs
          if (md == "exclusive") nx++
          if (md == "exclusive" && div > 0 && hs / div > tmax) tmax = hs / div }
        END { if (div > 0 && tlen > tmax) tmax = tlen
              c = m + w + n + tl
              # an exclusive taker meets the open turn and one turn after every exclusive hold ahead of it, its own
              # included: at least 2, as before.  An arm is bounded as an exclusive taker is (ARMS, header).
              k = nx + 1; if (k < 2) k = 2
              if ((mode == "exclusive" || mode == "arm") && div > 0) c += k * tmax
              printf "%d\n", (c > int(c)) ? int(c) + 1 : c }'
}

# hll_names: every holder and waiter record, live or dead
hll_names() {
    local f p s
    for f in "$HLL_BASE.d/holders"/* "$HLL_BASE.d/waiting"/*; do
        [ -f "$f" ] || continue
        p=$(basename "$f"); s=live
        kill -0 "$p" 2>/dev/null || s=dead
        printf '%s[%s %s] ' "$(basename "$(dirname "$f")" | sed 's/s$//')" "$s" "$(cat "$f" 2>/dev/null)"
    done
    printf 'turn[%s] ' "$(hll_turn)"
}

hll_wait_rec() {  # <begin|end> [cap mode]
    [ -n "${MXFS_LAP_WAIT_FILE:-}" ] || return 0
    if [ "$1" = begin ]; then
        echo "begin $$ $(hll_now) $2 host_load_lock_$3" >> "$MXFS_LAP_WAIT_FILE"
    else
        echo "end $$ $(hll_now)" >> "$MXFS_LAP_WAIT_FILE"
    fi
}

# the holder process: owns both flocks; status lines go to <st>
hll_hold() {  # <shared|exclusive|arm> <st> <caller pid> <cap> <hold s> [<epoch the wait began> [<who> [<arm field>]]]
    local mode=$1 st=$2 parent=$3 cap=$4 hold=$5 t0=${6:-} who=${7:-} armf=${8:-} rem turn tleft yielded=0 armyield=0
    local need newcap ext=0 fmode=$1 kind=lap dl aorder=1 tg gw
    # an arm holds the flock shared, as any lap does; only the order differs (ARMS, header).  HOSTLOAD_ARM_ORDER=0, the
    # control: an arm is ordered as any shared lap and loaders do not order themselves with arms (the old order)
    [ "${HOSTLOAD_ARM_ORDER:-1}" = 0 ] && aorder=0
    [ "$mode" = arm ] && { fmode=shared; [ "$aorder" = 1 ] && kind=arm; }
    exec 8>>"$HLL_BASE.gate" 9>>"$HLL_BASE.rw"
    [ -n "$t0" ] || t0=$(hll_now)
    while :; do
        rem=$(awk -v c="$cap" -v t0="$t0" -v now="$(hll_now)" 'BEGIN { r = c - (now - t0); if (r < 0) r = 0; printf "%.2f\n", r }')
        # THE FIRST WAIT AT THE GATE IS AT LEAST 10 S when the bound is derived (hll_cap).  Takers that start in the same
        # instant each read the records before the others wrote theirs, so each derives a bound of 0 s; the gate is held
        # for the fraction of a second it takes to grant one, and the second of two shared takers, which nothing keeps
        # out, gave up at once (tests/host_load_lock_selftest.sh same_instant: 37 of 40 pairs lost one).
        gw=$rem
        [ "$yielded" = 0 ] && [ -z "${HOSTLOAD_LOCK_MAX_WAIT_S:-}" ] && [ "${rem%.*}" -lt 10 ] && gw=10
        if ! flock -x -w "$gw" 8; then echo "abort gate bound_s=$cap" > "$st.tmp"; mv "$st.tmp" "$st"; exit 1; fi
        # ARMS (header): an arm waits for every live loader that asked before it, in a turn or out of one.  While it
        # waits its bound follows what those loaders and the holders can still take (hll_arm_need); past it, it ends.
        if [ "$kind" = arm ] && hll_older_loader "$parent" "$t0"; then
            need=$(hll_arm_need "$parent" "$t0")
            newcap=$(awk -v t0="$t0" -v now="$(hll_now)" -v n="$need" 'BEGIN { c = (now - t0) + n; printf "%d\n", (c > int(c)) ? int(c) + 1 : c }')
            if [ "$newcap" -gt "${cap%.*}" ]; then
                echo "HOSTLOAD-LOCK arm bound extended to ${newcap} s from ${cap} s (behind the loaders that asked before it: their grant bound + hold, and the holders' deadlines, + 1 s each = ${need} s) $(date -u +%FT%TZ)"
                cap=$newcap; ext=1
                [ -n "${MXFS_LAP_WAIT_FILE:-}" ] && echo "begin $parent $t0 $cap host_load_lock_arm" >> "$MXFS_LAP_WAIT_FILE"
            fi
            if awk -v c="$cap" -v t0="$t0" -v now="$(hll_now)" 'BEGIN { exit !(now - t0 > c) }'; then
                flock -u 8; echo "abort order bound_s=$cap" > "$st.tmp"; mv "$st.tmp" "$st"; exit 1
            fi
            hll_dbg "arm yields to an older loader"
            flock -u 8; yielded=1; sleep 0.2; continue
        fi
        # LOADERS IN THE ORDER THEY ASKED (header): a loader that holds the gate while one that asked before it still
        # waits gives the gate back; the older one is then the only loader that keeps it
        if [ "$fmode" = exclusive ] && [ "$(hll_loader_order)" = 1 ] && hll_older_loader "$parent" "$t0"; then
            flock -u 8; yielded=1; sleep 0.2; continue
        fi
        # ARMS (header): a loader waits for every live arm that asked before it
        if [ "$fmode" = exclusive ] && [ "$aorder" = 1 ] && hll_older_arm "$parent" "$t0"; then
            flock -u 8; yielded=1; armyield=1; sleep 0.2; continue
        fi
        turn=$(hll_turn); tleft=${turn% *}
        hll_dbg "$mode gate turn_left=$tleft yielded=$yielded"
        if [ "$(hll_turn_div)" != 0 ]; then
            # the TURN (header): during it a loader yields the gate to every shared lap holding or waiting, whatever
            # its hold -- but not to a waiting arm, which is ordered with the loaders instead (ARMS, header)
            if [ "$fmode" = exclusive ] && [ "$tleft" != 0 ] &&
                    { if [ "$aorder" = 1 ]; then hll_lap_present "$parent"; else hll_present shared "$parent"; fi; }; then
                flock -u 8; yielded=1; sleep 0.2; continue
            fi
            # outside a turn a shared lap never goes ahead of a waiting loader (the old order); an arm keeps the order
            # above instead
            if [ "$kind" = lap ] && [ "$fmode" = shared ] && [ "$tleft" = 0 ] && hll_waiting_exclusive "$parent"; then
                flock -u 8; yielded=1; sleep 0.2; continue
            fi
        fi
        # a loader that gave way to a turn meets what the turn admitted, and one that gave way to an older arm meets
        # that arm's hold: its bound is extended from the holders' recorded deadlines (header).  Here the turn has
        # closed or no shared lap is left, and no older arm waits, so nothing more is admitted ahead of it.
        if [ "$fmode" = exclusive ] && [ "$yielded" = 1 ] && { [ "$(hll_turn_div)" != 0 ] || [ "$armyield" = 1 ]; }; then
            need=$(hll_holders_need "$parent")
            newcap=$(awk -v t0="$t0" -v now="$(hll_now)" -v n="$need" 'BEGIN { c = (now - t0) + n; printf "%d\n", (c > int(c)) ? int(c) + 1 : c }')
            if [ "$newcap" -gt "${cap%.*}" ]; then
                echo "HOSTLOAD-LOCK exclusive bound extended to ${newcap} s from ${cap} s (the holders admitted ahead of it: max deadline left + 1 s each = ${need} s) $(date -u +%FT%TZ)"
                cap=$newcap; ext=1
                [ -n "${MXFS_LAP_WAIT_FILE:-}" ] && echo "begin $parent $t0 $cap host_load_lock_exclusive" >> "$MXFS_LAP_WAIT_FILE"
                hll_rec_bound "$parent" "$cap"
            fi
        fi
        rem=$(awk -v c="$cap" -v t0="$t0" -v now="$(hll_now)" 'BEGIN { r = c - (now - t0); if (r < 0) r = 0; printf "%.2f\n", r }')
        hll_dbg "$mode waits rw (gate held)"
        if [ "$fmode" = exclusive ]; then flock -x -w "$rem" 9; else flock -s -w "$rem" 9; fi ||
            { echo "abort rw bound_s=$cap" > "$st.tmp"; mv "$st.tmp" "$st"; exit 1; }
        hll_dbg "$mode got rw"
        # a loader that was already waiting on rw when the turn opened is granted rw the moment the holder lets go
        # (the holder writes the turn first): checked again here, it hands rw and the gate back unused and yields
        if [ "$fmode" = exclusive ] && [ "$(hll_turn_div)" != 0 ]; then
            turn=$(hll_turn); tleft=${turn% *}
            if [ "$tleft" != 0 ] &&
                    { if [ "$aorder" = 1 ]; then hll_lap_present "$parent"; else hll_present shared "$parent"; fi; }; then
                flock -u 9; flock -u 8; yielded=1; sleep 0.2; continue
            fi
        fi
        break
    done
    # THE HOLD IS PUBLISHED UNDER THE GATE.  The caller wrote the holder record once it noticed the grant (it polls
    # every 0.1 s) and removed its waiting record just before: a loader taking the gate in a turn in that gap found no
    # shared lap, kept the gate through the turn while it waited on rw, and every shared lap arriving in the turn
    # waited at the gate behind it (tests/lap_queue_arm_selftest.sh no_overtake_in_turn, HLL_DEBUG trace: 'exclusive gate
    # turn_left=1.84 yielded=0' then 'waits rw (gate held)' 20 ms after a shared grant).  So the holder moves the
    # record from waiting to holders itself, before it lets the gate go.
    if [ -n "$who" ]; then
        tg=$(hll_now)
        echo "pid=$parent holder=$BASHPID who=$who mode=$fmode since=${tg%.*} deadline=$(awk -v t="$tg" -v h="$hold" 'BEGIN { printf "%d\n", t + h }') hold_s=$hold$armf" > "$HLL_BASE.d/rec.tmp.$parent" &&
            mv -f "$HLL_BASE.d/rec.tmp.$parent" "$HLL_BASE.d/holders/$parent"
        rm -f "$HLL_BASE.d/waiting/$parent"
    fi
    hll_dbg "$mode granted"
    flock -u 8
    exec 8>&-
    echo "granted yielded=$yielded extended=$ext bound_s=$cap" > "$st.tmp"; mv "$st.tmp" "$st"
    # held until the caller lets go or exits; after the caller is gone, only while the process its keep file names
    # still runs and no longer than this hold's deadline (A HOLD OUTLIVES ITS CALLER ONLY WHILE ITS LAP RUNS, header)
    dl=$(awk -v t="$(hll_now)" -v h="$hold" 'BEGIN { printf "%d\n", t + h }')
    while [ ! -e "$st.release" ]; do
        if ! kill -0 "$parent" 2>/dev/null; then
            hll_keep_alive "$st.keep" && [ "$(date +%s)" -lt "$dl" ] || break
        fi
        sleep 0.2
    done
    [ -e "$st.release" ] || rm -f "$HLL_BASE.d/holders/$parent" "$st.keep"
    exit 0
}

# hll_acquire <shared|exclusive|arm> <who>: 0 granted; 75 ABORT (printed); 2 the lock cannot be set up.  arm: a
# shared hold for a queue's arm (ARMS, header), its descriptor from HOSTLOAD_LOCK_ARM.
hll_acquire() {
    local mode=$1 who=$2 cap t0 t1 waited hold r fmode=$1 armf=""
    case $mode in
        shared|exclusive) ;;
        arm) fmode=shared; armf=" arm=$(echo "${HOSTLOAD_LOCK_ARM:-arm}" | tr ' ' '_')" ;;
        *) echo "RESULT: ABORT host_load_lock: mode must be shared, exclusive or arm: $mode"; return 2 ;;
    esac
    hll_init || { echo "RESULT: ABORT host_load_lock: cannot create $HLL_BASE.{gate,rw,d}"; return 2; }
    hold=${HOSTLOAD_LOCK_HOLD_S:-7200}
    cap=${HOSTLOAD_LOCK_MAX_WAIT_S:-$(hll_cap "$mode")}
    HLL_ST=$(mktemp "${TMPDIR:-/tmp}/hll_st.XXXXXX") || return 2
    rm -f "$HLL_ST"
    t0=$(hll_now)
    echo "pid=$$ who=$(echo "$who" | tr ' ' '_') mode=$fmode since=${t0%.*} asked=$t0 hold_s=$hold bound_s=${cap%.*}$armf" > "$HLL_BASE.d/waiting/$$"
    hll_wait_rec begin "$cap" "$mode"
    hll_busy $$ && echo "HOSTLOAD-LOCK $mode for [$who] waits (bound ${cap} s) on: $(hll_names) $(date -u +%FT%TZ)"
    ( hll_hold "$mode" "$HLL_ST" $$ "$cap" "$hold" "$t0" "$(echo "$who" | tr ' ' '_')" "$armf" ) &
    HLL_HOLDER_PID=$!
    # the caller's own bound: the holder's cap plus the 1 s it may take to say so
    while [ ! -s "$HLL_ST" ]; do
        if ! kill -0 "$HLL_HOLDER_PID" 2>/dev/null; then sleep 0.2; [ -s "$HLL_ST" ] || echo "abort holder_died" > "$HLL_ST"; break; fi
        sleep 0.1
    done
    t1=$(hll_now)
    waited=$(awk -v a="$t0" -v b="$t1" 'BEGIN { printf "%.1f\n", b - a }')
    hll_wait_rec end
    rm -f "$HLL_BASE.d/waiting/$$"
    r=$(cat "$HLL_ST")
    case $r in
        granted*) ;;
        *)
            echo "RESULT: ABORT host_load_lock: $mode for [$who] not granted inside its bound of ${cap} s (from the holders' deadlines when it began; $r after ${waited} s); holders: $(hll_names)"
            wait "$HLL_HOLDER_PID" 2>/dev/null
            rm -f "$HLL_ST" "$HLL_ST.tmp"; HLL_HOLDER_PID=""; HLL_ST=""
            return 75 ;;
    esac
    HLL_REC="$HLL_BASE.d/holders/$$"; HLL_MODE=$fmode; HLL_T1=$t1; HLL_WHO=$(echo "$who" | tr ' ' '_')
    # the holder published it under the gate (THE HOLD IS PUBLISHED UNDER THE GATE, hll_hold); written here only if not
    [ -f "$HLL_REC" ] ||
        echo "pid=$$ holder=$HLL_HOLDER_PID who=$HLL_WHO mode=$fmode since=${t1%.*} deadline=$(awk -v t="$t1" -v h="$hold" 'BEGIN { printf "%d\n", t + h }') hold_s=$hold$armf" > "$HLL_REC"
    echo "HOSTLOAD-LOCK $mode granted to [$who] after ${waited} s (bound ${cap} s; turn_div=$(hll_turn_div) ${r#granted }) $(date -u +%FT%TZ)"
    return 0
}

hll_release() {
    [ -n "$HLL_HOLDER_PID" ] || return 0
    local div held tlen
    # an exclusive hold, as it ends, opens the other lanes' turn (header); written before the rw lock is let go, so a
    # loader waiting behind this one already sees it when it is granted the gate
    div=$(hll_turn_div)
    if [ "$HLL_MODE" = exclusive ] && [ "$div" != 0 ] && [ -n "$HLL_T1" ]; then
        held=$(awk -v a="$HLL_T1" -v b="$(hll_now)" 'BEGIN { printf "%d\n", b - a }')
        tlen=$(( held / div ))
        if [ "$tlen" -gt 0 ]; then
            echo "until=$(awk -v t="$(hll_now)" -v l="$tlen" 'BEGIN { printf "%.2f\n", t + l }') len=$tlen from=$HLL_WHO held=$held" > "$HLL_BASE.turn.tmp.$$" &&
                mv -f "$HLL_BASE.turn.tmp.$$" "$HLL_BASE.turn"
            echo "HOSTLOAD-LOCK turn opened: ${tlen} s for the other lanes after [$HLL_WHO]'s ${held} s exclusive hold (turn_div=$div) $(date -u +%FT%TZ)"
        fi
    fi
    : > "$HLL_ST.release"
    wait "$HLL_HOLDER_PID" 2>/dev/null
    rm -f "$HLL_REC" "$HLL_ST" "$HLL_ST.release" "$HLL_ST.tmp" "$HLL_ST.keep" "$HLL_ST.keep.tmp"
    HLL_HOLDER_PID=""; HLL_ST=""; HLL_REC=""; HLL_MODE=""; HLL_T1=""; HLL_WHO=""
}

# hll_lap_mode <command...>: how tests/lap_queue.sh holds the lock around a lap -- 'self' when a word of the command
# names a script marked '# host_load_lock: self' (a loader: it takes the lock itself), 'none' when the line sets
# HOSTLOAD_LAP=none among its leading assignments or a word names a script marked '# host_load_lock: none' (a lap that
# neither loads sda nor measures: it takes no lock), else 'shared'.  Explicit marks only: nothing is exempt by default.
hll_lap_mode() {
    local cmd="$*" w script lead=1 mode=shared
    for w in $cmd; do
        if [ "$lead" = 1 ]; then
            case ${w%%=*} in
                "$w"|''|[!A-Za-z_]*|*[!A-Za-z0-9_]*) lead=0 ;;
                *) [ "$w" = HOSTLOAD_LAP=none ] && mode=none; continue ;;
            esac
        fi
        case $w in
            */*.sh|*/*.py)
                [ -f "$w" ] || continue
                if grep -q '^# host_load_lock: self' "$w" 2>/dev/null; then echo self; return 0; fi
                grep -q '^# host_load_lock: none' "$w" 2>/dev/null && mode=none ;;
        esac
    done
    echo "$mode"
}

# hll_start_mark <who>: the wrapped side of tests/with_host_load.sh LOAD=1's start marker.  That wrapper exports
# HOSTLOAD_START_MARK and starts its load only when the file appears, so a lap's prep (and its host preflight, which
# refuses a saturated host) runs before the load.  A wrapped script calls this once its prep has passed and its
# workload is about to start: it touches the marker, once, and prints 'HOSTLOAD mark touched <utc> by <who>' so a
# grader can cut the loaded span from the run's log.  With HOSTLOAD_START_MARK unset (a run nobody wrapped) or the
# marker already there (a second run.sh inside one wrapped command), it does nothing and prints nothing.
# 0 = touched now; 1 = nothing to do; 2 = the touch failed (printed; the load then never starts, which the wrapper
# reports as 'load never started').
hll_start_mark() {
    [ -n "${HOSTLOAD_START_MARK:-}" ] || return 1
    [ -e "$HOSTLOAD_START_MARK" ] && return 1
    if ! : > "$HOSTLOAD_START_MARK"; then
        echo "HOSTLOAD mark NOT touched by ${1:-?}: cannot create $HOSTLOAD_START_MARK (the load will not start)"
        return 2
    fi
    echo "HOSTLOAD mark touched $(date -u +%FT%TZ) by ${1:-?}"
    return 0
}

# hll_with <mode> <who> <command...>: the command's status; 75 when the lock was not granted (never runs unlocked)
hll_with() {
    local mode=$1 who=$2 rc cpid
    shift 2
    # SELF names the script the lock was taken for, so its own prologue (re-run by this call) does not come back here
    if [ "${HOSTLOAD_LOCK:-1}" = 0 ]; then
        echo "HOSTLOAD-LOCK off (HOSTLOAD_LOCK=0): $mode for [$who] not taken; running unlocked, as before"
        HOSTLOAD_LOCK_HELD=off HOSTLOAD_LOCK_SELF=$1 "$@"
        return $?
    fi
    # already under a hold (a loader run by a lap, a run.sh under a loader): a shared need or an exclusive hold
    # covers it; an exclusive need under a shared hold cannot be met (an upgrade behind other readers can wait
    # forever), so it is refused, never run under the shared hold
    case ${HOSTLOAD_LOCK_HELD:-} in
        off|exclusive) HOSTLOAD_LOCK_SELF=$1 "$@"; return $? ;;
        shared)
            if [ "$mode" = exclusive ]; then
                echo "RESULT: ABORT host_load_lock: [$who] needs the lock exclusive but runs under a shared hold it cannot upgrade; run it as a lap of its own (a queue line naming a script marked '# host_load_lock: self')"
                return 75
            fi
            HOSTLOAD_LOCK_SELF=$1 "$@"; return $? ;;
    esac
    hll_acquire "$mode" "$who" || return $?
    trap 'kill -TERM "$cpid" 2>/dev/null; wait "$cpid" 2>/dev/null; hll_release; exit 143' TERM INT
    HOSTLOAD_LOCK_HELD=$mode HOSTLOAD_LOCK_SELF=$1 "$@" &
    cpid=$!
    wait "$cpid"
    rc=$?
    trap - TERM INT
    hll_release
    return $rc
}

if [ "${BASH_SOURCE[0]}" = "$0" ]; then
    case ${1:-} in
        with) shift; [ $# -ge 3 ] || { echo "usage: $0 with <shared|exclusive> <who> <command...>"; exit 2; }
              hll_with "$@"; exit $? ;;
        cap) hll_init >/dev/null 2>&1; hll_cap "${2:-shared}"; exit 0 ;;
        names) hll_names; echo; exit 0 ;;
        lapmode) shift; hll_lap_mode "$@"; exit 0 ;;
        # keep <file> <command...>: an arm's lap (tests/lap_queue.sh).  Writes this process's pid and start time to
        # <file> and becomes the command (same pid), so the arm's holder keeps the hold while it runs even if the queue
        # that started it is gone (A HOLD OUTLIVES ITS CALLER ONLY WHILE ITS LAP RUNS, header)
        keep) shift; [ $# -ge 2 ] || { echo "usage: $0 keep <file> <command...>"; exit 2; }
              f=$1; shift
              echo "$$ $(hll_starttime $$)" > "$f.tmp" && mv -f "$f.tmp" "$f"
              exec "$@" ;;
        *) echo "usage: $0 with <shared|exclusive> <who> <command...> | cap [shared|exclusive|arm] | names | lapmode <command...> | keep <file> <command...>"; exit 2 ;;
    esac
fi
