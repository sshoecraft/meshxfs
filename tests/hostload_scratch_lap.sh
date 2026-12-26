#!/bin/bash
# tests/hostload_scratch_lap.sh [arms] -- a real shaped host load's space test, scratch file and its removal, on clyde.
#
# WHY.  On 2026-11-23 lapq_cq1's f3 left a 140 GiB fio scratch in /mxfs/contention: the ccdirector run carrying the queue
# was stopped, the lap's process tree was killed within seconds, tests/with_host_load.sh's EXIT trap never reached its
# rm, and the setsid'd fio wrote on (D-RIG-EVIDENCE-DISK-MXFS-AT-17G-FREE-NO-RETENTION-BOUND-STORM-LAPS-ABORT).  The space
# test also ran only after the exclusive lock wait (D-WITH-HOST-LOAD-CHECKS-FREE-SPACE-ONLY-AFTER-THE-EXCLUSIVE-LOCK-WAIT)
# and budgeted 16 GiB for a file that reaches (jobs-1)*4+16 GiB.  tests/hostload_space_selftest.sh covers the refusal
# and the queue off the rig with no fio; this lap runs the real script with a real fio and the real host-load lock.
#
# The load is the smallest shape that makes the same kind of scratch: 2 jobs, depth 1, 1 MiB writes, 20 MiB/s each
# (HSL_SHAPE), whose file reaches 20 GiB; the wrapped "lap" touches the start marker and sleeps HSL_HOLD_S.  Arms (all
# by default, in this order; name a subset as arguments):
#   pass          enough space: rc 0, the space test passes before the lock, the scratch is 20 GiB (st_size, read
#                 5 s into the load), STOP file_removed=yes in contention.log, no file and no fio afterwards
#   floor         MXFS_PREFLIGHT_MIN_FREE_GB above what /mxfs has: rc 2 within 5 s, 'RESULT: NOT-RUN
#                 precondition=hostload_space ... when=before', no HOSTLOAD-LOCK line, no scratch
#   kill          the loader's whole process group SIGKILLed 5 s into the load (as the run stop of 2026-11-23 killed
#                 lapq_cq1's tree): 10 s later no process holds the scratch, the file is gone, contention.log has
#                 OWNER-GONE ... file_removed=yes for it
#   kill_control  the same with HOSTLOAD_LOAD_GUARD=0 (fio started bare, as before): 10 s later fio still holds the file
#                 (the orphan of 2026-11-23); the orphan is left for the next arm
#   reap          a next loaded run (the pass arm's shape) finds kill_control's orphan: REAPED ... holders_stopped= in
#                 contention.log, the orphan's file gone and no fio holding it, and its own run passes as in 'pass'
# Prints 'ARM <name> PASS|FAIL <why>' per arm and 'RESULT: PASS|FAIL hostload_scratch_lap arms=<n> failed=<n>'.
# Needs: the clyde-sda ccdirector lease held by the caller; the host-load lock is taken by with_host_load.sh itself
# (exclusive, LOAD=1).  Evidence: /mxfs/evidence/hostload_scratch_lap_<stamp>/ (each arm's output, small).
# BUDGET: per arm the lock wait (the host-load lock's own cap for an exclusive request at that moment, `host_load_lock.sh
# cap exclusive`, from the holders' recorded deadlines; HSL_LOCK_WAIT_S fixes one instead) + ~10 s prep + HSL_HOLD_S
# (20) + 10 s settle; a kill arm also waits 10 s after its kill.  Every run is under a timeout derived from those.
set -u
cd "$(dirname "$0")/.." || exit 2
REPO=$PWD
. tests/lib/contention_scratch.sh
SHAPE=${HSL_SHAPE:-2:1:1024:write:20}
HOLD_S=${HSL_HOLD_S:-20}
LOCK_WAIT_S=${HSL_LOCK_WAIT_S:-900}
ARMS=${*:-pass floor kill kill_control reap}
STAMP=$(date -u +%Y%m%dT%H%M%SZ)
EV=/mxfs/evidence/hostload_scratch_lap_$STAMP
mkdir -p "$EV" || exit 2
CLOG=/mxfs/evidence/contention.log
EXT=$(contention_extent_g "${SHAPE%%:*}")
RUN_T=$(( LOCK_WAIT_S + 10 + HOLD_S + 30 ))
fails=0; n=0
arm() { n=$((n + 1)); if [ "$2" = PASS ]; then echo "ARM $1 PASS $3"; else echo "ARM $1 FAIL $3"; fails=$((fails + 1)); fi; }
unset HOSTLOAD_LOCK HOSTLOAD_LOCK_HELD HOSTLOAD_LOCK_SELF HOSTLOAD_SPACE_EARLY HOSTLOAD_REAP_SCRATCH HOSTLOAD_LOAD_GUARD \
      HOSTLOAD_DRYRUN MXFS_LAPQ_LABEL MXFS_LAPQ_LAP
