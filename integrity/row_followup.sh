#!/bin/bash
# row_followup.sh <watch_release_run.sh output> — what a finished release integrity row needs: its known
# ESTALE soaks recorded (record_soak_estale.sh), its slowest soak operation, the on-disk lock table's failure
# lines in its devtree kernel logs, and what the gate says of everything that did not simply pass.
set -u
F=${1:?watch_release_run.sh output}
cd "$(dirname "$(readlink -f "$0")")/.." || exit 2
B=${INTEGRITY_STATE:-$HOME/.local/state/mxfs/integrity}/results
head -1 "$F"
for r in $(awk '/^PENDING/{print $2}' "$F"); do
    integrity/record_soak_estale.sh "$r"
    python3 tools/soak_hold_waits.py "$B/$r" 10 2>&1 | grep -E 'past:|longest' | cut -c1-200
    d=$B/${r%/integ-soak/*}/devtree
    echo "LOCKTABLE $(grep -rlE 'CAW-DUP-SLOT|verdict=UNCOVERED|no empty slot' "$d" | wc -l) of $(find "$d" -name 'kernel_log*' | wc -l) logs with a failure line"
done
python3 integrity/release_gate.py | grep -vE ' PASS  | UNSUPPORTED '
