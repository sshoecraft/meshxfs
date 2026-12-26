#!/bin/bash
# tests/tauth/regression_sweep.sh — the user-mode lock-manager regression sweep: every tests/tauth runner script,
# then the three mesh tests that have no runner (dlm_ledger_test, concurrent_release_test, stale_image_release_test),
# all on the current source tree, one at a time.
#
#   tests/tauth/regression_sweep.sh [<out-dir>]
#   SWEEP_ONLY="dlm_ledger_test cancel_race.sh"   only the tests named (default: all)
#   SWEEP_PARALLEL=1                              all at once, about a minute for the whole sweep (default: 0)
#
# <out-dir> defaults to a fresh mktemp -d under ${TMPDIR:-/tmp}.  Each test's output goes to <out-dir>/out_<name>.txt;
# <out-dir>/summary.txt gets one line per test, 'SCRIPT|TEST <name> bound=<s> rc=<rc> wall=<s>', and a final
# 'SWEEP pass=<n> fail=<n>'.  A runner script's rc 0 is its pass (each one's header says what it checks); a mesh
# test's rc 0 likewise.  Exit 0 only if every test passed.
#
# WHY IT RUNS SERIALLY.  The runners share /mxfs/evidence log directories, and several of them time protocol steps
# against the wall; running two at once has made a timing check fail that passes alone.  With SWEEP_PARALLEL=1 a pass
# counts as it does here, and a test that fails is run again alone (SWEEP_ONLY) before anything is concluded from it.
#
# BOUNDS.  Each runner's outer timeout is its own declared bound plus build time (the shared objects are compiled
# from clean on every run, ~40-60 s here): late_nak_test.sh four arms x 40 s + build = 220; the rest as the
# previous sweeps ran them.  The three mesh tests: 300 s each (their headers state none; each measured well under
# 60 s).  A test that reaches its bound is a FAIL (rc 124) and is never re-run with a larger one.
set -u
cd "$(dirname "$0")" || exit 1
TOP=$(cd ../.. && pwd)
OUT=${1:-$(mktemp -d "${TMPDIR:-/tmp}/mxfs_tauth_sweep.XXXXXX")} || exit 2
mkdir -p "$OUT" || exit 2
: > "$OUT/summary.txt"
PARALLEL=${SWEEP_PARALLEL:-0}
ONLY=${SWEEP_ONLY:-}

want() { # name
    [ -z "$ONLY" ] && return 0
    case " $ONLY " in *" $1 "*) return 0;; esac
    return 1
}

note() { # kind name bound rc t0
    local t1
    t1=$(date +%s.%N)
    echo "$1 $2 bound=$3 rc=$4 wall=$(echo "$t1 - $5" | bc)" >> "$OUT/summary.txt"
}

run_one() { # kind name bound command
    local t0
    t0=$(date +%s.%N)
    timeout "$3" "$4" > "$OUT/out_$2.txt" 2>&1
    note "$1" "$2" "$3" $? "$t0"
}

start() { # kind name bound command
    if [ "$PARALLEL" = 1 ]; then run_one "$@" & else run_one "$@"; fi
}

run() { # script bound
    want "$1" || return 0
    start SCRIPT "$1" "$2" "./$1"
}

run late_nak_test.sh 220
run adopted_grant_handoff_test.sh 120
run acq_release_deadlock_test.sh 90
run abandoned_ticket.sh 180
run cancel_race.sh 180
run capacity_park_test.sh 120
run fenced_node_ledger_test.sh 120
run hrw_route_test.sh 80
run local_page_full_test.sh 120
run memb_cb_view_test.sh 90
run rel_list_test.sh 40
run depart_ask_view_test.sh 60

MESH=
for t in dlm_ledger_test concurrent_release_test stale_image_release_test; do
    want "$t" && MESH="$MESH $t"
done
BIN=$(mktemp -d "${TMPDIR:-/tmp}/mxfs_tauth_reg.XXXXXX") || exit 2
trap 'rm -rf -- "$BIN"' EXIT
. ./shared_objs.sh
if [ -z "$MESH" ]; then
    :
elif ! objs=$(tauth_shared_objs "$TOP" "$BIN/obj"); then
    echo "TEST shared_objs bound=0 rc=2 wall=0" >> "$OUT/summary.txt"
else
    for t in $MESH; do
        if ! cc -I"$TOP" -I"$TOP/include" -I"$TOP/pal" -O2 -g -std=gnu11 -Wall -c -o "$BIN/$t.o" $t.c \
                > "$OUT/build_$t.txt" 2>&1; then
            echo "TEST $t bound=300 rc=compile wall=0" >> "$OUT/summary.txt"; continue
        fi
        # shellcheck disable=SC2086
        if ! cc -O2 -g -std=gnu11 -Wall -Wextra -Werror -o "$BIN/$t" "$BIN/$t.o" $objs -lpthread \
                >> "$OUT/build_$t.txt" 2>&1; then
            echo "TEST $t bound=300 rc=link wall=0" >> "$OUT/summary.txt"; continue
        fi
        start TEST "$t" 300 "$BIN/$t"
    done
fi
wait
run late_release_test.sh 100       # about 110 processes of its own: beside the others its 200 ms checks fail
wait
run open_mark_test.sh 100
wait
pass=$(grep -cE '^(SCRIPT|TEST) .* rc=0 ' "$OUT/summary.txt")
fail=$(grep -E '^(SCRIPT|TEST) ' "$OUT/summary.txt" | grep -cvE ' rc=0 ')
echo "SWEEP pass=$pass fail=$fail out=$OUT" | tee -a "$OUT/summary.txt"
[ "$fail" = 0 ] && [ "$pass" -gt 0 ]
