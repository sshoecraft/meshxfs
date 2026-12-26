#!/bin/bash
# tests/vm_release_lap.sh — do a lap queue's nodes stay up for the queue?
# (D-LAP-QUEUE-LAP-NODES-SHUT-OFF-MID-LAP-BY-ITS-PREPS-DEFERRED-VM-RELEASE)
#
# THE HAZARD.  A group run.sh queues tools/vm_pool.sh release for its nodes as
# it starts, and once that run.sh has exited and no node lock or vmhold names
# the nodes for the release's grace (600 s), the release shuts them off.  Most
# laps hold no VM of their own, so a lap that ran past the grace after its own
# prep lost both nodes mid-lap (lapq_jmb1, 2026-11-04: test1 and test2 shut down
# at 16:08:44-51Z, 15:57:43Z + 600 s + the release's 30 s poll).  The fix:
# tests/lap_queue.sh names itself in MXFS_VMHOLD_PID, and run.sh's release
# waits for that pid instead of its own, so the grace starts when the queue
# ends.  LAPQ_VMHOLD=0 in the queue's environment is the control.
#
# THE LAP.  Run by tests/lap_queue.sh right after a run.sh prep of GROUP, it
# holds no VM, as most laps do, and samples every domain of GROUP (virsh
# domstate) every STEP_S seconds for WATCH_S seconds, past the grace.  It names
# the release the prep queued (the prep's own '--- VM release:' line, from the
# newest board run log of GROUP) and grades:
#   EXPECT=up    (a queue with the fix) every sample of every domain running
#   EXPECT=down  (LAPQ_VMHOLD=0, the control) a domain left running state
#                after the grace had passed
# EXPOSED only when the watch lasted past the grace after the prep's exit.
#
# Derived bound: WATCH_S (default 720 = the 600 s grace + 4 of the release's
# 30 s polls) + one virsh round per sample (<=20 s each, already inside the
# step) + 30 s to read the prep's log = WATCH_S + 30; the caller bound is
# WATCH_S + 60.  A timeout IS a failure.
#
# Usage: EXPECT=up|down PREP_LOG=<the prep's console> [WATCH_S=720] [STEP_S=30]
#            tests/vm_release_lap.sh <label> <group>
# Exit 0 = the expectation met, 1 = not met, 2 = ABORT.
set -u
LABEL=${1:?label}; GROUP=${2:?group}
EXPECT=${EXPECT:-}
case "$EXPECT" in up|down) ;; *) echo "RESULT: ABORT label=$LABEL stage=args (EXPECT must be up or down, got '$EXPECT')"; exit 2 ;; esac
WATCH_S=${WATCH_S:-720}; STEP_S=${STEP_S:-30}
GRACE_S=600
cd "$(dirname "$0")/.." || exit 2
VIRSH="sudo virsh -c qemu:///system"
NODES=$(tools/mxfs_lab.sh group "$GROUP")
[ -n "$NODES" ] || { echo "RESULT: ABORT label=$LABEL stage=group (group $GROUP has no nodes)"; exit 2; }
OUT=/mxfs/evidence/$(date -u +%Y%m%dT%H%M%SZ)_vmrelease_$LABEL
mkdir -p "$OUT"
t0=$(date +%s)
echo "=== vm_release label=$LABEL group=$GROUP nodes=[$NODES] expect=$EXPECT watch_s=$WATCH_S step_s=$STEP_S MXFS_VMHOLD_PID=${MXFS_VMHOLD_PID:-unset} out=$OUT $(date -u +%FT%TZ) ==="

# the prep this lap follows: its release line and when that run.sh exited
# (its console's last write).  Under tests/lap_queue.sh the prep's output is
# the queue's console for that lap: PREP_LOG names it.
plog=${PREP_LOG:-}
[ -r "$plog" ] || { echo "RESULT: ABORT label=$LABEL stage=args (PREP_LOG must name the prep's console, got '${plog}')"; exit 2; }
rel=$(grep -a '^--- VM release:' "$plog" 2>/dev/null | tail -1)
pend=$(stat -c %Y "$plog" 2>/dev/null)
echo "  prep log: ${plog:-none} (last written $( [ -n "$pend" ] && date -u -d "@$pend" +%T || echo '?')Z)"
[ -n "$rel" ] || rel="none: the prep console has no VM release line"
echo "  $rel"

fails=0
first_off=""
n=0
while [ $(( $(date +%s) - t0 )) -lt "$WATCH_S" ]; do
    n=$((n + 1))
    line="SAMPLE $n +$(( $(date +%s) - t0 ))s $(date -u +%T)Z"
    for v in $NODES; do
        st=$(timeout 20 $VIRSH domstate "$v" 2>/dev/null | head -1 | tr ' ' '_')
        line="$line $v=${st:-unknown}"
        if [ "${st:-unknown}" != running ] && [ -z "$first_off" ]; then
            first_off="$v=${st:-unknown} at +$(( $(date +%s) - t0 ))s ($(date -u +%T)Z)"
        fi
    done
    echo "  $line" | tee -a "$OUT/samples.txt"
    sleep "$STEP_S"
done
since_prep=$(( $(date +%s) - ${pend:-$t0} ))
echo "  MEASURED samples=$n watched_s=$(( $(date +%s) - t0 )) since_prep_exit_s=$since_prep first_not_running=${first_off:-none}"
if [ "$since_prep" -le "$GRACE_S" ]; then
    echo "RESULT: ABORT label=$LABEL stage=exposure (the watch ended ${since_prep} s after the prep's exit, inside the ${GRACE_S} s grace) evidence=$OUT"
    exit 2
fi
if [ "$EXPECT" = up ]; then
    if [ -z "$first_off" ]; then echo "  PASS every domain of $GROUP running in every sample"; else echo "  FAIL a domain left running: $first_off"; fails=$((fails + 1)); fi
else
    if [ -n "$first_off" ]; then echo "  PASS (control) a domain left running after the grace: $first_off"; else echo "  FAIL (control) every domain stayed running past the grace"; fails=$((fails + 1)); fi
fi
echo "RESULT: $([ "$fails" = 0 ] && echo PASS || echo FAIL) label=$LABEL group=$GROUP expect=$EXPECT samples=$n since_prep_exit_s=$since_prep first_not_running=${first_off:-none} vmhold_pid=${MXFS_VMHOLD_PID:-unset} release=[${rel#--- VM release: }] evidence=$OUT"
[ "$fails" = 0 ]