echo "hostload_scratch_lap shape=$SHAPE extent=${EXT}G hold=${HOLD_S}s arms=[$ARMS] evidence=$EV free=$(df -BG --output=avail /mxfs | tail -1 | tr -dc '0-9')G"

start_whl() {  # <label> <out> [env...]: one loaded run of the real script in a process group of its own, background
    local label=$1 out=$2 cap capenv=()
    shift 2
    # the lock's own wait cap for an exclusive request now (from the holders' recorded deadlines: another lane's arm
    # may hold shared for hours), unless HSL_LOCK_WAIT_S fixes one; the run's timeout is derived from it
    if [ -n "${HSL_LOCK_WAIT_S:-}" ]; then
        cap=$HSL_LOCK_WAIT_S; capenv=(HOSTLOAD_LOCK_MAX_WAIT_S="$cap")
    else
        cap=$(tests/lib/host_load_lock.sh cap exclusive 2>/dev/null | tr -dc '0-9'); cap=${cap:-0}
    fi
    LOCK_WAIT_S=$cap
    RUN_T=$(( cap + 10 + HOLD_S + 30 ))
    setsid env HOSTLOAD_OUT_DIR="$EV" "${capenv[@]}" HOSTLOAD_LOCK_HOLD_S=$(( HOLD_S + 60 )) \
        LOAD=1 HOSTLOAD_SHAPE="$SHAPE" "$@" timeout "$RUN_T" tests/with_host_load.sh "$label" \
        bash -c ': > "$HOSTLOAD_START_MARK"; sleep '"$HOLD_S" > "$out" 2>&1 &
    WPID=$!
}
wait_started() {  # <out> <label>: 0 once the load started (the scratch path in CF); 1 if the run ended first
    local out=$1 label=$2 t
    for t in $(seq 1 $(( (LOCK_WAIT_S + 30) * 5 ))); do
        if grep -aq "HOSTLOAD label=$label load started" "$out"; then
            CF=$(grep -ao "START label=hostload_$label .* file=[^ ]*" "$CLOG" | tail -1 | grep -o 'file=[^ ]*' | cut -d= -f2)
            [ -n "$CF" ] && return 0
        fi
        kill -0 "$WPID" 2>/dev/null || return 1
        sleep 0.2
    done
    return 1
}
size_g() { local s; s=$(stat -c %s -- "$1" 2>/dev/null) || { echo none; return; }; echo $(( s / 1073741824 )); }

pass_like() {  # <arm> <label> [env...]: a run that must pass and leave nothing behind
    local a=$1 label=$2 out=$EV/$1.out sz rc why=""
    shift 2
    start_whl "$label" "$out" "$@"
    if ! wait_started "$out" "$label"; then wait "$WPID"; arm "$a" FAIL "the load never started (rc=$?; $out)"; return; fi
    sleep 5
    sz=$(size_g "$CF")
    wait "$WPID"; rc=$?
    sleep 2
    [ "$rc" = 0 ] || why="$why rc=$rc"
    grep -aq '^RESULT: NOT-RUN' "$out" && why="$why refused"
    [ "$sz" = "$EXT" ] || why="$why scratch=${sz}G_want_${EXT}G"
    grep -aq "STOP label=hostload_$label .*file_removed=yes" "$CLOG" || why="$why no_STOP_file_removed=yes"
    [ -e "$CF" ] && why="$why scratch_left"
    [ -n "$(contention_holders "$CF")" ] && why="$why still_held"
    if [ -z "$why" ]; then arm "$a" PASS "rc=0 scratch=${sz}G removed ($CF)"; else arm "$a" FAIL "$why ($out)"; fi
}

