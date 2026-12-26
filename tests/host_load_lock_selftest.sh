#!/bin/bash
# tests/host_load_lock_selftest.sh — prove tests/lib/host_load_lock.sh and tests/with_host_load.sh's lock and
# start-marker behaviour off the rig.  Uses its own lock files (a mktemp path, never the live /run/lock one), starts no
# fio and no iostat (with_host_load.sh HOSTLOAD_DRYRUN=1), touches no node.
#
# Exits 0 only if every one of these is observed (each prints PASS or FAIL with its numbers):
#   T1  two shared takers overlap
#   T2  a shared holder delays an exclusive taker until it lets go
#   T3  a shared taker arriving while that exclusive taker waits is granted only after the exclusive taker has run
#   T4  an exclusive holder delays a shared taker
#   T5  the wait written to the wait file (MXFS_LAP_WAIT_FILE) equals the delay within 2 s
#   T6  a taker past its bound exits with the 'RESULT: ABORT host_load_lock' text naming the holder and never runs
#       (once with a given bound, once with the bound derived from a holder past its own deadline)
#   T7  HOSTLOAD_LOCK=0 takes nothing: it runs at once beside an exclusive holder and leaves no record
#   T8  with_host_load.sh LOAD=1: the load starts only after the wrapped command touches HOSTLOAD_START_MARK; a command
#       that never touches it ends with 'load never started'; and a shared taker waits while the loaded run holds the
#       lock exclusive
#   T9  an exclusive need under an inherited shared hold is refused with 'RESULT: ABORT' and never runs (no upgrade)
#   T10 run.sh's start mark: hll_start_mark (tests/lib/host_load_lock.sh, the function run.sh calls once its preflight
#       and prep have passed, before its first row) under with_host_load.sh LOAD=1 touches the marker once, prints
#       'HOSTLOAD mark touched', and the load starts after it; a second call does nothing; with HOSTLOAD_START_MARK
#       unset it returns 1 and prints nothing
#   reader_turn (T11): an exclusive hold's end opens a turn (HOSTLOAD_TURN_DIV): a short shared lap arriving behind a
#       waiting loader runs in it, before the loader; the loader starts once no admissible shared lap is left; a long
#       shared lap still waits for the loader; with HOSTLOAD_TURN_DIV=0 the old order; and a chain waiter's bound adds
#       the waits its predecessor recorded (tests/lap_queue_chain.sh --pred-waits)
#   utility_lap_no_wait (T12): the marks ('# host_load_lock: none' in a script, HOSTLOAD_LAP=none on a line, the three
#       marked tools) and a real tests/lap_queue.sh run beside an exclusive holder: the marked laps start at once, the
#       unmarked one waits
#   loader_never_overlaps_measuring_lap (T13): three loaders and seven measuring laps arriving interleaved, turns on
#       and off mixed (a taker of the old file orders as turn_div 0 does): no loader's run overlaps any other run
#   reader_turn_real_ceilings (T14): shared takers carrying the holds lap_queue.sh really passes (600 s, 790 s, from
#       real QUEUE lines) arriving in an open turn while a loader waits are granted in the turn; the loader runs after
#       them on a bound extended from their recorded deadlines (its given bound alone would have ended first), granted,
#       its wait file's cap raised; with HOSTLOAD_TURN_DIV=0 they wait for the loader
#   loader_order (T16): two loaders and a shared lap admitted in a turn: with HOSTLOAD_LOADER_ORDER=0 (the control)
#       the loader that asked later runs first, or the earlier one aborts at its bound, in at least one of 5 rounds;
#       with the order on the earlier loader runs first in all 5, never aborted, the shared lap still in the turn
#   same_instant (T17): 40 pairs of shared takers, each pair on lock files of its own and both of it started by one file
#       appearing, so that neither reads the other's record before it derives its bound: every taker runs.  Two lap
#       queues launched together lost a prep_cluster lap to this (lapq_drfc 2026-12-24: 'not granted inside its bound
#       of 0 s').  `tests/host_load_lock_selftest.sh same_instant` runs this case alone (~10 s)
# Every taker runs under `timeout` derived from its own sleeps (its sleep + the longest wait its scenario allows +
# 5 s), so a deadlock in the library fails a check instead of hanging the test.
# BUDGET: T1-T10's sleeps sum to ~27 s (90 s bound as before); T11 two rounds of ~12 s, T14 two rounds of ~11 s, T12
# ~8 s with lap_queue.sh's per-lap host census, T13 ~10 s, T15 ~9 s, T16 ten rounds of ~7 s, each taker under its own
# timeout (at most 40 s): measured 101 s for the whole test before T16 (2026-11-20); bounded by the sum of the
# scenarios' longest timeouts, 332 s + T16's 10 x 30 s = 632 s.
set -u
cd "$(dirname "$0")/.." || exit 2
# HLL_LWB: the wait-bound library (default the tree's; a staged copy, like HLL_LIB below)
. "${HLL_LWB:-tests/lib/lap_wait_bound.sh}"
TMP=$(mktemp -d "${TMPDIR:-/tmp}/hll_selftest.XXXXXX") || exit 2
export HOSTLOAD_LOCK_BASE=$TMP/lock
unset HOSTLOAD_LOCK HOSTLOAD_LOCK_HELD HOSTLOAD_LOCK_MAX_WAIT_S MXFS_LAP_WAIT_FILE MXFS_LAPQ_LABEL MXFS_LAPQ_LAP
EVT=$TMP/events
: > "$EVT"
fails=0
# HLL_LIB: the library under test (default the tree's; a staged copy can be proved before it replaces the live file)
L=${HLL_LIB:-tests/lib/host_load_lock.sh}

