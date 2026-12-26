#!/bin/bash
# tests/lap_queue_chain_validate_check.sh — check that tests/lap_queue_chain.sh
# finds a queue line's script the way tests/lap_queue.sh does
# (D-LAP-QUEUE-CHAIN-VALIDATOR-NAMES-A-LATER-WORD-AS-THE-SCRIPT).
#
# Every case runs the chain with an after-log that does not exist and a bound of
# 0 s: the chain validates the queue file first, prints what it found, and then
# refuses at once on the bound (it never reaches the exec of tests/lap_queue.sh,
# so nothing is started on the rig).  Cases:
#   1  lapq_lhp1.queue (each line: scripts/lab_power.sh ... < /dev/null; NAME=v
#      tests/live_holder_shard_lap.sh ...), default parse: accepted, 6 laps.
#   2  the same with LAPQC_LEADING_WORD=0 (the old whole-line match, the
#      control): refused, naming '<' as the script, as lapq_lhp1.out recorded.
#   3  a line whose script after two assignments does not exist and that has an
#      '=' in a later argument: refused, naming that script.
#   4  a line with two assignments, then tests/lap_queue.sh and an argument with
#      '=': accepted, 1 lap.
# budget: each case is the chain's validation and its bound-0 refusal, well under
# a second; 10 s each is the timeout.
set -u
cd "$(dirname "$0")/.." || exit 2
T=$(mktemp -d) || exit 2
fail=0
printf '60 FOO=1 BAR=2 tests/no_such_lap_script.sh a=b\n' > "$T/bad.queue"
printf '60 FOO=1 BAR=2 tests/lap_queue.sh x=y\n' > "$T/good.queue"

run() {   # <name> <expect-rc> <expect-substring> <env-assign or -> <queue>
    local name=$1 erc=$2 want=$3 envset=$4 q=$5 out rc
    if [ "$envset" = - ]; then
        out=$(timeout 10 tests/lap_queue_chain.sh "$T/none.log" 0 "chk$$" "$q" 2>&1 < /dev/null); rc=$?
    else
        out=$(env "$envset" timeout 10 tests/lap_queue_chain.sh "$T/none.log" 0 "chk$$" "$q" 2>&1 < /dev/null); rc=$?
    fi
    if [ "$rc" = "$erc" ] && grep -qF -- "$want" <<< "$out"; then
        echo "PASS $name rc=$rc [$want]"
    else
        echo "FAIL $name rc=$rc (expected $erc) [$want] output: $(tr '\n' '|' <<< "$out" | cut -c1-300)"
        fail=1
    fi
}
run lhp1-default 2 'holds 6 runnable lap(s)' - /mxfs/evidence/lapq_lhp1.queue
run lhp1-control 2 'not executable: [<]' LAPQC_LEADING_WORD=0 /mxfs/evidence/lapq_lhp1.queue
run bad-script 2 'not executable: [tests/no_such_lap_script.sh]' - "$T/bad.queue"
run good-script 2 'holds 1 runnable lap(s)' - "$T/good.queue"
# the bound-0 refusal must have stopped every case before tests/lap_queue.sh ran
if [ -e "/mxfs/evidence/lapq_chk$$.log" ]; then
    echo "FAIL a case started tests/lap_queue.sh (/mxfs/evidence/lapq_chk$$.log exists)"; fail=1
fi
echo "fixtures left in $T (two one-line queue files)"
[ "$fail" = 0 ] && echo "ALL PASS" || echo "SOME FAIL"
exit "$fail"
