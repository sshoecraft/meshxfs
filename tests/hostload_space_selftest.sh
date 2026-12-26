#!/bin/bash
# tests/hostload_space_selftest.sh -- the shaped host load's space precondition, off the rig.
#
# WHY.  tests/with_host_load.sh tested /mxfs's free space only after its exclusive host-load lock was granted: lapq_ctx1's
# loaded laps waited 444 s and 764 s for the lock, then exited 2 in two seconds with no RESULT line, and the queue started
# the next loaded lap into the same refusal (D-WITH-HOST-LOAD-CHECKS-FREE-SPACE-ONLY-AFTER-THE-EXCLUSIVE-LOCK-WAIT).  And a
# shaped run killed without its EXIT trap left its 16-140 GiB scratch in /mxfs/contention (lapq_cq1 f3, 140 GiB:
# D-RIG-EVIDENCE-DISK-MXFS-AT-17G-FREE-NO-RETENTION-BOUND-STORM-LAPS-ABORT).
#
# Every case runs the real tests/with_host_load.sh (and, for the queue cases, the real tests/lap_queue.sh) with
# lapq_ctx1's own shape and bound (2073 LOAD=1 HOSTLOAD_SHAPE=32:1024:1024:write:450), on a private host-load lock
# (HOSTLOAD_LOCK_BASE, a mktemp path) that a shared holder keeps busy for HOLD_S seconds, so a run that asks for the lock
# waits for it.  The space is made too little by raising MXFS_PREFLIGHT_MIN_FREE_GB (the floor the real check adds) above
# what /mxfs has; nothing is lowered, no fio ever starts (every run refuses before its load).
#   early           refused BEFORE asking for the lock: exit 2 within 5 s while the holder still runs, 'RESULT: NOT-RUN
#                   precondition=hostload_space ... when=before ... skip_match=HOSTLOAD_SHAPE='
#   early_control   HOSTLOAD_SPACE_EARLY=0: it waits for the lock (at least the holder's rest), then refuses 'when=after'
#   reap            a scratch file named for a pid that is gone is removed, one named for a live pid is kept
#   reap_control    HOSTLOAD_REAP_SCRATCH=0: the gone pid's file is kept
#   reap_held       a gone pid's file still held open by a process that is not fio is kept, and REAP-SKIPPED logged
#                   (the real fio cases, guard and orphan, are tests/hostload_scratch_lap.sh's, on the rig)
#   credit          a running load's allocated scratch (held open, named for a live pid) is credited before the lock and
#                   not after the grant: with the need 2 GiB above free and 4 GiB credited, the run waits for the lock
#                   and refuses 'credit=0G ... when=after'; the running load's file is untouched
#   queue_skip      a queue of four laps (shaped, plain, shaped, LOAD=0 with the same shape): lap 1 NOT-RUN rc 2, lap 2
#                   runs rc 0, lap 3 recorded NOT-RUN skipped rc 75 without running (no with_host_load line in its
#                   console), lap 4 runs rc 0 (skip_unless=LOAD=0: a no-load line does not share the precondition)
#   queue_control   LAPQ_SKIP_FAILED_PRECOND=0: lap 3 runs and refuses by itself (rc 2); lap 4 runs rc 0
# BUDGET: holder 12 s per lock case, each refused run < 5 s, two queues of three laps (~1 s host census each + 1 s
# sleep): ~70 s; every run under a timeout derived from its case.
set -u
cd "$(dirname "$0")/.." || exit 2
TMP=$(mktemp -d "${TMPDIR:-/tmp}/hostload_space_selftest.XXXXXX") || exit 2
unset HOSTLOAD_LOCK HOSTLOAD_LOCK_HELD HOSTLOAD_LOCK_MAX_WAIT_S HOSTLOAD_LOCK_HOLD_S HOSTLOAD_LOCK_SELF MXFS_LAP_WAIT_FILE \
      MXFS_LAPQ_LABEL MXFS_LAPQ_LAP HOSTLOAD_SPACE_EARLY HOSTLOAD_REAP_SCRATCH LAPQ_SKIP_FAILED_PRECOND