ok()  { echo "PASS $*"; }
bad() { echo "FAIL $*"; fails=$((fails + 1)); }
now() { date +%s.%N; }
ev()  { awk -v n="$1" -v k="$2" '$1 == n && $2 == k {print $3; exit}' "$EVT"; }   # <name> <start|end>
ge()  { awk -v a="$1" -v b="$2" 'BEGIN {exit !(a != "" && b != "" && a + 0 >= b + 0 - 0.05)}'; }  # a >= b (50 ms slack)
lt()  { awk -v a="$1" -v b="$2" 'BEGIN {exit !(a != "" && b != "" && a + 0 < b + 0)}'; }
# taker <name> <mode> <sleep s> <timeout s> [env...]: background; its output in $TMP/<name>.out, rc in $TMP/<name>.rc
taker() {
    local name=$1 mode=$2 s=$3 to=$4
    shift 4
    ( env HOSTLOAD_LOCK_HOLD_S=$(( ${s%.*} + 2 )) "$@" timeout "$to" "$L" with "$mode" "$name" \
          bash -c "echo \"$name start \$(date +%s.%N)\" >> $EVT; sleep $s; echo \"$name end \$(date +%s.%N)\" >> $EVT" \
          > "$TMP/$name.out" 2>&1; echo $? > "$TMP/$name.rc" ) &
}

# --- T17 same_instant: pairs of shared takers released together, 10 pairs at a time -----------------------------------
same_instant() {
    local b i k n=0 lost=0 w
    for b in 0 1 2 3; do
        rm -f "$TMP/go$b"
        for i in 1 2 3 4 5 6 7 8 9 10; do for k in a b; do
            ( until [ -e "$TMP/go$b" ]; do sleep 0.01; done
              HOSTLOAD_LOCK_BASE=$TMP/pair$b.$i HOSTLOAD_LOCK_HOLD_S=2 timeout 20 "$L" with shared "p$b.$i$k" true \
                  > "$TMP/p$b.$i$k.out" 2>&1; echo $? > "$TMP/p$b.$i$k.rc" ) &
        done; done
        sleep 0.5; : > "$TMP/go$b"; wait
    done
    for w in "$TMP"/p[0-3].*.rc; do n=$((n + 1)); [ "$(cat "$w")" = 0 ] || { lost=$((lost + 1)); first=${first:-$(grep -ah RESULT "${w%.rc}.out" | cut -c1-150)}; }; done
    if [ "$n" = 80 ] && [ "$lost" = 0 ]; then ok "same_instant: 40 pairs of shared takers started together, all $n granted"
    else bad "same_instant: $lost of $n takers not granted; first: ${first:-none}"; fi
}
if [ "${1:-}" = same_instant ]; then
    same_instant
    rm -rf -- "$TMP"
    [ "$fails" = 0 ] && { echo "RESULT: PASS host_load_lock same_instant"; exit 0; }
    echo "RESULT: FAIL host_load_lock same_instant"; exit 1
fi

# --- T1 T2 T3: S1 shared 3 s; S2 shared 1 s at +0.5; X exclusive 2 s at +1.0; S3 shared 0.5 s at +1.5 ---------------
taker S1 shared 3 9
sleep 0.5; taker S2 shared 1 9
sleep 0.5; taker X exclusive 2 12
sleep 0.5; taker S3 shared 0.5 15
wait
for t in S1 S2 X S3; do [ "$(cat "$TMP/$t.rc")" = 0 ] || bad "taker $t rc=$(cat "$TMP/$t.rc"): $(tr '\n' ' ' < "$TMP/$t.out")"; done
if lt "$(ev S2 start)" "$(ev S1 end)"; then ok "T1 two shared takers overlap (S2 start $(ev S2 start) < S1 end $(ev S1 end))"
else bad "T1 shared takers did not overlap (S2 start $(ev S2 start), S1 end $(ev S1 end))"; fi
if ge "$(ev X start)" "$(ev S1 end)" && ge "$(ev X start)" "$(ev S2 end)"; then ok "T2 exclusive waited for the shared holders (X start $(ev X start) >= S1 end $(ev S1 end), S2 end $(ev S2 end))"
else bad "T2 exclusive ran beside a shared holder (X start $(ev X start), S1 end $(ev S1 end), S2 end $(ev S2 end))"; fi
if ge "$(ev S3 start)" "$(ev X end)"; then ok "T3 a shared taker arriving behind a waiting exclusive ran after it (S3 start $(ev S3 start) >= X end $(ev X end))"
else bad "T3 a shared taker went ahead of the waiting exclusive (S3 start $(ev S3 start), X end $(ev X end))"; fi

# --- T4 T5: X2 exclusive 3 s; S4 shared at +0.5 with a wait file --------------------------------------------------
taker X2 exclusive 3 9
sleep 0.5
t_launch=$(now)
taker S4 shared 0.2 10 MXFS_LAP_WAIT_FILE=$TMP/S4.waits
wait
if ge "$(ev S4 start)" "$(ev X2 end)"; then ok "T4 an exclusive holder delayed a shared taker (S4 start $(ev S4 start) >= X2 end $(ev X2 end))"
else bad "T4 shared ran beside an exclusive holder (S4 start $(ev S4 start), X2 end $(ev X2 end))"; fi
delay=$(awk -v a="$t_launch" -v b="$(ev S4 start)" 'BEGIN {printf "%.1f", b - a}')
rec=$(lap_wait_total "$TMP/S4.waits")
if awk -v d="$delay" -v r="$rec" 'BEGIN {x = d - r; if (x < 0) x = -x; exit !(x <= 2 && d >= 1.5)}'; then
    ok "T5 the wait file recorded ${rec} s for a delay of ${delay} s ($(tr '\n' '|' < "$TMP/S4.waits"))"
