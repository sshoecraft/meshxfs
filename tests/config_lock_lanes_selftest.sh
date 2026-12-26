#!/bin/bash
# tests/config_lock_lanes_selftest.sh — prove the configuration lock's lane rule off the rig (no VM, no node): a
# run whose only row is prep_cluster neither waits for nor blocks a board running at the same configuration, while
# two runs that write board rows still exclude each other and a refused run names its holder.
#
# It drives tests/lib/runlock.sh's runlock_config_run, the call run.sh's group path makes with its requested rows,
# against a mktemp lock directory (RUNLOCK_CONFIG_DIR), never the live /tmp locks, and checks run.sh calls it that
# way and skips its stale-marker heal when the lock was not taken.  Exits 0 only if all of these are observed:
#   L1  a prep_cluster-only run proceeds at once (under 1 s) while a board-type run holds the configuration, prints that
#       it did not take the lock, names the holder, and leaves RUNLOCK_CONFIG_HELD=0
#   L2  a second board-type run with no wait is refused at once (rc 1)
#   L3  that refusal names the holder (its pid and what)
#   L4  a board-type run with MXFS_CONFIG_LOCK_WAIT_S=2 waits 2 s and is then refused naming the holder (a bounded wait)
#   L5  once the holder exits, a board-type run takes the lock (rc 0, RUNLOCK_CONFIG_HELD=1)
#   L6  run.sh's group path calls runlock_config_run with the requested rows, and fail_stale_pending returns before
#       its finalize when RUNLOCK_CONFIG_HELD=0
# BUDGET: the holder sleeps 8 s; every check runs inside that window under its own timeout (the wait check 2 s + 3 s of
# slack); the whole test is bounded at 30 s.
set -u
cd "$(dirname "$0")/.." || exit 2
TMP=$(mktemp -d "${TMPDIR:-/tmp}/cfglock_selftest.XXXXXX") || exit 2
export RUNLOCK_CONFIG_DIR=$TMP
SLUG=selftest-cfg
fails=0
ok()  { echo "PASS $*"; }
bad() { echo "FAIL $*"; fails=$((fails + 1)); }

# the board-type holder: takes the configuration as a board run would, keeps it 8 s
( . tests/lib/runlock.sh; runlock_config_run "$SLUG" "board-holder run.sh 2/x --pool" chk_clean dir_reuse_coherency \
      > "$TMP/holder.out" 2>&1 || exit 1; echo "HELD=$RUNLOCK_CONFIG_HELD" >> "$TMP/holder.out"; sleep 8 ) &
hp=$!
for i in 1 2 3 4 5 6 7 8 9 10; do grep -q '^HELD=1' "$TMP/holder.out" 2>/dev/null && break; sleep 0.2; done
grep -q '^HELD=1' "$TMP/holder.out" || bad "the holder did not take the lock: $(cat "$TMP/holder.out")"

# L1
t0=$(date +%s.%N)
out=$(timeout 5 bash -c ". tests/lib/runlock.sh; runlock_config_run $SLUG 'lap prep' prep_cluster; echo rc=\$? HELD=\$RUNLOCK_CONFIG_HELD" 2>&1)
dt=$(awk -v a="$t0" -v b="$(date +%s.%N)" 'BEGIN {printf "%.2f", b - a}')
if grep -q 'rc=0 HELD=0' <<<"$out" && grep -q "lock not taken" <<<"$out" && grep -q 'board-holder' <<<"$out" &&
   awk -v d="$dt" 'BEGIN {exit !(d < 1)}'; then
    ok "L1 prep_cluster alone proceeded in ${dt} s beside the board-type holder, lock not taken, holder named"
else bad "L1 dt=${dt}s out: $(tr '\n' ' ' <<<"$out")"; fi

# L2, L3
out=$(timeout 5 bash -c ". tests/lib/runlock.sh; MXFS_CONFIG_LOCK_WAIT_S=0 runlock_config_run $SLUG 'board two' chk_clean; echo rc=\$?" 2>&1)
if grep -q 'rc=1' <<<"$out"; then ok "L2 a second board-type run was refused (rc 1)"; else bad "L2 out: $(tr '\n' ' ' <<<"$out")"; fi
if grep -q "held by another run: $hp .*board-holder" <<<"$out" || grep -q "held by another run: [0-9]* .*board-holder" <<<"$out"; then
    ok "L3 the refusal names the holder: $(grep -o 'held by another run: .*' <<<"$out" | cut -c1-120)"
else bad "L3 out: $(tr '\n' ' ' <<<"$out")"; fi

# L4
t0=$(date +%s.%N)
out=$(timeout 6 bash -c ". tests/lib/runlock.sh; MXFS_CONFIG_LOCK_WAIT_S=2 runlock_config_run $SLUG 'board three' soak; echo rc=\$?" 2>&1)
dt=$(awk -v a="$t0" -v b="$(date +%s.%N)" 'BEGIN {printf "%.2f", b - a}')
if grep -q 'rc=1' <<<"$out" && grep -q 'board-holder' <<<"$out" && awk -v d="$dt" 'BEGIN {exit !(d >= 1.8 && d < 4)}'; then
    ok "L4 a board-type run waiting 2 s was refused after ${dt} s naming the holder"
else bad "L4 dt=${dt}s out: $(tr '\n' ' ' <<<"$out")"; fi

# L5
wait "$hp"
out=$(timeout 5 bash -c ". tests/lib/runlock.sh; runlock_config_run $SLUG 'board four' chk_clean; echo rc=\$? HELD=\$RUNLOCK_CONFIG_HELD" 2>&1)
if grep -q 'rc=0 HELD=1' <<<"$out"; then ok "L5 after the holder exited, a board-type run took the lock"; else bad "L5 out: $(tr '\n' ' ' <<<"$out")"; fi

# L6 (static: the call and the heal guard are in run.sh as written)
if grep -q 'runlock_config_run "$CFG_SLUG" "$what" "${ONLY\[@\]}" || exit 3' run.sh &&
   awk '/^fail_stale_pending\(\) \{/ {f=1} f && /RUNLOCK_CONFIG_HELD:-1}" = 0/ {g=1} f && /finalize --at/ {print (g ? "guarded" : "unguarded"); exit}' run.sh | grep -q guarded; then
    ok "L6 run.sh's group path calls runlock_config_run with its rows, and its heal returns before finalizing when the lock was not taken"
else bad "L6 run.sh does not call runlock_config_run as expected or the heal is unguarded"; fi

if [ "$fails" = 0 ]; then
    echo "RESULT: PASS config_lock_lanes selftest (L1-L6)"
    rm -rf -- "$TMP"
    exit 0
fi
echo "RESULT: FAIL config_lock_lanes selftest: $fails check(s) failed; evidence in $TMP"
exit 1
