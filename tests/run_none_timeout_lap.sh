#!/bin/bash
# run_none_timeout_lap.sh — when a single-node row's attempt is ended by its kill budget, does run.sh
# record the row and go on to the next one?
# (D-RUNSH-SINGLE-NODE-ROW-TIMEOUT-UNBOUND-LINE-KILLS-THE-SWEEP)
#
# Runs './run.sh <CONFIG> --group <GROUP> posix_single integrity_filetypes' on the group's formed
# cluster with MXFS_TEST_ENV='MXFS_STALL_RANK=1 MXFS_STALL_S=<STALL_S>' (tests/suite/lib.sh: rank 1
# sleeps at the top of each test), so each row's attempt outlives its kill budget (posix_single 15 s,
# integrity_filetypes 10 s, tests/suite/manifest).  That is the record's trigger: the attempt is
# ended with rc 124/137 before the runner assigns its result line.  The run is a variant
# (MXFS_TEST_ENV) and grades no release.
#
# ARM=ctl sets MXFS_RUN_NONE_LINE_UNSET=1 (run_none declares 'line' with no value, as before the
# fix) and expects the record's failure: 'line: unbound variable', and no verdict of its own for
# either row in this run's ledger lines.  ARM=fix expects no such error and both rows recorded by
# this run, posix_single first and as a failure.
#
# The cluster must already be formed for CONFIG on GROUP with this tree's build (a filtered run
# never preps); the lap ABORTs stage=marker otherwise.
#
# Bound: run.sh's startup and preflight (~20 s), then per row its kill budget, the 3 s kill-after
# and the 20 s spool read: 15+3+20 + 10+3+20 = 71 s, about 90 s in all; the run.sh call is bounded at
# 240 s (an overrun is a FAIL of the lap).
set -u
REPO=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
cd "$REPO" || exit 2
ARM=${ARM:-fix}
LABEL=${LABEL:-rnto}
CONFIG=${CONFIG:-2/net/mesh/direct}
GROUP=${GROUP:-g2}
STALL_S=${STALL_S:-40}
case $ARM in
    fix) ARMENV=() ;;
    ctl) ARMENV=(MXFS_RUN_NONE_LINE_UNSET=1) ;;
    *) echo "ARM must be fix or ctl"; exit 2 ;;
esac
OUT="/mxfs/evidence/$(date -u +%Y%m%dT%H%M%SZ)_rnto_$LABEL"
mkdir -p "$OUT"
LEDGER="$REPO/data/criteria.runs.jsonl"
fails=0
ck() {  # <check name> <1 when met>
    if [ "$2" = 1 ]; then echo "PASS $1"; else echo "FAIL $1"; fails=$((fails + 1)); fi
}
finish() {  # <PASS|FAIL|ABORT> [stage]
    echo "RESULT: $1 label=$LABEL arm=$ARM${2:+ stage=$2} fails=$fails evidence=${OUT#$REPO/}"
    [ "$1" = PASS ]; exit $?
}

echo "=== run_none_timeout_lap label=$LABEL arm=$ARM config=$CONFIG group=$GROUP stall_s=$STALL_S run.sh md5=$(md5sum run.sh | cut -c1-12) $(date -u +%FT%TZ) ==="
before=$(wc -l < "$LEDGER")
t0=$(date +%s)
env "${ARMENV[@]}" MXFS_TEST_ENV="MXFS_STALL_RANK=1 MXFS_STALL_S=$STALL_S" \
    timeout -k 10 240 ./run.sh "$CONFIG" --group "$GROUP" posix_single integrity_filetypes \
    > "$OUT/run.log" 2>&1