else bad "T5 the wait file recorded ${rec} s for a delay of ${delay} s ($(tr '\n' '|' < "$TMP/S4.waits" 2>/dev/null))"; fi

# --- T6: X3 exclusive 6 s whose own hold is 1 s (past its deadline almost at once); S5 with a given bound of 2 s;
#         S6 with no bound given (derived from X3's record) -----------------------------------------------------------
( env HOSTLOAD_LOCK_HOLD_S=1 timeout 11 "$L" with exclusive X3 bash -c "echo \"X3 start \$(date +%s.%N)\" >> $EVT; sleep 6; echo \"X3 end \$(date +%s.%N)\" >> $EVT" > "$TMP/X3.out" 2>&1; echo $? > "$TMP/X3.rc" ) &
sleep 0.5
taker S5 shared 0.2 8 HOSTLOAD_LOCK_MAX_WAIT_S=2
taker S6 shared 0.2 8
wait
for t in S5 S6; do
    if [ "$(cat "$TMP/$t.rc")" = 75 ] && grep -q '^RESULT: ABORT host_load_lock: shared for \['"$t"'\] not granted' "$TMP/$t.out" &&
       grep -q 'who=X3' "$TMP/$t.out" && [ -z "$(ev "$t" start)" ]; then
        ok "T6 $t past its bound: rc=75, '$(grep -o 'RESULT: ABORT host_load_lock: [^;]*' "$TMP/$t.out")', names X3, never ran"
    else bad "T6 $t rc=$(cat "$TMP/$t.rc") ran=$(ev "$t" start) out: $(tr '\n' ' ' < "$TMP/$t.out")"; fi
done

# --- T7: X4 exclusive 3 s; an unlocked taker (HOSTLOAD_LOCK=0) at +0.5 ----------------------------------------------
taker X4 exclusive 3 9
sleep 0.5
taker U1 shared 0.2 6 HOSTLOAD_LOCK=0
sleep 1
nrec=$(ls "$HOSTLOAD_LOCK_BASE.d/holders" "$HOSTLOAD_LOCK_BASE.d/waiting" 2>/dev/null | grep -c '^[0-9]')
wait
if lt "$(ev U1 start)" "$(ev X4 end)" && grep -q '^HOSTLOAD-LOCK off (HOSTLOAD_LOCK=0)' "$TMP/U1.out" && [ "$nrec" = 1 ]; then
    ok "T7 HOSTLOAD_LOCK=0 took nothing: ran at $(ev U1 start) beside X4 (end $(ev X4 end)), records while both ran: $nrec (X4's)"
else bad "T7 U1 start $(ev U1 start) X4 end $(ev X4 end) records=$nrec out: $(tr '\n' ' ' < "$TMP/U1.out")"; fi

# --- T8: with_host_load.sh LOAD=1 DRYRUN: the marker touched after 2 s; a shared taker at +1 waits; and a run that
#         never touches the marker ------------------------------------------------------------------------------------
( env LOAD=1 HOSTLOAD_DRYRUN=1 HOSTLOAD_OUT_DIR=$TMP HOSTLOAD_LOCK_HOLD_S=7 timeout 15 tests/with_host_load.sh se1 \
      bash -c "echo \"W1 start \$(date +%s.%N)\" >> $EVT; sleep 2; echo \"W1 touch \$(date +%s.%N)\" >> $EVT; : > \"\$HOSTLOAD_START_MARK\"; sleep 2; echo \"W1 end \$(date +%s.%N)\" >> $EVT" \
      > "$TMP/W1.out" 2>&1; echo $? > "$TMP/W1.rc" ) &
sleep 1
taker S7 shared 0.2 12
wait
lstart=$(grep -o 'load started .* epoch=[0-9.]*' "$TMP/W1.out" | sed 's/.*epoch=//')
if [ "$(cat "$TMP/W1.rc")" = 0 ] && grep -q '^HOSTLOAD-LOCK exclusive granted' "$TMP/W1.out" && ge "$lstart" "$(ev W1 touch)" &&
   grep -q 'DRYRUN' "$TMP/W1.out" && ! grep -q 'load never started' "$TMP/W1.out"; then
    ok "T8a the load started at $lstart, after the marker was touched at $(ev W1 touch), under an exclusive hold"
else bad "T8a rc=$(cat "$TMP/W1.rc") load start=$lstart touch=$(ev W1 touch) out: $(tr '\n' ' ' < "$TMP/W1.out")"; fi
if ge "$(ev S7 start)" "$(ev W1 end)"; then ok "T8b a shared taker waited for the loaded run (S7 start $(ev S7 start) >= W1 end $(ev W1 end))"
else bad "T8b a shared taker ran beside the loaded run (S7 start $(ev S7 start), W1 end $(ev W1 end))"; fi
env LOAD=1 HOSTLOAD_DRYRUN=1 HOSTLOAD_OUT_DIR=$TMP HOSTLOAD_LOCK_HOLD_S=4 timeout 10 tests/with_host_load.sh se2 bash -c 'sleep 1' > "$TMP/W2.out" 2>&1
w2rc=$?
if [ "$w2rc" = 0 ] && grep -q 'load never started' "$TMP/W2.out" && ! grep -q 'load started' "$TMP/W2.out"; then
    ok "T8c a run that never touched the marker: '$(grep -o 'load never started[^(]*' "$TMP/W2.out")'"
