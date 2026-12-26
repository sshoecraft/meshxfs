#!/bin/bash
# Times single-sector O_DIRECT reads of a shared LUN from one node while a
# workload runs, alternating between sectors given on the command line, so a
# stall that only one LBA range suffers (the disklock heartbeat slots) can be
# told from one every small read suffers.  Runs on the node; read-only.
#
#   tests/slot_read_latency_probe.sh <device> <seconds> <sector>...
#
# Waits up to 300 s for <device> to appear (the LUN is attached by the
# workload's own bring-up), then prints one line per read:
#   PROBE <epoch.ms> sector=<s> ms=<latency> rc=<dd rc>
# Each read is bounded at 60 s, so a read that never returns still prints.

set -u
DEV="$1"; DUR="$2"; shift 2
SECTORS=("$@")
for i in $(seq 300); do [ -b "$DEV" ] && break; sleep 1; done
[ -b "$DEV" ] || { echo "PROBE_FAIL: $DEV did not appear"; exit 1; }
echo "PROBE_START dev=$DEV real=$(readlink -f "$DEV") sectors=${SECTORS[*]} dur=${DUR}s"
end=$(( $(date +%s) + DUR ))
while [ "$(date +%s)" -lt "$end" ]; do
    for s in "${SECTORS[@]}"; do
        t0=$(date +%s%N)
        timeout 60 dd if="$DEV" of=/dev/null bs=512 count=1 skip="$s" iflag=direct status=none
        rc=$?
        t1=$(date +%s%N)
        echo "PROBE $(( t0 / 1000000 )) sector=$s ms=$(( (t1 - t0) / 1000000 )) rc=$rc"
    done
    sleep 0.5
done
echo "PROBE_END"
