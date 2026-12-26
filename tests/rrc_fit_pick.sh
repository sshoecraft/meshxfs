#!/bin/bash
# host_load_lock: self
# (the lap it runs, tests/net_partition_minority_lap.sh, takes the host-wide load lock itself: exclusive with its
# CONTENTION, shared without; tests/lap_queue.sh therefore does not hold the lock around a line naming this script)
# tests/rrc_fit_pick.sh — choose the contention load whose CONTROL laps reproduce the natural slow-storage lap, and
# run a lap at the chosen load.  For D-3PLUS-NODE-SURVIVOR-STALL-OVER-30S-WHEN-THE-REPLAYERS-STORAGE-IS-SLOW.
#
# WHY.  The director's ruling (2026-11-09): the 30 s bar is tested at the storage condition whose control laps reproduce
# the worst natural observation, lapq_spt2 lap 1, phase wall by phase wall, and the fit is run by a tree script, not by
# hand.  The contention arm (tests/net_partition_minority_lap.sh CONTENTION=...) goes from barely contended to far past
# that lap between 350 MiB/s and the drive's ~500 MB/s ceiling (lapq_cal3w1, lapq_cal3w2), so the fitted load is found
# from calibration laps in the same slot as the A/B that uses it.
#
#   tests/rrc_fit_pick.sh pick <lap-queue-log> <choice-file>
#     Reads every lap of the queue log that ran tests/net_partition_minority_lap.sh with CONTENTION and ENDED, takes the
#     replayer's P-RMAN-COLLECT-TAUTH ms, P-RMAN-PREREPLAY-VERIFY ms and P-PURGE-DONE scan_ms and the survivors' largest
#     stall, and scores each lap by the sum of |ln(measured / natural)| over those four, the natural values being
#     lapq_spt2 lap 1's (collect 7318, verify 1022, purge 11220 ms, largest stall 60773 ms).  Only laps whose largest
#     stall is over 30000 ms qualify (a control under the bar proves nothing).  Writes the best lap's CONTENTION value to
#     <choice-file> and prints the table; exits 1 and writes nothing when no lap qualifies.
#   tests/rrc_fit_pick.sh run <choice-file> <lap args...>
#     Runs tests/net_partition_minority_lap.sh <lap args> with CONTENTION from <choice-file>.  Refuses (exit 2) when the
#     file is missing or empty: a lap at no load would be graded as if it were at the fitted one.
set -u
cd "$(dirname "$0")/.." || exit 2
NAT_COLLECT=7318 NAT_VERIFY=1022 NAT_PURGE=11220 NAT_STALL=60773
case ${1:-} in
    pick)
        QLOG=${2:?queue log}; CHOICE=${3:?choice file}
        [ -r "$QLOG" ] || { echo "FIT_FAIL no queue log $QLOG"; exit 2; }
        best=""; bestscore=""
        printf '%-40s %8s %8s %8s %9s %7s %s\n' contention collect verify purge stall_max score evidence
        for c in $(grep -o 'console=[^ ]*' "$QLOG" | cut -d= -f2); do
            grep -q '^RESULT: ENDED' "$c" 2>/dev/null || continue
            d=$(grep -ao 'evidence=/mxfs/evidence/net_partition_minority/[^ ]*' "$c" | tail -1 | cut -d= -f2)
            [ -d "$d" ] || continue
            cont=$(grep -ao 'CONTENTION [0-9:a-z]* started' "$d/summary.txt" | head -1 | awk '{print $2}')
            [ -n "$cont" ] || continue
            # zcat -f: a window tests/lib/queue_compress.sh gzipped at QUEUE DONE reads like a plain one
            col=$(zcat -f "$d"/win_end_*.txt* 2>/dev/null | grep -ao 'P-RMAN-COLLECT-TAUTH .* ms=[0-9]*' | grep -o ' ms=[0-9]*' | tr -dc '0-9\n' | head -1)
            ver=$(zcat -f "$d"/win_end_*.txt* 2>/dev/null | grep -ao 'PREREPLAY-VERIFY .* ms=[0-9]*' | grep -o ' ms=[0-9]*' | tr -dc '0-9\n' | head -1)
            pur=$(zcat -f "$d"/win_end_*.txt* 2>/dev/null | grep -ao 'P-PURGE-DONE .*scan_ms=[0-9]*' | grep -o 'scan_ms=[0-9]*' | tr -dc '0-9\n' | head -1)
            stl=$(grep -ao 'stalls=\[[^]]*\]' "$c" | tail -1 | grep -o '[0-9]*ms' | tr -dc '0-9\n' | sort -n | tail -1)
            [ -n "$col" ] && [ -n "$ver" ] && [ -n "$pur" ] && [ -n "$stl" ] || { echo "skip $cont: a wall is missing ($d)"; continue; }
            score=$(awk -v a="$col" -v b="$ver" -v p="$pur" -v s="$stl" -v na=$NAT_COLLECT -v nb=$NAT_VERIFY -v np=$NAT_PURGE -v ns=$NAT_STALL \
                'function d(x,y){x=(x<1?1:x); r=log(x/y); return r<0?-r:r} BEGIN{printf "%.3f", d(a,na)+d(b,nb)+d(p,np)+d(s,ns)}')
            printf '%-40s %8s %8s %8s %9s %7s %s\n' "$cont" "$col" "$ver" "$pur" "$stl" "$score" "$d"
            [ "$stl" -gt 30000 ] || continue
            if [ -z "$bestscore" ] || awk -v x="$score" -v y="$bestscore" 'BEGIN{exit !(x<y)}'; then best=$cont; bestscore=$score; fi
        done
        [ -n "$best" ] || { echo "FIT_NONE no control lap stalled over 30 s; nothing chosen"; exit 1; }
        echo "$best" > "$CHOICE"
        echo "FIT_CHOSEN CONTENTION=$best score=$bestscore -> $CHOICE" ;;
    run)
        CHOICE=${2:?choice file}; shift 2
        [ -s "$CHOICE" ] || { echo "FIT_FAIL no fitted load in $CHOICE; refusing to run a lap at no load"; echo "RESULT: INVALID why=no_fitted_contention"; exit 2; }
        CONTENTION=$(head -1 "$CHOICE") exec tests/net_partition_minority_lap.sh "$@" ;;
    *) echo "usage: $0 pick <lap-queue-log> <choice-file> | run <choice-file> <lap args...>"; exit 2 ;;
esac
