#!/bin/bash
# watch_release_run.sh <release_run.sh log> — return when a release integrity run needs a person: a
# row ended, the suite ended, the rig halted, or a workload failed.  A failed integ-soak that
# integrity/soak_estale_only.py accepts (only ESTALE from contended names, an open noblock record)
# does not return by itself: it is printed as PENDING and has to be added to that record.
# Prints the reason first, then the gate's lines for everything that has run.  Reads files only.
set -u
LOG=${1:?release_run.sh log}
cd "$(dirname "$(readlink -f "$0")")/.." || exit 2
RES=${INTEGRITY_STATE:-$HOME/.local/state/mxfs/integrity}/results
rows() { grep -c '^RELEASE_INTEGRITY.* rc=' "$LOG"; }
n0=$(rows) why=""
while [ -z "$why" ]; do
    gate=$(python3 integrity/release_gate.py 2>&1)
    pending=""
    while read -r row n wl state run _; do
        [ "$state" = FAIL ] || continue
        run=${run%:}
        if [ "$wl" = integ-soak ] && python3 integrity/soak_estale_only.py "$RES/$run" > /dev/null 2>&1; then
            pending+="PENDING $run only ESTALE"$'\n'
        else
            why="WORKLOAD_FAILED $row $n $wl"
        fi
    done <<<"$gate"
    grep -q '^INTEGRITY_RELEASE' "$LOG" && why=${why:-SUITE_DONE}
    [ "$(rows)" -gt "$n0" ] && why=${why:-ROW_DONE}
    [ -e .rig_halt ] && why="RIG_HALT"
    [ -n "$why" ] || sleep 120
done
echo "$why"
printf '%s' "$pending"
grep -v 'NOT RUN' <<<"$gate"