else bad "T8c rc=$w2rc out: $(tr '\n' ' ' < "$TMP/W2.out")"; fi

# --- T9: an exclusive need under an inherited shared hold (a loader run inside an ordinary lap) is refused ---------
env HOSTLOAD_LOCK_HELD=shared timeout 5 "$L" with exclusive N1 bash -c "echo \"N1 start \$(date +%s.%N)\" >> $EVT" > "$TMP/N1.out" 2>&1
n1rc=$?
if [ "$n1rc" = 75 ] && grep -q 'RESULT: ABORT host_load_lock: \[N1\] needs the lock exclusive but runs under a shared hold' "$TMP/N1.out" && [ -z "$(ev N1 start)" ]; then
    ok "T9 an exclusive need under a shared hold was refused (rc=75) and never ran"
else bad "T9 rc=$n1rc ran=$(ev N1 start) out: $(tr '\n' ' ' < "$TMP/N1.out")"; fi

# --- T10: run.sh's start mark.  The wrapped command sources the library and calls hll_start_mark exactly as run.sh
#          does before its first row (twice, as a second run.sh inside one wrapped command would); then the same call
#          with HOSTLOAD_START_MARK unset ------------------------------------------------------------------------------
env LOAD=1 HOSTLOAD_DRYRUN=1 HOSTLOAD_OUT_DIR=$TMP HOSTLOAD_LOCK_HOLD_S=6 timeout 15 tests/with_host_load.sh se3 \
    bash -c ". tests/lib/host_load_lock.sh; sleep 1; echo \"R1 touch \$(date +%s.%N)\" >> $EVT; hll_start_mark 'run.sh selftest'; echo \"R1 rc1=\$?\"; hll_start_mark 'run.sh selftest again'; echo \"R1 rc2=\$?\"; sleep 2" \
    > "$TMP/R1.out" 2>&1
r1rc=$?
env -u HOSTLOAD_START_MARK bash -c '. tests/lib/host_load_lock.sh; hll_start_mark "run.sh unwrapped"; echo "R2 rc=$?"' > "$TMP/R2.out" 2>&1
r1start=$(grep -o 'load started .* epoch=[0-9.]*' "$TMP/R1.out" | sed 's/.*epoch=//')
if [ "$r1rc" = 0 ] && [ "$(grep -c '^HOSTLOAD mark touched ' "$TMP/R1.out")" = 1 ] && grep -q '^R1 rc1=0$' "$TMP/R1.out" &&
   grep -q '^R1 rc2=1$' "$TMP/R1.out" && ge "$r1start" "$(ev R1 touch)" && ! grep -q 'load never started' "$TMP/R1.out" &&
   grep -q '^R2 rc=1$' "$TMP/R2.out" && ! grep -q 'mark touched' "$TMP/R2.out"; then
    ok "T10 run.sh's start mark: '$(grep -o '^HOSTLOAD mark touched .*' "$TMP/R1.out")' once (second call rc=1), load started at $r1start after the touch at $(ev R1 touch); unwrapped: rc=1, nothing printed"
else bad "T10 rc=$r1rc load start=$r1start touch=$(ev R1 touch) out: $(tr '\n' ' ' < "$TMP/R1.out") | unwrapped: $(tr '\n' ' ' < "$TMP/R2.out")"; fi

# --- T11 reader_turn: X5 exclusive 6 s opens a 2 s turn (HOSTLOAD_TURN_DIV=3, ~+6 to ~+8); L1 a loader waiting from
#          +1; at +2 S8 (a short lap, hold 1 s) and S9 (a lap whose hold, 30 s, is far longer than the turn, running
#          4 s) arrive; at +9, after the turn has closed while L1 still waits behind S9, S10 (hold 30 s) arrives.  With
#          turns S8 and S9 both run in the turn, before L1, whatever their holds; L1 starts once S9 has ended (its bound
#          extended from S9's deadline); S10, arriving outside a turn behind a waiting loader, waits for L1.  The control
#          (HOSTLOAD_TURN_DIV=0) runs the same arrivals: S8 and S9 wait for L1, the old one-lap-per-cycle order.  Then
#          the chain waiter's bound: tests/lap_queue_chain.sh --pred-waits must add the waits its predecessor recorded
#          (lapq_sen2's waiter was refused behind a predecessor delayed by a loader) ------------------------------------
turn_round() {  # <suffix> <div>
    local s=$1 d=$2
    rm -f "$HOSTLOAD_LOCK_BASE.turn"
    taker X5$s exclusive 6 40 HOSTLOAD_TURN_DIV=$d
    sleep 1; taker L1$s exclusive 2 40 HOSTLOAD_TURN_DIV=$d HOSTLOAD_LOCK_HOLD_S=4
    sleep 1; taker S8$s shared 0.3 40 HOSTLOAD_TURN_DIV=$d HOSTLOAD_LOCK_HOLD_S=1
    taker S9$s shared 4 40 HOSTLOAD_TURN_DIV=$d HOSTLOAD_LOCK_HOLD_S=30
    sleep 7; taker S10$s shared 0.3 40 HOSTLOAD_TURN_DIV=$d HOSTLOAD_LOCK_HOLD_S=30
    wait
}
turn_round t 3
turn_round c 0
for t in X5t L1t S8t S9t S10t X5c L1c S8c S9c S10c; do [ "$(cat "$TMP/$t.rc")" = 0 ] || bad "T11 taker $t rc=$(cat "$TMP/$t.rc"): $(tr '\n' ' ' < "$TMP/$t.out")"; done
PRED=$TMP/lapq_hllpred.log
{ echo "QUEUE START label=hllpred laps=3 $(date -u +%FT%TZ)"
  echo "QUEUE lap=1 starting bound=60s ceiling=420s"
  echo "QUEUE lap=1 rc=0 wall=700s waited=640s RESULT: PROBE"
  echo "QUEUE lap=2 starting bound=60s ceiling=420s"; } > "$PRED"
