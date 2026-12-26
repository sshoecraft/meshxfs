#!/bin/bash
# qualify.sh — qualify the comparison benchmark's workloads one at a time, each from two rows.
#
# A single run of a workload is judged against the previous row's run of it (bands.py check), so
# a test's noise has to be measured across rows too: each workload runs once in each of two
# cmpbench.sh rows (CMPBENCH_REPS=1; on a VM track every row starts its guests from the one saved
# for its filesystem, vmsnap.sh, where fresh boots put the guests' code on other pages each time),
# and passes only if both runs passed their
# gates and every metric's two values agree within the bar (bands.py verdict).  Then the spread
# of the two is recorded as the test's band on that platform (bands.py qualify).  The first
# workload that does not pass stops the list with its rows kept: a test that does not reproduce
# is fixed before the next one is looked at.
#
#   bench/cmpbench/qualify.sh <track> <row> <N> <workload>...
#
# Env: QUALIFY_RESULTS=<dir>   where the rows go (default $BENCH_STATE/results-qual/<row>-<N>n);
#                              each workload's two rows under <dir>/<workload>/{a,b}/
#      QUALIFY_BAR_PCT=5       the agreement bar
#      QUALIFY_KEEPGOING=1     a workload that does not pass is reported and the list goes on, so
#                              one pass gives every workload's verdict; exit 1 if any failed
#      CMPBENCH_NODES, CMPBENCH_REST_S and the other CMPBENCH_* settings pass to cmpbench.sh
set -u -o pipefail
CB="$(cd "$(dirname "$(readlink -f "$0")")" && pwd)"
. "$CB/../../harness/state.sh"
TRACK="${1:-}"; ROW="${2:-}"; N="${3:-}"
[ -n "$N" ] && [ $# -ge 4 ] || { sed -n '2,24p' "$0"; exit 2; }
shift 3
BASE="${QUALIFY_RESULTS:-$BENCH_STATE/results-qual/$ROW-${N}n}"
BAR="${QUALIFY_BAR_PCT:-5}"
FAILED=""
# fail_wl <message>: stop here, or with QUALIFY_KEEPGOING=1 record it and go on to the next workload
fail_wl() {
    echo "$1"
    [ "${QUALIFY_KEEPGOING:-0}" = 1 ] || exit 1
    FAILED="$FAILED $wl"
}
for wl in "$@"; do
    rows=()
    for b in a b; do
        mkdir -p "$BASE/$wl"
        echo "--- $(date -u +%H:%M:%S) $wl boot $b"
        CMPBENCH_REPS=1 CMPBENCH_RESULTS="$BASE/$wl/$b" "$CB/cmpbench.sh" "$TRACK" "$ROW" "$N" "$wl" > "$BASE/$wl/$b.log" 2>&1
        rc=$?
        grep -E 'done:|CMPBENCH_FAIL|VOID|FAILED' "$BASE/$wl/$b.log" | sed 's/^/    /'
        row=$(ls -d "$BASE/$wl/$b/$TRACK/$ROW/${N}n"/*/ 2>/dev/null | tail -1)
        [ -n "$row" ] || { fail_wl "QUALIFY_FAIL $wl: boot $b left no row (cmpbench rc=$rc)"; continue 2; }
        # A row that stopped before its run (a failed revert, attach or format) holds no run of the
        # workload, so nothing in it can fail the verdict: two such rows once passed md-samename.
        [ -f "${row%/}/$wl/r1/gate.txt" ] || { fail_wl "QUALIFY_FAIL $wl: boot $b ran no $wl (cmpbench rc=$rc: $(grep -h -m1 'CMPBENCH_FAIL' "$BASE/$wl/$b.log" | cut -c1-200))"; continue 2; }
        rows+=("${row%/}")
    done
    if ! python3 "$CB/bands.py" verdict "$BAR" "${rows[@]}" | sed 's/^/    /'; then
        fail_wl "QUALIFY_FAIL $wl (rows kept: ${rows[*]})"; continue
    fi
    if ! python3 "$CB/bands.py" qualify "${rows[@]}" | sed 's/^/    /'; then
        fail_wl "QUALIFY_FAIL $wl: its band was not recorded (rows kept: ${rows[*]})"; continue
    fi
    echo "QUALIFY_OK $wl"
done
[ -z "$FAILED" ] || { echo "QUALIFY_FAILED:$FAILED"; exit 1; }
