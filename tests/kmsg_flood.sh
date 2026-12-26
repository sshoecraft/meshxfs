#!/bin/bash
# tests/kmsg_flood.sh <lines> [plant] — wrap the kernel ring on every node of the lap queue's pool (MXFS_POOL_NODES)
# with <lines> ~920-byte lines written to /dev/kmsg, and prove it wrapped.  With 'plant', a line carrying the text a
# KFENCE report prints ('BUG: KFENCE: use-after-free read in kmsgflood_planted_positive_control') is written FIRST,
# so it is gone from the ring by the end of the flood.
#
# WHY.  tests/kfence_arm.sh graded the ring at report time; a 3-node path_fabric row logs more than the guests'
# 16 MB ring holds, so every lapq_bli3 report was VOID (arm-marker-scrolled-out), and a KFENCE report printed early
# in a row would have been lost the same way.  kfence_arm.sh now follows the log into a file from its arm marker on.
# This script is that instrument's validation: arm, flood (plant or not), report.  The report must PASS after a
# clean flood (the marker and the ring's newest line are in the followed file although the ring wrapped) and must
# FAIL with one KFENCE line per node after a planted flood (a report that scrolled out of the ring is still graded).
#
# Each line is its own open+write of /dev/kmsg: the kernel rate-limits writers per open file (10 lines per 5 s by
# default, printk_devkmsg=ratelimit), so one long-lived writer would be throttled, while a fresh open per line is not.
#
# Prints per node 'KMSG-FLOOD node=<n> lines=<n> planted=<0|1> ring_first_flood=<k> planted_in_ring=<c>' and one
# 'RESULT: PASS|ABORT label=kmsg_flood ...'.  ABORT when the ring did not wrap past the plant (planted_in_ring > 0, or
# flood line 1 still in the ring): a flood that did not wrap validates nothing.
# Bound: one ssh per node in parallel.  The guests' ring holds 18077 of these lines (lapq_kfa1: ring_first_flood=21923
# after 40000; lapq_kfa3: 8923 after 27000), so 27000 (1.5x) wraps it.  The write rate falls with each flood on a pair
# that stays up: 40000 lines took 15 s, then 62 s, then over 80 s; 27000 took 147 s, then 172 s (lapq_kfa1/2/3) --
# cause not measured (journald and the follower read the same ring on 2 vCPUs) -> 260 s ssh, a 300 s queue line.
set -u
N=${1:?number of lines}
PLANT=${2:-}
LABEL=kmsg_flood
case "$N" in ''|*[!0-9]*) echo "RESULT: ABORT label=$LABEL lines must be a number"; exit 2 ;; esac
[ -n "${MXFS_POOL_NODES:-}" ] || { echo "RESULT: ABORT label=$LABEL no pool nodes: run it from a lap queue with '#@pool N'"; exit 2; }
cd "$(dirname "$0")/.." || exit 2
OUT=/mxfs/evidence/$(date -u +%Y%m%dT%H%M%SZ)_kmsg_flood
mkdir -p "$OUT" || exit 2
. tests/lib/rig.sh
IFS=, read -r -a NODES <<<"$MXFS_POOL_NODES"
pl=0; PCMD=:
if [ "$PLANT" = plant ]; then
    pl=1
    PCMD="echo '<7>BUG: KFENCE: use-after-free read in kmsgflood_planted_positive_control' > /dev/kmsg"
fi
# '<7>': debug level, below the console loglevel, so the lines go to the ring only -- a console (serial, netconsole)
# printing 36 MB at 115200 baud would make the writer wait on it for most of an hour.
for n in "${NODES[@]}"; do
    ( measure "$n" 260 "$OUT/flood_$n.txt" '^FLOOD_END ' "the kmsg flood on $n" \
        "$PCMD; P=\$(head -c 900 /dev/zero | tr '\\0' x); i=1; while [ \$i -le $N ]; do echo \"<7>kmsgflood \$i \$P\" > /dev/kmsg; i=\$((i + 1)); done; sleep 1; echo FLOOD_END first=\$(dmesg | grep -ao 'kmsgflood [0-9]*' | head -1 | cut -d' ' -f2) planted=\$(dmesg | grep -ac kmsgflood_planted_positive_control)" ) &
done
wait
bad=0
for n in "${NODES[@]}"; do
    l=$(grep -a '^FLOOD_END ' "$OUT/flood_$n.txt" 2>/dev/null | tail -1)
    first=$(sed -n 's/.* first=\([0-9]*\).*/\1/p' <<<"$l"); pin=$(sed -n 's/.* planted=\([0-9]*\).*/\1/p' <<<"$l")
    echo "KMSG-FLOOD node=$n lines=$N planted=$pl ring_first_flood=${first:-none} planted_in_ring=${pin:-none}"
    { [ -n "$first" ] && [ "$first" -gt 1 ] && [ "${pin:-1}" = 0 ]; } || bad=$((bad + 1))
done
if [ "$bad" != 0 ]; then
    echo "RESULT: ABORT label=$LABEL the ring did not wrap past the flood's start on $bad of ${#NODES[@]} node(s) evidence=$OUT"
    exit 2
fi
echo "RESULT: PASS label=$LABEL ring wrapped on ${#NODES[@]} node(s) (lines=$N planted=$pl) evidence=$OUT"
