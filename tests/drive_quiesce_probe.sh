#!/bin/bash
# drive_quiesce_probe.sh — how long does the bench drive stay busy after a write burst?
#
# After heavy writes the Samsung 870 EVO under /mxfs keeps working inside (its write cache
# draining, garbage collection), and reads during that time run slow with ~260 ms stalls:
# seq_read through the bench LUN fell from 540 MiB/s to 435-488 for at least six minutes after
# two 60 s seq_write runs (platform_qual.sh lun, 2026-10-30).  A workload that follows a
# write-heavy one would measure that, not the filesystem.  This measures the recovery while the
# drive is left alone: an optional burst, then every <every> seconds a light probe — 5 s of
# 4 KiB reads at queue depth 1 over the bench image, from clyde — printing its p99 and max
# latency, until the p99 has stayed under <quiet_us> for 3 probes in a row or <max_s> passes.
#
#   tests/drive_quiesce_probe.sh <image> <burst_gib> <max_s> [every_s] [quiet_us]
#
# <image> must be the cmpsata or cmpnvme backing file; the burst writes <burst_gib> GiB in all
# over the image's first 2 GiB, in place (O_DIRECT, the file is fully allocated, nothing is
# created); the probe reads GiB 4-12, which the burst never touches.
# host_load_lock: self
# The host-wide load lock (tests/lib/host_load_lock.sh): EXCLUSIVE for the whole run (it writes and probes the drive
# under every pool LUN), so it never runs beside another lane's lap.  HOSTLOAD_LOCK=0: the control.
if [ "${HOSTLOAD_LOCK_SELF:-}" != "$0" ]; then
    exec "$(dirname "$0")/lib/host_load_lock.sh" with exclusive "$(basename "$0") $*" "$0" "$@"
fi

set -u
IMG="${1:?image}"; BURST="${2:?burst GiB (0 = none)}"; MAX="${3:?max seconds}"
EVERY="${4:-15}"; QUIET="${5:-5000}"
case "$IMG" in /mxfs/cmpbench/cmpbench_sata.img|/home/steve/cmpbench/cmpbench_nvme.img) ;; *)
    echo "QUIESCE_FAIL: $IMG is not a bench image"; exit 2 ;; esac
[ $(( $(stat -c '%b*%B' "$IMG") )) -ge "$(stat -c %s "$IMG")" ] || { echo "QUIESCE_FAIL: $IMG is not fully allocated"; exit 2; }

if [ "$BURST" -gt 0 ]; then
    t0=$(date +%s)
    # the bench's own shape: the same 2 GiB region overwritten again and again
    fio --name=burst --filename="$IMG" --allow_file_create=0 --offset=0 --size=2g --loops=$(( (BURST + 1) / 2 )) --rw=write --bs=1m \
        --direct=1 --ioengine=libaio --iodepth=32 --output-format=terse --terse-version=3 > /dev/null || { echo "QUIESCE_FAIL: burst"; exit 1; }
    echo "burst ${BURST} GiB written in $(( $(date +%s) - t0 )) s, ended $(date -u +%T)"
fi

start=$(date +%s); quiet=0
while :; do
    el=$(( $(date +%s) - start ))
    r=$(fio --name=probe --filename="$IMG" --allow_file_create=0 --offset=4g --size=8g --rw=randread --bs=4k \
            --direct=1 --ioengine=psync --iodepth=1 --time_based --runtime=5 --percentile_list=99 \
            --output-format=json 2>/dev/null | python3 -c "import json,sys; j=json.load(sys.stdin)['jobs'][0]['read']; print('%d %d %d' % (j['iops'], j['clat_ns']['percentile']['99.000000']/1000, j['clat_ns']['max']/1000))")
    read -r iops p99 mx <<<"$r"
    echo "t=+${el}s iops=$iops p99_us=$p99 max_us=$mx"
    if [ "${p99:-999999}" -lt "$QUIET" ]; then quiet=$((quiet + 1)); else quiet=0; fi
    [ "$quiet" -ge 3 ] && { echo "QUIET after ${el}s (p99 < ${QUIET} us on 3 probes in a row)"; exit 0; }
    [ "$el" -ge "$MAX" ] && { echo "NOT_QUIET within ${MAX}s"; exit 1; }
    sleep "$EVERY"
done