rrc=$?
wall=$(( $(date +%s) - t0 ))
echo "run.sh rc=$rrc wall=${wall}s log=${OUT#$REPO/}/run.log"
[ "$rrc" = 124 ] || [ "$rrc" = 137 ] && { echo "FAIL run.sh overran the lap's 240 s bound"; fails=$((fails + 1)); finish FAIL bound; }
RUN_ID=$(sed -n 's/^=== run @ .* (run_id=\(.*\)) ===$/\1/p' "$OUT/run.log" | head -1)
if [ -z "$RUN_ID" ]; then
    grep -a -m3 'ERROR\|marker\|refus' "$OUT/run.log" | cut -c1-240
    echo "ABORT: run.sh never started its rows (no run_id line); the cluster may not be formed for $CONFIG on $GROUP"
    finish ABORT marker
fi
tail -n +"$((before + 1))" "$LEDGER" | python3 -c "
import sys, json
rid = sys.argv[1]
for l in sys.stdin:
    try: r = json.loads(l)
    except Exception: continue
    if r.get('run_id') == rid and r.get('row') in ('posix_single', 'integrity_filetypes'):
        print(r['row'], (r.get('status') or 'none').replace(' ', '_'), r.get('elapsed_s'), (r.get('measured') or '')[:80].replace(' ', '_'), (r.get('reason') or '')[:120].replace(' ', '_'))
" "$RUN_ID" > "$OUT/ledger_rows.txt"
cat "$OUT/ledger_rows.txt"
unbound=$(grep -a -c 'line: unbound variable' "$OUT/run.log")
# A row's last ledger line of this run: its verdict, or ABORTED (the run died while it executed),
# NOT_RUN (the sweep ended before it) or PENDING.
ps_status=$(awk '$1 == "posix_single" {s = $2} END {print s}' "$OUT/ledger_rows.txt")
ps_elapsed=$(awk '$1 == "posix_single" {e = $3} END {print e}' "$OUT/ledger_rows.txt")
if_status=$(awk '$1 == "integrity_filetypes" {s = $2} END {print s}' "$OUT/ledger_rows.txt")
verdict() { case "${1:-none}" in none|PENDING|ABORTED|NOT_RUN) echo 0 ;; *) echo 1 ;; esac; }
echo "MEASURED run_id=$RUN_ID unbound=$unbound posix_single=${ps_status:-none} elapsed=${ps_elapsed:-none} integrity_filetypes=${if_status:-none}"
grep -a '  FAIL  \|  PASS  \|unbound variable' "$OUT/run.log" | cut -c1-200

if [ "$ARM" = ctl ]; then
    if [ "$unbound" -ge 1 ]; then
        echo "EXPOSED: posix_single's attempt was ended by its kill budget and run.sh died on the unset line"
    fi
    ck "control reproduced: run.sh died with 'line: unbound variable'" "$([ "$unbound" -ge 1 ] && echo 1 || echo 0)"
    ck "control reproduced: posix_single recorded ABORTED (the run died while it executed)" \
        "$([ "$ps_status" = ABORTED ] && echo 1 || echo 0)"
    ck "control reproduced: integrity_filetypes recorded NOT_RUN (the sweep ended before it)" \
        "$([ "$if_status" = NOT_RUN ] && echo 1 || echo 0)"
else
    if [ -n "$ps_elapsed" ] && [ "$ps_elapsed" -ge 15 ] 2>/dev/null; then
        echo "EXPOSED: posix_single ran ${ps_elapsed}s against its 15 s kill budget"
    else
        echo "UNEXPOSED: posix_single did not outlive its kill budget (elapsed=${ps_elapsed:-none})"
        finish ABORT unexposed
    fi
    ck "no 'line: unbound variable'" "$([ "$unbound" = 0 ] && echo 1 || echo 0)"
    ck "posix_single recorded by this run with a verdict, a failure" \
        "$([ "$ps_status" = FAIL ] && echo 1 || echo 0)"
    ck "the sweep went on: integrity_filetypes recorded with a verdict of its own (${if_status:-none})" \
        "$(verdict "$if_status")"
fi
[ "$fails" = 0 ] && finish PASS
finish FAIL