echo "begin 1 $(awk -v t="$(now)" 'BEGIN { printf "%.1f", t - 20 }') 999 host_load_lock_shared" > "$TMP/lapq_hllpred_2.waits"
predw=$(tests/lap_queue_chain.sh --pred-waits "$PRED" 2>&1 | tail -1)
if ge "$(ev S8t start)" "$(ev X5t end)" && lt "$(ev S8t start)" "$(ev L1t start)" && lt "$(ev S9t start)" "$(ev L1t start)" &&
   ge "$(ev L1t start)" "$(ev S9t end)" && ge "$(ev S10t start)" "$(ev L1t end)" &&
   ge "$(ev S8c start)" "$(ev L1c end)" && ge "$(ev S9c start)" "$(ev L1c end)" &&
   grep -q 'turn opened: 2 s' "$TMP/X5t.out" && grep -q 'granted to \[L1t\]' "$TMP/L1t.out" &&
   awk -v p="$predw" 'BEGIN { exit !(p + 0 >= 658 && p + 0 <= 663) }'; then
    ok "reader_turn after X5t's 6 s hold a 2 s turn ($(grep -o 'turn opened: [^(]*' "$TMP/X5t.out")) let S8t ($(ev S8t start)) and the 30 s-hold S9t ($(ev S9t start)) run before the waiting loader L1t ($(ev L1t start), after S9t's end $(ev S9t end)); S10t, arriving after the turn behind the waiting loader, ran after it ($(ev S10t start) >= $(ev L1t end)); control (turn_div 0): S8c and S9c waited for L1c ($(ev S8c start), $(ev S9c start) >= $(ev L1c end)); L1t granted inside its bound ($(grep -o 'after [0-9.]* s (bound [0-9]* s[^)]*' "$TMP/L1t.out")); chain waiter adds its predecessor's waits: ${predw} s (640 done + ~20 in flight)"
else bad "reader_turn: X5t end $(ev X5t end) S8t $(ev S8t start)-$(ev S8t end) S9t $(ev S9t start)-$(ev S9t end) L1t $(ev L1t start)-$(ev L1t end) S10t $(ev S10t start) | control S8c $(ev S8c start) S9c $(ev S9c start) L1c end $(ev L1c end) | pred-waits=[$predw] | L1t: $(tr '\n' ' ' < "$TMP/L1t.out" | cut -c1-300) | X5t: $(tr '\n' ' ' < "$TMP/X5t.out" | cut -c1-300)"; fi

# --- T14 reader_turn_real_ceilings: the holds tests/lap_queue.sh really passes (HOSTLOAD_LOCK_HOLD_S = the lap's
#          ceiling less its wait_cap): a build lap, lapq_ggs1 lap 1 'bound=300s ceiling=1471s wait_cap=871s' -> 600 s,
#          and a 490 s-bound churn lap, lapq_ggs2 lap 3 'bound=490s ceiling=2834s wait_cap=2044s' -> 790 s.  XR exclusive
#          6 s opens a 2 s turn (~+6 to ~+8); LR, a loader waiting from +0.5 with the bound a lap_queue.sh lap hands it
#          (HOSTLOAD_LOCK_MAX_WAIT_S, here 8 s, ending at ~+8.5) and a wait file; RB (hold 600 s) arrives at +2, waits
#          for XR, and runs 3 s from the turn's start (so LR keeps giving way); RL (hold 790 s) arrives at +7.2, late in
#          the turn, and runs 3 s -- past LR's given bound.  With turns: RB and RL are granted inside the turn (start
#          within 2 s of XR's end), LR runs after RL, its bound EXTENDED from the holders' recorded deadlines ('bound
#          extended' printed, the wait file's cap raised: lap_wait_ext > 0), granted, never ABORTed.  Control
#          (HOSTLOAD_TURN_DIV=0): RB and RL wait for LR. ---------------------------------------------------------------
ceil_round() {  # <suffix> <div>
    local s=$1 d=$2
    rm -f "$HOSTLOAD_LOCK_BASE.turn"
    taker XR$s exclusive 6 40 HOSTLOAD_TURN_DIV=$d
    sleep 0.5; taker LR$s exclusive 0.5 40 HOSTLOAD_TURN_DIV=$d HOSTLOAD_LOCK_HOLD_S=4 HOSTLOAD_LOCK_MAX_WAIT_S=8 MXFS_LAP_WAIT_FILE=$TMP/LR$s.waits
    sleep 1.5; taker RB$s shared 3 40 HOSTLOAD_TURN_DIV=$d HOSTLOAD_LOCK_HOLD_S=600
    sleep 5.2; taker RL$s shared 3 40 HOSTLOAD_TURN_DIV=$d HOSTLOAD_LOCK_HOLD_S=790
    wait
}
ceil_round t 3
ceil_round c 0
for t in XRt LRt RBt RLt XRc LRc RBc RLc; do [ "$(cat "$TMP/$t.rc")" = 0 ] || bad "T14 taker $t rc=$(cat "$TMP/$t.rc"): $(tr '\n' ' ' < "$TMP/$t.out")"; done
lrext=$(lap_wait_ext "$TMP/LRt.waits" 2>/dev/null)
tend=$(awk -v e="$(ev XRt end)" 'BEGIN { printf "%.3f\n", e + 2.05 }')   # the turn's end, %.3f: the default %.6g loses an epoch
if lt "$(ev RBt start)" "$tend" && lt "$(ev RLt start)" "$tend" &&
   ge "$(ev RBt start)" "$(ev XRt end)" && lt "$(ev RLt start)" "$(ev LRt start)" && ge "$(ev LRt start)" "$(ev RLt end)" &&
   [ "$(cat "$TMP/LRt.rc")" = 0 ] && grep -q 'bound extended to' "$TMP/LRt.out" && [ "${lrext:-0}" -gt 0 ] &&
   ge "$(ev RBc start)" "$(ev LRc end)" && ge "$(ev RLc start)" "$(ev LRc end)"; then
    ok "reader_turn_real_ceilings: holds 600 s and 790 s (real lap ceilings) granted inside the 2 s turn after XRt (end $(ev XRt end)): RBt at $(ev RBt start), RLt at $(ev RLt start); LRt (given bound 8 s) ran after RLt ($(ev LRt start) >= $(ev RLt end)) on '$(grep -o 'bound extended to [0-9]* s from [0-9]* s' "$TMP/LRt.out")', wait-file cap raised ${lrext} s, granted ($(grep -o 'after [0-9.]* s (bound [0-9]* s' "$TMP/LRt.out")); control: RBc $(ev RBc start) and RLc $(ev RLc start) waited for LRc (end $(ev LRc end))"