SHAPE=32:1024:1024:write:450
HOLD_S=12
free_g=$(df -BG --output=avail /mxfs | tail -1 | tr -dc '0-9')
BIG=$(( free_g + 1000 ))            # MXFS_PREFLIGHT_MIN_FREE_GB above what /mxfs has: the need cannot be met
fails=0
ok() { if [ "$2" = "$3" ]; then echo "  PASS $1 ($2)"; else echo "  FAIL $1 got=$2 want=$3"; fails=$((fails + 1)); fi; }
holder() {  # <base>: a shared holder of the private lock for HOLD_S seconds, in the background
    HOSTLOAD_LOCK_BASE=$1 HOSTLOAD_LOCK_HOLD_S=$((HOLD_S + 10)) tests/lib/host_load_lock.sh with shared selftest_holder sleep "$HOLD_S" > "$TMP/holder.out" 2>&1 &
    sleep 1
}
run_whl() {  # <base> <out> [env...]: one shaped run of the real script, lapq_ctx1's shape
    local base=$1 out=$2; shift 2
    local t0=$(date +%s)
    env HOSTLOAD_LOCK_BASE="$base" HOSTLOAD_OUT_DIR="$TMP" LOAD=1 HOSTLOAD_SHAPE=$SHAPE MXFS_PREFLIGHT_MIN_FREE_GB=$BIG "$@" \
        timeout $((HOLD_S + 30)) tests/with_host_load.sh selftest_space sleep 1 > "$out" 2>&1
    echo "rc=$? wall=$(( $(date +%s) - t0 ))" >> "$out"
}
field() { grep -ao "$2=[^ ]*" "$1" | tail -1 | cut -d= -f2; }

echo "=== early"
B=$TMP/lock_early; holder "$B"
run_whl "$B" "$TMP/early.out"
ok "early: exit 2" "$(field "$TMP/early.out" rc)" 2
ok "early: refused within 5 s (before the lock)" "$(( $(field "$TMP/early.out" wall) <= 5 ))" 1
ok "early: RESULT NOT-RUN before the lock" "$(grep -c '^RESULT: NOT-RUN precondition=hostload_space .*when=before .*skip_match=HOSTLOAD_SHAPE=' "$TMP/early.out")" 1
ok "early: never asked for the lock" "$(grep -c 'HOSTLOAD-LOCK exclusive' "$TMP/early.out")" 0
wait

echo "=== early_control"
B=$TMP/lock_ctl; holder "$B"
run_whl "$B" "$TMP/early_ctl.out" HOSTLOAD_SPACE_EARLY=0
ok "early_control: exit 2" "$(field "$TMP/early_ctl.out" rc)" 2
ok "early_control: waited for the lock (>= $((HOLD_S - 3)) s)" "$(( $(field "$TMP/early_ctl.out" wall) >= HOLD_S - 3 ))" 1
ok "early_control: refused after the grant" "$(grep -c '^RESULT: NOT-RUN precondition=hostload_space .*when=after' "$TMP/early_ctl.out")" 1
wait

echo "=== reap"
mkdir -p /mxfs/contention
true & gone=$!; wait "$gone"
sleep 60 & live=$!
DEAD=/mxfs/contention/hostload_selftest_${gone}.dat LIVE=/mxfs/contention/hostload_selftest_${live}.dat
printf 'x' > "$DEAD"; printf 'x' > "$LIVE"
run_whl "$TMP/lock_reap" "$TMP/reap_ctl.out" HOSTLOAD_REAP_SCRATCH=0
ok "reap_control: the gone pid's file kept" "$([ -e "$DEAD" ] && echo 1 || echo 0)" 1
run_whl "$TMP/lock_reap" "$TMP/reap.out"
ok "reap: the gone pid's file removed" "$([ -e "$DEAD" ] && echo 1 || echo 0)" 0
ok "reap: the live pid's file kept" "$([ -e "$LIVE" ] && echo 1 || echo 0)" 1
ok "reap: contention.log names it" "$(grep -c "REAPED file=$DEAD writer_pid=$gone" /mxfs/evidence/contention.log | awk '{print ($1 > 0)}')" 1
kill "$live" 2>/dev/null; wait "$live" 2>/dev/null
rm -f -- "$LIVE" "$DEAD"
echo "=== reap_held"
# a gone writer's file that a process other than fio still holds open is left (tests/lib/contention_scratch.sh: only an
# unguarded fio holder is stopped), and the skip is logged
true & gone=$!; wait "$gone"
HELD=/mxfs/contention/hostload_selftest_${gone}.dat
printf 'x' > "$HELD"
sleep 60 < "$HELD" & holder=$!
run_whl "$TMP/lock_reap" "$TMP/reap_held.out"
ok "reap_held: the file held by a non-fio process kept" "$([ -e "$HELD" ] && echo 1 || echo 0)" 1
ok "reap_held: its holder left running" "$(kill -0 "$holder" 2>/dev/null && echo 1 || echo 0)" 1
ok "reap_held: contention.log names the skip" "$(grep -c "REAP-SKIPPED file=$HELD writer_pid=$gone held_by=$holder:sleep" /mxfs/evidence/contention.log | awk '{print ($1 > 0)}')" 1
kill "$holder" 2>/dev/null; wait "$holder" 2>/dev/null
rm -f -- "$HELD"
echo "=== credit"
# a running load's scratch (here 4 GiB allocated, held open, named for a live pid) is credited by the test before the
# lock (that load holds the exclusive lock; its file goes with it), never by the test after the grant: the need is set
# 2 GiB above what /mxfs has, so the early test passes on the credit and the run waits for the lock, then refuses
sleep 120 & cowner=$!
CRED=/mxfs/contention/hostload_selftest_${cowner}.dat
fallocate -l 4G "$CRED"
sleep 120 < "$CRED" & cholder=$!
free_now=$(df -BG --output=avail /mxfs | tail -1 | tr -dc '0-9')
floor=$(( free_now + 2 - 140 - 20 ))      # need = 140 (the 32-job extent) + floor + 20 = free + 2
B=$TMP/lock_credit; holder "$B"
env HOSTLOAD_LOCK_BASE="$B" HOSTLOAD_OUT_DIR="$TMP" LOAD=1 HOSTLOAD_SHAPE=$SHAPE MXFS_PREFLIGHT_MIN_FREE_GB=$floor \
    timeout $((HOLD_S + 30)) tests/with_host_load.sh selftest_credit sleep 1 > "$TMP/credit.out" 2>&1
