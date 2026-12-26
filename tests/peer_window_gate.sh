#!/bin/bash
# peer_window_gate.sh -- a lap-queue line that holds the rig chain for another session's runs.
#
# The defect session drives the rig through one serial chain of lap queues
# (tests/lap_queue_chain.sh), each queue starting the moment the one before it
# writes QUEUE DONE, so there is never a gap another session could use: a
# workload that needs clyde to itself (the benchmark session's v-sata integrity
# rows: no VM running but their own nodes, the run lock exclusive) could only
# start by colliding with a lap.  This line is a gap in the chain that is
# handed over and handed back explicitly.  It holds nothing itself (no VM, no
# lock): it only keeps the queue that follows from starting.
#
#   1. The gate opens: it prints GATE OPEN and waits up to TAKE_S for <base>.taken.
#   2. Nobody takes it within TAKE_S: RESULT: PASS untaken; the chain goes on.
#   3. Taken (the other session writes <base>.taken before its first run): the gate
#      waits up to BOUND_S from the take for <base>.release, which the other
#      session writes after its last run has ended and its VMs are off.
#   4. Released: RESULT: PASS released, with both files' contents, and the chain
#      goes on.  Not released by BOUND_S: RESULT: FAIL, and the chain goes on --
#      the queue that follows then meets whatever still holds the rig (its own
#      run.sh lines wait MXFS_CONFIG_LOCK_WAIT_S for the run lock and fail past it).
#
# Usage: tests/peer_window_gate.sh <base> <take_s> <bound_s>
#   <base>    path prefix of the hand-over files, e.g. /mxfs/evidence/gate_intw1
#   <take_s>  how long the window waits to be taken
#   <bound_s> how long a taken window may stay held, from the take
# The queue line's own bound must be at least take_s + bound_s + 60.
# Exit: 0 released or untaken, 1 held past its bound, 2 usage.
set -u
BASE=${1:?base}; TAKE_S=${2:?take_s}; BOUND_S=${3:?bound_s}
case "$TAKE_S$BOUND_S" in *[!0-9]*) echo "usage: take_s and bound_s are seconds"; exit 2 ;; esac
TAKEN="$BASE.taken"; REL="$BASE.release"
now() { date -u +%FT%TZ; }
t0=$(date +%s)
echo "GATE OPEN $(now) base=$BASE take_s=$TAKE_S bound_s=$BOUND_S -- write $TAKEN before the first run and $REL after the last"
while [ ! -e "$TAKEN" ]; do
    if [ $(( $(date +%s) - t0 )) -ge "$TAKE_S" ]; then
        echo "RESULT: PASS untaken after ${TAKE_S}s $(now)"
        exit 0
    fi
    sleep 15
done
tt=$(date +%s)
echo "GATE TAKEN $(now) after $(( tt - t0 ))s: $(head -c 400 "$TAKEN" | tr '\n' ' ')"
while [ ! -e "$REL" ]; do
    if [ $(( $(date +%s) - tt )) -ge "$BOUND_S" ]; then
        echo "RESULT: FAIL held ${BOUND_S}s from the take without $REL $(now)"
        exit 1
    fi
    sleep 30
done
echo "RESULT: PASS released after $(( $(date +%s) - tt ))s held $(now): $(head -c 400 "$REL" | tr '\n' ' ')"
exit 0
