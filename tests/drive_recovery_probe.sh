#!/bin/bash
# drive_recovery_probe.sh — how long the drive under the v-sata bench LUN (the Samsung 870 EVO)
# takes to answer reads at its idle latency again after a write burst shaped like a workload's.
#
#   tests/drive_recovery_probe.sh <seq|rand> <amount> <probe_s> [region_gib=16]
#     seq:  <amount> GiB of 1 MiB direct writes from the start of the image (fio-shared-*'s prepare
#           writes 16 GiB)
#     rand: <amount> seconds of 4 KiB random direct writes at QD32 over the first region_gib
#           (fio-shared-overlap's measured phase writes ~10 GB in 70 s)
#
# Takes the bench lock and refuses while any initiator is logged in to the sata LUN: the burst
# overwrites the LUN's contents (every bench run formats the LUN anyway).  Probes the drive's QD1
# read latency over the whole image for 20 s first (the baseline), writes the burst, then probes
# for probe_s seconds, one line a second (bench/cmpbench/drivesettle.py probe, which only reads).
# Every line is prefixed with the phase: BASE, BURST (the write's own fio summary), AFTER t=<s>.
# host_load_lock: self
# The host-wide load lock (tests/lib/host_load_lock.sh): EXCLUSIVE for the whole run (its burst writes the drive under
# every pool LUN), so it never runs beside another lane's lap.  HOSTLOAD_LOCK=0: the control.
if [ "${HOSTLOAD_LOCK_SELF:-}" != "$0" ]; then
    exec "$(dirname "$(readlink -f "$0")")/lib/host_load_lock.sh" with exclusive "$(basename "$0") $*" "$0" "$@"
fi
set -u
REPO="$(cd "$(dirname "$(readlink -f "$0")")/.." && pwd)"
CB="$REPO/bench/cmpbench"
KIND="${1:?seq|rand}"; AMOUNT="${2:?amount}"; PROBE_S="${3:?probe_s}"; REGION_GIB="${4:-16}"
IMG=$(head -1 /sys/kernel/scst_tgt/devices/cmpsata/filename) || { echo "PROBE_FAIL no cmpsata device"; exit 1; }
TGT=iqn.2026-10.local.mxfs:cmpbench-sata
s=$(ls "/sys/kernel/scst_tgt/targets/iscsi/$TGT/sessions/" 2>/dev/null)
[ -z "$s" ] || { echo "PROBE_FAIL initiators are logged in on $TGT: $(echo $s)"; exit 1; }
. "$REPO/tests/lib/runlock.sh"
runlock_take /tmp/mxfs_res.clyde.lock exclusive "drive_recovery_probe $KIND $AMOUNT" 0 \
    || { echo "PROBE_FAIL a bench is running: $(runlock_holder /tmp/mxfs_res.clyde.lock)"; exit 1; }

python3 "$CB/drivesettle.py" probe "$IMG" 1 20 | sed 's/^/BASE /'
case "$KIND" in
    seq)  args=(--rw=write --bs=1m --size="${AMOUNT}g") ;;
    rand) args=(--rw=randwrite --bs=4k --size="${REGION_GIB}g" --time_based --runtime="$AMOUNT" --randrepeat=1) ;;
    *) echo "PROBE_FAIL kind is seq or rand"; exit 2 ;;
esac
t0=$(date +%s.%N)
fio --name=burst --filename="$IMG" --allow_file_create=0 --offset=0 --ioengine=libaio --iodepth=32 \
    --direct=1 "${args[@]}" --output-format=terse --terse-version=3 2>&1 \
    | awk -F';' 'NF > 57 {printf "BURST write_kib=%s write_bw_kibs=%s write_iops=%s write_clat_mean_us=%.0f\n", $47, $48, $49, $57}'
t1=$(date +%s.%N)
echo "BURST_WALL $(awk -v a="$t0" -v b="$t1" 'BEGIN {printf "%.1f s", b - a}')"
python3 "$CB/drivesettle.py" probe "$IMG" 1 "$PROBE_S" \
    | awk -v t1="$t1" '{printf "AFTER t=%.0f %s\n", $1 - t1, $0}'