echo "rc=$?" >> "$TMP/credit.out"
ok "credit: not refused before the lock (the running load's 4 GiB credited)" "$(grep -c 'when=before' "$TMP/credit.out")" 0
ok "credit: refused after the grant (no credit there)" "$(grep -c '^RESULT: NOT-RUN precondition=hostload_space .*credit=0G .*when=after' "$TMP/credit.out")" 1
ok "credit: the running load's file untouched" "$([ -e "$CRED" ] && echo 1 || echo 0)" 1
kill "$cholder" "$cowner" 2>/dev/null
wait 2>/dev/null          # the two sleeps just ended, and the lock holder (it ended before the grant above)
rm -f -- "$CRED"

for c in queue_skip queue_control; do
    echo "=== $c"
    ev=$TMP/ev_$c; mkdir -p "$ev"
    q=$TMP/$c.queue
    {
        echo "# selftest $c: lapq_ctx1's shaped line (refused for space), a plain lap, the shaped line again"
        echo "2073 LOAD=1 HOSTLOAD_SHAPE=$SHAPE MXFS_PREFLIGHT_MIN_FREE_GB=$BIG HOSTLOAD_OUT_DIR=$TMP tests/with_host_load.sh sq1 sleep 1"
        echo "30 /bin/sleep 1"
        echo "2073 LOAD=1 HOSTLOAD_SHAPE=$SHAPE MXFS_PREFLIGHT_MIN_FREE_GB=$BIG HOSTLOAD_OUT_DIR=$TMP tests/with_host_load.sh sq3 sleep 1"
        echo "60 LOAD=0 HOSTLOAD_SHAPE=$SHAPE HOSTLOAD_OUT_DIR=$TMP tests/with_host_load.sh sq4 sleep 1"
    } > "$q"
    ctl=""; [ "$c" = queue_control ] && ctl="LAPQ_SKIP_FAILED_PRECOND=0"
    env $ctl LAPQ_EVIDENCE_DIR="$ev" HOSTLOAD_LOCK_BASE="$TMP/lock_$c" timeout 120 tests/lap_queue.sh "hs$c" "$q" < /dev/null > "$TMP/$c.qout" 2>&1
    log=$ev/lapq_hs$c.log
    rc_of() { grep -ao "QUEUE lap=$1 rc=[0-9]*" "$log" | cut -d= -f3; }
    ok "$c: lap 1 rc 2 (refused for space)" "$(rc_of 1)" 2
    ok "$c: lap 1 graded NOT-RUN" "$(grep -c 'QUEUE lap=1 .*RESULT: NOT-RUN precondition=hostload_space' "$log")" 1
    ok "$c: lap 2 ran rc 0" "$(rc_of 2)" 0
    if [ "$c" = queue_skip ]; then
        ok "queue_skip: lap 3 rc 75 (not run)" "$(rc_of 3)" 75
        ok "queue_skip: lap 3 recorded skipped" "$(grep -c 'RESULT: NOT-RUN precondition=hostload_space skipped: lap 1' "$ev/lapq_hs${c}_3.console")" 1
        ok "queue_skip: lap 3 never started the script" "$(grep -c 'HOSTLOAD label=sq3' "$ev/lapq_hs${c}_3.console")" 0
    else
        ok "queue_control: lap 3 ran and refused by itself (rc 2)" "$(rc_of 3)" 2
    fi
    ok "$c: lap 4 (LOAD=0, same shape: skip_unless=LOAD=0) ran rc 0" "$(rc_of 4)" 0
done
echo "evidence: $TMP"
if [ "$fails" = 0 ]; then echo "RESULT: PASS hostload_space_selftest"; exit 0; fi
echo "RESULT: FAIL hostload_space_selftest fails=$fails"; exit 1
