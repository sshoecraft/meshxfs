#!/bin/bash
# tests/coord_broker_check.sh [nodes-csv] -- the harness's MQTT coordination broker answers, from the nodes.
#
# WHY.  Every barrier-coordinated row (tests/suite/coord.sh) publishes and subscribes through one broker
# (MXFS_COORD_BROKER, run.sh's default).  When it stopped answering (D-THE-TEST-HARNESS-S-MQTT-COORDINATION-BROKER-
# IS-ONE: the external host 192.168.1.149, 2026-11-20) run.sh refused those rows; clyde's own publish says only that
# CLYDE reaches the broker.  This checks the path the rows use: on the first node a subscriber waits for one message
# on a fresh topic, the second node publishes it, and the first must receive exactly that payload; then the same in
# the other direction.  Each step bounded; each node's output kept.
#
# Usage (queue line, nodes from the pool):  60 tests/coord_broker_check.sh "$MXFS_NODE_LIST" < /dev/null
# Bound: 2 directions x (subscriber start 2 s + publish ssh 20 s + receive wait 10 s) = 64 s worst case; healthy ~4 s.
# Exit 0 PASS, 1 FAIL (a message did not arrive), 2 setup (fewer than two nodes).
set -u
cd /src/mxfs || exit 2
SSH=tools/mxfs_sshpass.sh
B=${MXFS_COORD_BROKER:-$(grep -m1 -oE 'MXFS_COORD_BROKER:-[^}"]+' run.sh | cut -d- -f2-)}
IFS=, read -r -a N <<<"${1:-${MXFS_NODE_LIST:-}}"
[ "${#N[@]}" -ge 2 ] || { echo "RESULT: FAIL setup: need two nodes (got '${1:-${MXFS_NODE_LIST:-}}')"; exit 2; }
fails=0
for dir in 0 1; do
    S=${N[$dir]}; P=${N[$((1 - dir))]}
    T="mxfs/coord/brokercheck/$(date -u +%s%N)"
    M="from-$P-$RANDOM"
    out=$(mktemp)
    # subscriber: one message, at most 12 s, started in the background on S
    timeout 30 $SSH "$S" "timeout 12 mosquitto_sub -h $B -t $T -C 1; echo SUBRC=\$?" > "$out" 2>/dev/null < /dev/null &
    sp=$!
    sleep 2
    prc=$(timeout 20 $SSH "$P" "timeout 8 mosquitto_pub -h $B -t $T -m $M -q 1; echo PUBRC=\$?" 2>/dev/null < /dev/null | grep -ao 'PUBRC=[0-9]*')
    wait "$sp"
    got=$(grep -av '^SUBRC=' "$out" | grep -av '^Unauthorized\|^Warning:' | head -1)
    src=$(grep -ao 'SUBRC=[0-9]*' "$out" | head -1)
    rm -f "$out"
    if [ "$got" = "$M" ]; then
        echo "  PASS $P -> $S through $B: received [$got] ($prc $src)"
    else
        echo "  FAIL $P -> $S through $B: received [${got:-nothing}] want [$M] (${prc:-PUBRC=none} ${src:-SUBRC=none})"
        fails=$((fails + 1))
    fi
done
if [ "$fails" = 0 ]; then echo "RESULT: PASS broker=$B nodes=${N[0]},${N[1]} directions=2"; exit 0; fi
echo "RESULT: FAIL broker=$B nodes=${N[0]},${N[1]} failed_directions=$fails"; exit 1