else bad "reader_turn_real_ceilings: XRt end $(ev XRt end) RBt $(ev RBt start) RLt $(ev RLt start)-$(ev RLt end) LRt $(ev LRt start) rc=$(cat "$TMP/LRt.rc") ext=[$lrext] | control RBc $(ev RBc start) RLc $(ev RLc start) LRc end $(ev LRc end) | LRt: $(tr '\n' ' ' < "$TMP/LRt.out" | cut -c1-400) | waits: $(tr '\n' '|' < "$TMP/LRt.waits" 2>/dev/null)"; fi

# --- T16 loader_order: two loaders behind an exclusive holder, with a shared lap admitted in the turn the holder's end
#          opens, so both loaders give way in the turn and then contend for the gate.  Per round: XO exclusive 3 s (a
#          1 s turn after it, turn_div 3); LA, a loader asking at +0.3, runs 1 s, with a given bound of 6 s (enough
#          only if it goes first: XO's 2.7 s + the turn + SO's run + its own); SO shared at +0.6, admitted in the
#          turn, runs 1.5 s (past the turn's end); LB, a loader asking at +0.9, runs 2.5 s.  CONTROL
#          (HOSTLOAD_LOADER_ORDER=0, the old library): when the turn closes LA and LB race for the gate, so in some of
#          the rounds LB, which asked later, runs first and LA waits past its bound.  FIX (=1): LA runs before LB in
#          every round, never aborted, and SO still runs in the turn ahead of both (the shared-lane turns kept).
#          Rounds derived: 5 a side; each round ~7 s (XO 3 + turn/SO 1.5 + LA 1 + LB 2.5), each taker under a 30 s
#          timeout.  Wall ~70 s. ---------------------------------------------------------------------------------------
order_round() {  # <suffix> <order>
    local s=$1 o=$2
    rm -f "$HOSTLOAD_LOCK_BASE.turn"
    taker XO$s exclusive 3 30 HOSTLOAD_TURN_DIV=3 HOSTLOAD_LOADER_ORDER=$o
    sleep 0.3; taker LA$s exclusive 1 30 HOSTLOAD_TURN_DIV=3 HOSTLOAD_LOADER_ORDER=$o HOSTLOAD_LOCK_HOLD_S=3 HOSTLOAD_LOCK_MAX_WAIT_S=6
    sleep 0.3; taker SO$s shared 1.5 30 HOSTLOAD_TURN_DIV=3 HOSTLOAD_LOADER_ORDER=$o HOSTLOAD_LOCK_HOLD_S=4
    sleep 0.3; taker LB$s exclusive 2.5 30 HOSTLOAD_TURN_DIV=3 HOSTLOAD_LOADER_ORDER=$o HOSTLOAD_LOCK_HOLD_S=5
    wait
}
c_over=0; c_abort=0; f_over=0; f_abort=0; f_soturn=0; f_ran=0; o_detail=""
for r in 1 2 3 4 5; do
    order_round "c$r" 0
    if [ "$(cat "$TMP/LAc$r.rc")" != 0 ]; then c_abort=$((c_abort + 1)); c_over=$((c_over + 1))
    elif lt "$(ev "LBc$r" start)" "$(ev "LAc$r" start)"; then c_over=$((c_over + 1)); fi
    order_round "f$r" 1
    if [ "$(cat "$TMP/LAf$r.rc")" != 0 ]; then f_abort=$((f_abort + 1))
    else f_ran=$((f_ran + 1)); lt "$(ev "LBf$r" start)" "$(ev "LAf$r" start)" && f_over=$((f_over + 1)); fi
    lt "$(ev "SOf$r" start)" "$(ev "LAf$r" start)" && ge "$(ev "SOf$r" start)" "$(ev "XOf$r" end)" && f_soturn=$((f_soturn + 1))
    o_detail="$o_detail c$r:LA=$(cat "$TMP/LAc$r.rc")@$(ev "LAc$r" start),LB@$(ev "LBc$r" start) f$r:LA=$(cat "$TMP/LAf$r.rc")@$(ev "LAf$r" start),LB@$(ev "LBf$r" start),SO@$(ev "SOf$r" start);"
