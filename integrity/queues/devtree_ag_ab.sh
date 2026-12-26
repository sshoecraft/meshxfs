#!/bin/bash
# integrity/queues/devtree_ag_ab.sh <package.deb> <wait-log> [arm...]
#
# arms, in the order given (default: fix ctl): fix, ctl (below), nospill = the fixes on except the
# per-node overflow AG (ag_spill_home=0), caw = the on-disk lock manager with the fixes on.
#
# The 16-node devtree row over the network lock manager, twice on one package: the AG lock-wait
# fixes on, then off (ag_restart_rotate=0 ag_bounded_queued=0 ag_spill_home=0), with the AG grant
# probes on in both.
# D-16TCP-DEVTREE-OVERWRITE-OPS-STALL-UP-TO-135S-IN-AG-LOCK-WAITS.
#
# PREDICTED: no operation past 30 s with the fixes on; the control stalls.  FALSIFIED if the first
# run has an operation past 30 s inside an AG wait, or the control has none.
#
# Waits for a QUEUE DONE or AB_DONE line in <wait-log> (whatever holds the rig VMs) before it starts.
# Results: ~/.local/state/mxfs/integrity/diag (never the release's results).
set -u
DEB=$(readlink -f "${1:?package}") WAITLOG=${2:?log of the lap queue to wait for}
shift 2
cd "$(dirname "$0")/../.." || exit 2
[ -f "$DEB" ] || { echo "AB_FAIL no package $DEB"; exit 2; }
until grep -qE '^(QUEUE DONE|AB_DONE)' "$WAITLOG"; do sleep 5; done
# a row refuses while any other VM runs (harness/row.sh clyde_quiet): the queue's guests power off
# after its last line, inside 90 s
for i in $(seq 24); do
    [ "$(timeout 30 virsh -c qemu:///system list --name | grep -c .)" = 0 ] && break
    sleep 5
done
export CMPBENCH_DEVTREE_SRC=/src/cmpbench_devtrees CMPBENCH_DEVTREES="TensorRT OrcaSlicer"
export CMPBENCH_MXFS_RELEASE=$(cat VERSION) CMPBENCH_MXFS_DEB=$DEB CMPBENCH_PLATFORM=rig
export INTEGRITY_RESULTS=$HOME/.local/state/mxfs/integrity/diag
export CMPBENCH_MXFS_PROBES="P12-AGREL-STAGES,P12-HANDOFF-TAIL,P-ALLOC-WALK-SLOW,P-ACQ-NOQUEUE-UNANSWERED,P-ACQ-ATTEMPT-SLOW,P-RREQ-NOQUEUE-SLOW,P270-AGRESTART,P-AGNB-MUTE-STATS,P-AG-SPILL-HOME"
rc=0
for arm in ${*:-fix ctl}; do
    row=mxfs-tcp; [ "$arm" = caw ] && row=mxfs-caw
    export CMPBENCH_MXFS_MODARGS="dbg_ag_grant_trace=1"
    [ "$arm" = ctl ] && CMPBENCH_MXFS_MODARGS+=" ag_restart_rotate=0 ag_bounded_queued=0 ag_spill_home=0"
    [ "$arm" = nospill ] && CMPBENCH_MXFS_MODARGS+=" ag_spill_home=0"
    echo "ARM $arm start $(date -u +%FT%TZ) modargs=[$CMPBENCH_MXFS_MODARGS]"
    scripts/clyde_preflight.sh && harness/luns.sh setup sata && integrity/suite.sh v-sata $row 16 devtree
    r=$?; [ "$r" = 0 ] || rc=1
    echo "ARM $arm rc=$r end $(date -u +%FT%TZ) results=$(ls -d "$INTEGRITY_RESULTS"/v-sata/$row/16n/* | tail -1)"
done
echo "AB_DONE rc=$rc"
