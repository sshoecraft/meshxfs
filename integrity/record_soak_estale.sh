#!/bin/bash
# record_soak_estale.sh <run>... — add integ-soak runs (track/row/Nn/stamp/integ-soak/r1) that failed only by
# ESTALE from contended names to the open noblock record of that defect, which is how the release gate knows
# them.  Each run is judged by integrity/soak_estale_only.py first and refused for anything else.  Prints each
# run's slowest-operation lines too.
set -u
cd "$(dirname "$(readlink -f "$0")")/.." || exit 2
RES=${INTEGRITY_STATE:-$HOME/.local/state/mxfs/integrity}/results
REC=D-2NODE-SHARED-DIR-RENAME-UNLINK-CONTENTION-RETURNS-EIO-CAW-ESTALE-TCP
rc=0
for run in "$@"; do
    if ! line=$(python3 integrity/soak_estale_only.py "$RES/$run"); then
        echo "REFUSED $run: $line"; rc=1; continue
    fi
    grep -h 'SOAK_SLOW_OPS' "$RES/$run/workload.log"
    python3 tools/defects.py update "$REC" -W "$(date +%F), release build $(modinfo -F srcversion mxfs.ko): ${line//"$RES/"/}"
done
exit $rc
