#!/bin/bash
# tests/with_shrink_pressure.sh <label> <command...> -- run one command (a run.sh row) while every pool node keeps
# forcing its slab shrinkers (echo 2 > /proc/sys/vm/drop_caches every SHRINK_MS), then read each node's buffer-cache
# walk payload counters.
#
# WHY.  D-RCU-HASH-WALKS-READ-B-ADDR-OF-UNHELD-BUFFERS-FREED-AT-ONCE: MXFS walks the per-AG buffer cache's hash table
# under RCU and reads a buffer's payload; the payload is freed the moment the last hold goes (xfs_buf_free), and the
# buffer cache's shrinker is what drops the last hold of idle cached buffers.  On an unloaded guest that shrinker
# rarely runs, so a row would almost never put a final release beside a walk.  drop_caches=2 runs every slab shrinker
# (the buffer cache's included) on demand, the same code memory pressure runs, without starving the guest of memory.
# It also drops dentries and inodes, so the row runs with colder caches than usual -- the row's own verdict is kept
# and read as it stands.
#
# The counters (module parameters, read after the command, cumulative since the module was loaded -- the prep before
# the row loads it): walk_payload_n (payload reads the walks made), walk_payload_hold0_n (reads that met b_hold == 0:
# the witness that a walk met a buffer being freed), walk_payload_late0_n (walk_payload_lock=0 only: reads whose
# buffer reached b_hold == 0 by the time the read ended), walk_payload_lock and dbg_walk_payload_delay_us (the arm).
#
# Prints per node 'SHRINK node=<n> drops=<k>' (how many drop_caches the loop made) and 'WPL node=<n> lock=<v>
# delay_us=<v> every=<v> n=<v> hold0=<v> late0=<v> hold0_undest=<v>' (hold0_undest: of hold0, buffers still carrying
# an unwritten directory image), then 'RESULT: <the command's RESULT verdict or rc> label=<l> rc=<rc>
# drops=<sum> hold0=<sum> late0=<sum> n=<sum>'.  The command's own output passes through unchanged.  ABORT (exit 2)
# when the pressure could not be started on every node or a node's counters cannot be read: a zero from a node that
# did not answer is not a measurement.
#
# Env: SHRINK_MS (default 200) -- the interval between drop_caches on each node.
# Bound: start = one 20 s ssh per node in parallel; stop + counters = one 30 s ssh per node in parallel; the command's
# own bound in between.  A queue line's bound is the command's plus 60 s.
set -u
LABEL=${1:?label}
shift
[ $# -gt 0 ] || { echo "RESULT: ABORT label=$LABEL no command"; exit 2; }
[ -n "${MXFS_POOL_NODES:-}" ] || { echo "RESULT: ABORT label=$LABEL no pool nodes: run it from a lap queue with '#@pool N'"; exit 2; }
cd "$(dirname "$0")/.." || exit 2
OUT=/mxfs/evidence/$(date -u +%Y%m%dT%H%M%SZ)_shrink_$LABEL
mkdir -p "$OUT" || exit 2
. tests/lib/rig.sh
IFS=, read -r -a NODES <<<"$MXFS_POOL_NODES"
MS=${SHRINK_MS:-200}
SEC=$(awk -v m="$MS" 'BEGIN{printf "%.3f", m/1000}')
FLAG=/run/mxfs_shrink_$LABEL.on
CNT=/run/mxfs_shrink_$LABEL.count

# start: a flag file keeps the loop alive, so stopping it needs no process search on the node
for n in "${NODES[@]}"; do
    ( rsx 20 "$n" "rm -f $CNT; touch $FLAG && nohup sh -c 'k=0; while [ -e $FLAG ]; do echo 2 > /proc/sys/vm/drop_caches; k=\$((k+1)); echo \$k > $CNT; sleep $SEC; done' > /dev/null 2>&1 < /dev/null & sleep 0.5; [ -e $FLAG ] && echo SHRINK-STARTED" > "$OUT/start_$n.txt" 2>&1 ) &
done
wait
for n in "${NODES[@]}"; do
    grep -aq 'SHRINK-STARTED' "$OUT/start_$n.txt" || {
        echo "ABORT: pressure did not start on $n: $(tr '\n' ' ' < "$OUT/start_$n.txt" | cut -c1-200)"
        for m in "${NODES[@]}"; do rs 20 "$m" "rm -f $FLAG" > /dev/null & done; wait
        echo "RESULT: ABORT label=$LABEL stage=start evidence=$OUT"; exit 2; }
done

"$@" 2>&1 | tee "$OUT/command.txt"
rc=${PIPESTATUS[0]}

P=/sys/module/mxfs/parameters
for n in "${NODES[@]}"; do
    ( rsx 30 "$n" "rm -f $FLAG; sleep $SEC; echo DROPS \$(cat $CNT 2>/dev/null || echo 0); for k in walk_payload_lock dbg_walk_payload_delay_us dbg_walk_payload_delay_every walk_payload_n walk_payload_hold0_n walk_payload_late0_n walk_payload_hold0_undest_n; do echo CTR \$k \$(cat $P/\$k 2>/dev/null || echo MISSING); done" > "$OUT/end_$n.txt" 2>&1 ) &
done
wait
sd=0; sh0=0; sl0=0; sn=0
for n in "${NODES[@]}"; do
    f="$OUT/end_$n.txt"
    v() { awk -v k="$1" '$1=="CTR" && $2==k {print $3; exit}' "$f"; }
    d=$(awk '$1=="DROPS"{print $2; exit}' "$f")
    lk=$(v walk_payload_lock); dl=$(v dbg_walk_payload_delay_us); de=$(v dbg_walk_payload_delay_every)
    wn=$(v walk_payload_n); h0=$(v walk_payload_hold0_n); l0=$(v walk_payload_late0_n)
    hu=$(v walk_payload_hold0_undest_n)
    for x in "$d" "$lk" "$dl" "$de" "$wn" "$h0" "$l0" "$hu"; do
        case "$x" in ''|MISSING|*[!0-9]*) echo "ABORT: counters unreadable on $n: $(tr '\n' ' ' < "$f" | cut -c1-300)"
            echo "RESULT: ABORT label=$LABEL stage=counters rc=$rc evidence=$OUT"; exit 2 ;; esac
    done
    echo "SHRINK node=$n drops=$d"
    echo "WPL node=$n lock=$lk delay_us=$dl every=$de n=$wn hold0=$h0 late0=$l0 hold0_undest=$hu"
    sd=$((sd + d)); sh0=$((sh0 + h0)); sl0=$((sl0 + l0)); sn=$((sn + wn))
done
verdict=$(grep -a '^RESULT:' "$OUT/command.txt" | tail -1 | awk '{print $2}')
echo "RESULT: ${verdict:-rc$rc} label=$LABEL rc=$rc drops=$sd hold0=$sh0 late0=$sl0 n=$sn evidence=$OUT"
exit "$rc"