kill_like() {  # <arm> <label> <guard 1|0>: SIGKILL the loader's whole group 5 s into the load
    local a=$1 label=$2 g=$3 out=$EV/$1.out held why=""
    start_whl "$label" "$out" HOSTLOAD_LOAD_GUARD="$g"
    if ! wait_started "$out" "$label"; then wait "$WPID"; arm "$a" FAIL "the load never started ($out)"; return; fi
    sleep 5
    [ -n "$(contention_holders "$CF")" ] || why="$why fio_not_holding_before_kill"
    kill -KILL -- "-$WPID"
    wait "$WPID" 2>/dev/null
    echo "$(date -u +%FT%TZ) SIGKILL sent to process group $WPID (arm $a)" >> "$out"
    sleep 10
    held=$(contention_holders "$CF")
    if [ "$g" = 1 ]; then
        [ -n "$held" ] && why="$why still_held_by=$(echo $held | tr ' ' ',')"
        [ -e "$CF" ] && why="$why scratch_left"
        grep -aq "OWNER-GONE label=hostload_$label .*file_removed=yes" "$CLOG" || why="$why no_OWNER-GONE"
        if [ -z "$why" ]; then arm "$a" PASS "guard stopped fio and removed $CF"; else arm "$a" FAIL "$why ($out)"; fi
    else
        [ -n "$held" ] || why="$why no_orphan(held_by_nothing)"
        [ -e "$CF" ] || why="$why scratch_gone"
        ORPHAN_CF=$CF; ORPHAN_HELD=$held
        if [ -z "$why" ]; then arm "$a" PASS "the orphan stands: $CF held by $(echo $held | tr ' ' ',')"; else arm "$a" FAIL "$why ($out)"; fi
    fi
}

ORPHAN_CF=""; ORPHAN_HELD=""
for a in $ARMS; do
    case $a in
        pass) pass_like pass "hsl_pass_$STAMP" ;;
        floor)
            free_g=$(df -BG --output=avail /mxfs | tail -1 | tr -dc '0-9')
            t0=$(date +%s)
            env HOSTLOAD_OUT_DIR="$EV" LOAD=1 HOSTLOAD_SHAPE="$SHAPE" MXFS_PREFLIGHT_MIN_FREE_GB=$(( free_g + 1000 )) \
                timeout 30 tests/with_host_load.sh "hsl_floor_$STAMP" bash -c ': > "$HOSTLOAD_START_MARK"; sleep 1' \
                > "$EV/floor.out" 2>&1
            rc=$?; wall=$(( $(date +%s) - t0 )); why=""
            [ "$rc" = 2 ] || why="$why rc=$rc"
            [ "$wall" -le 5 ] || why="$why wall=${wall}s"
            grep -aq '^RESULT: NOT-RUN precondition=hostload_space .*when=before' "$EV/floor.out" || why="$why no_RESULT_NOT-RUN_before"
            grep -aq 'HOSTLOAD-LOCK' "$EV/floor.out" && why="$why asked_for_the_lock"
            ls /mxfs/contention/hostload_hsl_floor_"$STAMP"_*.dat > /dev/null 2>&1 && why="$why scratch_made"
            if [ -z "$why" ]; then arm floor PASS "rc=2 in ${wall}s, refused before the lock"; else arm floor FAIL "$why ($EV/floor.out)"; fi ;;
        kill) kill_like kill "hsl_kill_$STAMP" 1 ;;
        kill_control) kill_like kill_control "hsl_killc_$STAMP" 0 ;;
        reap)
            if [ -z "$ORPHAN_CF" ] || [ ! -e "$ORPHAN_CF" ]; then arm reap FAIL "no orphan from kill_control to reap"; continue; fi
            pass_like reap_run "hsl_reap_$STAMP"
            why=""
            [ -e "$ORPHAN_CF" ] && why="$why orphan_file_left"
            [ -n "$(contention_holders "$ORPHAN_CF")" ] && why="$why orphan_still_held"
            grep -aq "REAPED file=$ORPHAN_CF .*holders_stopped=" "$CLOG" || why="$why no_REAPED_holders_stopped"
            if [ -z "$why" ]; then arm reap PASS "orphan $ORPHAN_CF (held by $(echo $ORPHAN_HELD | tr ' ' ',')) stopped and removed"; else arm reap FAIL "$why"; fi ;;
        *) arm "$a" FAIL "unknown arm" ;;
    esac
done
# a kill_control orphan nobody reaped (reap not run, or it failed) is stopped here, by the same proof
[ -n "$ORPHAN_CF" ] && [ -e "$ORPHAN_CF" ] && HOSTLOAD_REAP_SCRATCH=1 contention_reap hostload_scratch_lap_cleanup "$CLOG"
echo "evidence: $EV"
if [ "$fails" = 0 ]; then echo "RESULT: PASS hostload_scratch_lap arms=$n failed=0"; exit 0; fi
echo "RESULT: FAIL hostload_scratch_lap arms=$n failed=$fails"; exit 1
