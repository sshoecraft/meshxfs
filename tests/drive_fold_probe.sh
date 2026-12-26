#!/bin/bash
# drive_fold_probe.sh — how long after a write burst the v-sata bench drive (Samsung 870 EVO)
# starts moving the burst out of its SLC cache, and how fast: bench/cmpbench/drivefold.py over
# the LUN's backing image, with the bench's own guards.
#
#   tests/drive_fold_probe.sh <offset_gib> <size_mib> <gap_s>[,<gap_s>...] [stride_kib]
#
# Takes the bench lock and refuses while a VM runs or any initiator is logged in to the sata LUN:
# the probe overwrites the region it writes (every bench run formats the LUN anyway).
set -u
REPO="$(cd "$(dirname "$(readlink -f "$0")")/.." && pwd)"
CB="$REPO/bench/cmpbench"
[ $# -ge 3 ] || { sed -n '2,10p' "$0"; exit 2; }
IMG=$(head -1 /sys/kernel/scst_tgt/devices/cmpsata/filename) || { echo "PROBE_FAIL no cmpsata device"; exit 1; }
TGT=iqn.2026-10.local.mxfs:cmpbench-sata
vms=$(timeout 30 virsh -c qemu:///system list --name | grep -v '^$')
[ -z "$vms" ] || { echo "PROBE_FAIL VMs are running: $(echo $vms)"; exit 1; }
# A guest switched off with a destroy never logs out, and the target keeps its session until the
# connection times out; with no VM running such a session can send nothing.  Any other session is
# a live initiator.
live=""
for s in $(ls "/sys/kernel/scst_tgt/targets/iscsi/$TGT/sessions/" 2>/dev/null); do
    g=$(echo "$s" | sed -n 's/.*:\(test[0-9]*\)-.*/\1/p')
    [ -n "$g" ] && [ "$(timeout 30 virsh -c qemu:///system domstate "$g" 2>/dev/null | head -1)" = "shut off" ] && continue
    live="$live $s"
done
[ -z "$live" ] || { echo "PROBE_FAIL initiators are logged in on $TGT:$live"; exit 1; }
. "$REPO/tests/lib/runlock.sh"
runlock_take /tmp/mxfs_res.clyde.lock exclusive "drive_fold_probe" 0 \
    || { echo "PROBE_FAIL a bench is running: $(runlock_holder /tmp/mxfs_res.clyde.lock)"; exit 1; }
echo "PROBE image=$IMG $(date -u +%FT%TZ)"
python3 "$CB/drivefold.py" "$IMG" "$@"