done
if [ "$c_over" -ge 1 ] && [ "$f_over" = 0 ] && [ "$f_abort" = 0 ] && [ "$f_ran" = 5 ] && [ "$f_soturn" = 5 ]; then
    ok "loader_order: control (HOSTLOAD_LOADER_ORDER=0): the later loader ran first or the earlier one aborted at its bound in $c_over of 5 rounds ($c_abort aborts); fix: the earlier loader ran first in 5 of 5, no abort, the shared lap ran in the turn ahead of both in $f_soturn of 5"
else bad "loader_order: control overtaken=$c_over aborts=$c_abort (must be >= 1: else the control did not reproduce) | fix overtaken=$f_over aborts=$f_abort ran=$f_ran shared-in-turn=$f_soturn |$o_detail"; fi

# --- T12 utility_lap_no_wait: the marks (hll_lap_mode) and a real tests/lap_queue.sh run beside an exclusive holder:
#          a lap whose script is marked '# host_load_lock: none' starts at once, a line setting HOSTLOAD_LAP=none too,
#          and an unmarked lap waits for the holder ---------------------------------------------------------------------
UN=$TMP/hll_utility_none.sh; UU=$TMP/hll_utility_unmarked.sh
printf '#!/bin/bash\n# host_load_lock: none\necho "$1 start $(date +%%s.%%N)" >> %s\nsleep 0.2\necho "$1 end $(date +%%s.%%N)" >> %s\necho "RESULT: PASS utility $1"\n' "$EVT" "$EVT" > "$UN"
printf '#!/bin/bash\necho "$1 start $(date +%%s.%%N)" >> %s\nsleep 0.2\necho "$1 end $(date +%%s.%%N)" >> %s\necho "RESULT: PASS utility $1"\n' "$EVT" "$EVT" > "$UU"
chmod +x "$UN" "$UU"
m_none=$(bash "$L" lapmode "$UN" A1); m_line=$(bash "$L" lapmode HOSTLOAD_LAP=none "$UU" A2); m_shared=$(bash "$L" lapmode "$UU" A3)
m_self=$(bash "$L" lapmode tests/lib/preflight_wait.sh 300 tests/with_host_load.sh x); m_kmsg=$(bash "$L" lapmode tests/node_kmsg_wait.sh a b)
m_ko=$(bash "$L" lapmode tools/ko_param_default.py x y); m_keep=$(bash "$L" lapmode tests/node_kmsg_keep.sh a b)
QL=hllst$$
printf '20 %s U2\n20 HOSTLOAD_LAP=none %s U3\n20 %s U4\n' "$UN" "$UU" "$UU" > "$TMP/q"
taker X6 exclusive 5 30
sleep 0.5
env HLL_SELFTEST_LIB="$L" LAPQ_WAIT_BOUND=1 timeout 40 tests/lap_queue.sh "$QL" "$TMP/q" > "$TMP/lq.out" 2>&1
wait
qlog=/mxfs/evidence/lapq_$QL.log
if [ "$m_none" = none ] && [ "$m_line" = none ] && [ "$m_shared" = shared ] && [ "$m_self" = self ] && [ "$m_kmsg" = none ] &&
   [ "$m_ko" = none ] && [ "$m_keep" = none ] &&
   lt "$(ev U2 start)" "$(ev X6 end)" && lt "$(ev U3 start)" "$(ev X6 end)" && ge "$(ev U4 start)" "$(ev X6 end)" &&
   grep -q 'lap=1 starting .*host_load_lock=none' "$qlog" && grep -q 'lap=2 starting .*host_load_lock=none' "$qlog" &&
   grep -q 'lap=3 starting .*host_load_lock=shared' "$qlog"; then
    ok "utility_lap_no_wait: marks none/none/shared/self (script mark, HOSTLOAD_LAP=none line, unmarked, loader) and node_kmsg_wait=$m_kmsg node_kmsg_keep=$m_keep ko_param_default=$m_ko; beside X6's exclusive hold (end $(ev X6 end)) lap_queue.sh ran U2 at $(ev U2 start) and U3 at $(ev U3 start) at once, and the unmarked U4 waited to $(ev U4 start)"
else bad "utility_lap_no_wait: marks none=$m_none line=$m_line shared=$m_shared self=$m_self kmsg=$m_kmsg keep=$m_keep ko=$m_ko | U2 $(ev U2 start) U3 $(ev U3 start) U4 $(ev U4 start) X6 end $(ev X6 end) | $(grep -a 'starting' "$qlog" 2>/dev/null | cut -c1-120 | tr '\n' '|') | $(tail -3 "$TMP/lq.out" | tr '\n' ' ')"; fi
rm -f "/mxfs/evidence/lapq_$QL.log" "/mxfs/evidence/lapq_${QL}_1.console" "/mxfs/evidence/lapq_${QL}_2.console" \
      "/mxfs/evidence/lapq_${QL}_3.console" "/mxfs/evidence/lapq_${QL}_1.waits" "/mxfs/evidence/lapq_${QL}_2.waits" \
      "/mxfs/evidence/lapq_${QL}_3.waits"

