#!/bin/bash
# tests/grade_preacq_poll_lap.sh — grade noino_reclaim soak laps of a lap queue for the remove/rename pre-acquire
# poll (preacq_poll_ms, xfs/xfs_mxfs_ag_unlock.c mxfs_preacq_poll) and for the soak's stall and integrity clauses.
#
#   tests/grade_preacq_poll_lap.sh <queue-label> [<lap>...]
#
# For each lap (default: every lap with a console, /mxfs/evidence/lapq_<label>_<n>.console) it prints the arm
# (the lap's MXFS_EXTRA_MODARGS from the queue log's 'starting' line, or 'c' when none), then per node:
#   polls hit/miss          P271-PREACQ-POLL lines with hit=1 / hit=0, and the module counters
#                           preacq_poll_hit_n / preacq_poll_miss_n when the lap captured them (EXTRA_CTRS)
#   waited_ms               min/median/max of the polls' waited_ms
#   handoff / hold_fired    P271-AGWAIT-PREACQ and P-PREACQ-HOLD-FIRED counts
#   stalls / worst          soak STALL lines and the slowest names operation
#   crash                   BUG: / Oops / 'blocked for more than' / SHUTDOWN lines in the node's kernel log
#   first-touch             AG asks that met an unprepared ledger page: P-ACQ-NOQUEUE-LEDGER-NOTREADY type=3 and
#                           P-ACQ-NOQUEUE-UNANSWERED type=3 counts, and the largest P-PREPARE-WANTED warm_marked
#                           (dl_warm_hot_pages, dlm/dlm.c dlm_warm_hot_mark; 0 or absent when the switch is off)
#   hold relock             P-PREACQ-HOLD-RELOCK relock_ms by outcome (taken: the hold lasted to the relock's end;
#                           lost: the bound's timer released it first), n and min/median/p90/max; relock_dead =
#                           P-PREACQ-RELOCK-DEAD (a relock refused a member found dead; the op retries via -ESTALE);
#                           yield = P-PREACQ-HOLD-YIELD (a hold released early for a waiter holding other locks,
#                           preacq_hold_yield_ms); exhaust = P271-PREACQ-EXHAUST (hand-offs ran out: whole-op retry)
# and the lap's integrity clauses through tests/grade_nak_soak_lap.sh (verify, chk, rename-miss, errno 2).
#
# budget: local reads of each lap's evidence (a few MB of kmsg a node); under 10 s a lap measured.  No rig access.
set -u
label=${1:?usage: $0 <queue-label> [<lap>...]}
shift
log=/mxfs/evidence/lapq_${label}.log
[ -f "$log" ] || { echo "no $log"; exit 2; }
laps=("$@")
if [ ${#laps[@]} -eq 0 ]; then
    for c in /mxfs/evidence/lapq_${label}_*.console; do
        [ -f "$c" ] || continue
        n=${c##*_}; n=${n%.console}
        laps+=("$n")
    done
fi
here=$(cd "$(dirname "$0")" && pwd)
for i in $(printf '%s\n' "${laps[@]}" | sort -n); do
    con=/mxfs/evidence/lapq_${label}_${i}.console
    d=$(grep -o 'evidence=[^ ]*' "$con" 2>/dev/null | head -1 | cut -d= -f2)
    arm=$(grep "^QUEUE lap=$i starting" "$log" | grep -o 'MXFS_EXTRA_MODARGS="[^"]*"' | head -1)
    rc=$(grep "^QUEUE lap=$i rc=" "$log" | cut -c1-90)
    echo "== lap $i ${arm:-c (no module argument)}"
    echo "   ${rc:-no result line yet}"
    if [ -z "$d" ] || [ ! -d "$d" ]; then
        echo "   no evidence directory"
        continue
    fi
    echo "   $d"
    for n in A B; do
        k=$d/kmsg_$n.txt
        [ -f "$k" ] || { echo "   $n: no kmsg"; continue; }
        h1=$(grep -a -c 'P271-PREACQ-POLL.*hit=1' "$k")
        h0=$(grep -a -c 'P271-PREACQ-POLL.*hit=0' "$k")
        ho=$(grep -a -c 'P271-AGWAIT-PREACQ' "$k")
        hf=$(grep -a -c 'P-PREACQ-HOLD-FIRED' "$k")
        cr=$(grep -a -c 'BUG:\|Oops\|blocked for more than\|SHUTDOWN' "$k")
        ctr=$(grep -h -o 'preacq_poll_hit_n=[0-9]*\|preacq_poll_miss_n=[0-9]*' "$d/ctr_$n.txt" 2>/dev/null | tr '\n' ' ')
        w=$(grep -a -o 'P271-PREACQ-POLL.*waited_ms=[0-9]*' "$k" | grep -o 'waited_ms=[0-9]*' | cut -d= -f2 | sort -n |
            awk '{v[NR]=$1} END {if (NR) printf "%d/%d/%d", v[1], v[int((NR+1)/2)], v[NR]; else printf "-"}')
        st=$(grep -c '^STALL' "$d/soak_$n.txt" 2>/dev/null)
        worst=$(grep '^SLOWEST INTEG_SOAK_NAMES' "$d/soak_$n.txt" 2>/dev/null | grep -o 'took [0-9.]* s')
        echo "   $n: polls hit=$h1 miss=$h0 [$ctr] waited_ms(min/med/max)=$w handoff=$ho hold_fired=$hf stalls=${st:-?} worst_names='${worst:-?}' crash=$cr"
        nr=$(grep -a -c 'P-ACQ-NOQUEUE-LEDGER-NOTREADY type=3' "$k")
        un=$(grep -a -c 'P-ACQ-NOQUEUE-UNANSWERED type=3' "$k")
        wm=$(grep -a -o 'P-PREPARE-WANTED .*warm_marked=[0-9]*' "$k" | grep -o 'warm_marked=[0-9]*' | cut -d= -f2 | sort -n | tail -1)
        echo "      first-touch: notready_ag=$nr unanswered_ag=$un warm_marked=${wm:-absent}"
        # pre-grant holds: each relock's time by outcome (absent on builds before the line existed), and the
        # relocks that refused a member found dead (the operation then retries whole through -ESTALE)
        rl=""
        for oc in taken lost; do
            s=$(grep -a -o "P-PREACQ-HOLD-RELOCK .*outcome=$oc relock_ms=[0-9]*" "$k" | grep -o 'relock_ms=[0-9]*' |
                cut -d= -f2 | sort -n |
                awk '{v[NR]=$1} END {if (NR) printf "n=%d min/med/p90/max=%d/%d/%d/%d", NR, v[1], v[int((NR+1)/2)], v[int(NR*0.9+0.999)], v[NR]; else printf "n=0"}')
            rl="$rl $oc[$s]"
        done
        rd=$(grep -a -c 'P-PREACQ-RELOCK-DEAD' "$k")
        hy=$(grep -a -c 'P-PREACQ-HOLD-YIELD' "$k")
        ex=$(grep -a -c 'P271-PREACQ-EXHAUST' "$k")
        echo "      hold relock:$rl relock_dead=$rd yield=$hy exhaust=$ex"
    done
    "$here/grade_nak_soak_lap.sh" "$d" 2>&1 | grep -v 'slow:\|^==' | sed 's/^/   /'
done
