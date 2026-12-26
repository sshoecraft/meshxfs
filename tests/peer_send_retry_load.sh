#!/bin/bash
# peer_send_retry_load.sh <dir> <node> <seconds> — the node side of tests/peer_send_retry_lap.sh.
#
# Creates, lists and removes files in one directory both nodes of the pair work
# in at once, so every create needs the directory's lock back from the other node
# and lock messages flow both ways on the lock network for the whole run.  Keeps
# the directory small (each node removes its file from three operations back).
#
# Prints one line:
#   PSRLOAD <node> ops=<loops> errors=<failed operations> slowest_ms=<longest loop> first_err=<op:loop|->
set -u
D=${1:?dir}; N=${2:?node}; S=${3:?seconds}
mkdir -p "$D" 2>/dev/null
i=0; e=0; slow=0; first=-
tend=$(( ${EPOCHREALTIME%.*} + S ))
while [ "${EPOCHREALTIME%.*}" -lt "$tend" ]; do
    i=$((i + 1))
    t0=${EPOCHREALTIME/./}
    if ! echo x > "$D/f.$N.$i" 2>/dev/null; then
        e=$((e + 1)); [ "$first" = - ] && first="create:$i"
    fi
    if ! ls "$D" > /dev/null 2>&1; then
        e=$((e + 1)); [ "$first" = - ] && first="list:$i"
    fi
    if [ "$i" -gt 3 ] && ! rm -f "$D/f.$N.$((i - 3))" 2>/dev/null; then
        e=$((e + 1)); [ "$first" = - ] && first="rm:$i"
    fi
    dt=$(( (${EPOCHREALTIME/./} - t0) / 1000 ))
    [ "$dt" -gt "$slow" ] && slow=$dt
done
echo "PSRLOAD $N ops=$i errors=$e slowest_ms=$slow first_err=$first"