# --- T13 loader_never_overlaps_measuring_lap: three loaders and seven measuring laps arriving interleaved, with turns
#          on (turn_div 3) for some and the old order (turn_div 0, as a taker of the old file runs) for others; no
#          loader's run may overlap any other taker's run ----------------------------------------------------------------
rm -f "$HOSTLOAD_LOCK_BASE.turn"
taker Ma shared 1.5 40 HOSTLOAD_TURN_DIV=3
sleep 0.3; taker Ea exclusive 1.5 40 HOSTLOAD_TURN_DIV=3
sleep 0.3; taker Mb shared 0.5 40 HOSTLOAD_TURN_DIV=0 HOSTLOAD_LOCK_HOLD_S=1
sleep 0.3; taker Mc shared 0.8 40 HOSTLOAD_TURN_DIV=3 HOSTLOAD_LOCK_HOLD_S=1
sleep 0.3; taker Eb exclusive 1.2 40 HOSTLOAD_TURN_DIV=0
sleep 0.3; taker Md shared 0.6 40 HOSTLOAD_TURN_DIV=3
sleep 0.3; taker Me shared 0.4 40 HOSTLOAD_TURN_DIV=3 HOSTLOAD_LOCK_HOLD_S=1
sleep 0.3; taker Ec exclusive 1.0 40 HOSTLOAD_TURN_DIV=3
sleep 0.3; taker Mf shared 0.7 40 HOSTLOAD_TURN_DIV=0
sleep 0.3; taker Mg shared 0.5 40 HOSTLOAD_TURN_DIV=3 HOSTLOAD_LOCK_HOLD_S=1
wait
ovl=""; allran=1
for e in Ea Eb Ec; do
    [ -n "$(ev $e start)" ] && [ -n "$(ev $e end)" ] || allran=0
    for o in Ma Mb Mc Md Me Mf Mg Ea Eb Ec; do
        [ "$o" = "$e" ] && continue
        [ -n "$(ev $o start)" ] && [ -n "$(ev $o end)" ] || { allran=0; continue; }
        # overlap: o starts before e ends and ends after e starts (50 ms slack for the event stamps)
        if awk -v os="$(ev $o start)" -v oe="$(ev $o end)" -v es="$(ev $e start)" -v ee="$(ev $e end)" 'BEGIN { exit !(os < ee - 0.05 && oe > es + 0.05) }'; then
            ovl="$ovl $e/$o"
        fi
    done
done
if [ "$allran" = 1 ] && [ -z "$ovl" ]; then
    ok "loader_never_overlaps_measuring_lap: 3 loaders and 7 measuring laps, turns on and off mixed, every one ran and no loader's run overlapped another taker's ($(for e in Ea Eb Ec; do printf '%s %s-%s; ' $e $(ev $e start) $(ev $e end); done))"
else bad "loader_never_overlaps_measuring_lap: allran=$allran overlaps:[$ovl] $(for t in Ma Mb Mc Md Me Mf Mg Ea Eb Ec; do printf '%s %s-%s rc=%s; ' $t "$(ev $t start)" "$(ev $t end)" "$(cat "$TMP/$t.rc" 2>/dev/null)"; done)"; fi

# --- T15 extendable_ceiling: lap_wait_watch with deduct=1, bound 2 s, ceiling 3 s, over a command that records a lock
#          wait (cap 2 s), raises that wait's cap to 8 s after 1 s (a loader's extension, the same pid and start), and
#          ends its wait and itself at ~5 s.  LAP_WAIT_EXTENDABLE=1 (a loader lap): the hard ceiling is 3 + 6 = 9 s,
#          the command ends rc 0.  LAP_WAIT_EXTENDABLE=0 (every other lap, and the control): timeout's own 3 s ends it
#          (rc 124). ------------------------------------------------------------------------------------------------------
xcmd='t=$(date +%s.%N); echo "begin $$ $t 2 host_load_lock_exclusive" >> "$MXFS_LAP_WAIT_FILE"; sleep 1; echo "begin $$ $t 8 host_load_lock_exclusive" >> "$MXFS_LAP_WAIT_FILE"; sleep 4; echo "end $$ $(date +%s.%N)" >> "$MXFS_LAP_WAIT_FILE"; exit 0'
LAP_WAIT_EXTENDABLE=1; t15a=$(date +%s); lap_wait_watch 1 0 2 3 "$TMP/x1.waits" bash -c "$xcmd"; x1rc=$?; x1w=$(( $(date +%s) - t15a ))
LAP_WAIT_EXTENDABLE=0; t15b=$(date +%s); lap_wait_watch 1 0 2 3 "$TMP/x0.waits" bash -c "$xcmd"; x0rc=$?; x0w=$(( $(date +%s) - t15b ))
unset LAP_WAIT_EXTENDABLE
if [ "$x1rc" = 0 ] && [ "$x1w" -ge 4 ] && [ "$(lap_wait_ext "$TMP/x1.waits")" = 6 ] && [ "$x0rc" = 124 ] && [ "$x0w" -le 4 ]; then
    ok "extendable_ceiling: a raised wait cap (+$(lap_wait_ext "$TMP/x1.waits") s) carried the run past its 3 s ceiling (rc=$x1rc after ${x1w} s); without LAP_WAIT_EXTENDABLE the same run ended at its ceiling (rc=$x0rc after ${x0w} s)"
else bad "extendable_ceiling: extendable rc=$x1rc wall=${x1w}s ext=$(lap_wait_ext "$TMP/x1.waits") waits=[$(tr '\n' '|' < "$TMP/x1.waits")] | control rc=$x0rc wall=${x0w}s"; fi

same_instant

left=$(ls "$HOSTLOAD_LOCK_BASE.d/holders" "$HOSTLOAD_LOCK_BASE.d/waiting" 2>/dev/null | grep -c '^[0-9]')
[ "$left" = 0 ] || bad "records left behind after every taker ended: $left"
if [ "$fails" = 0 ]; then
    echo "RESULT: PASS host_load_lock selftest (T1-T10) lock=$HOSTLOAD_LOCK_BASE"
    rm -rf -- "$TMP"
    exit 0
fi
echo "RESULT: FAIL host_load_lock selftest: $fails check(s) failed; evidence kept in $TMP"
exit 1
