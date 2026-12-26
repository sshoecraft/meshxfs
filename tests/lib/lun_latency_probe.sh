#!/bin/bash
# tests/lib/lun_latency_probe.sh <device> <out> <interval_s> <stopfile> <max_s>
#
# Runs ON a rig node (from /src/mxfs over NFS); started detached by a lap, stopped by its stop file or at <max_s>.
# The LUN's per-I/O latency as this node sees it, the same instrument whatever filesystem is on the device, so a
# native-XFS arm and an MXFS arm on the same LUN can be compared
# (D-2TCP-NOINO-SOAK-OPS-STALL-OVER-30S-WITH-LOCK-TIMEOUTS-ON-THE-SHARED-DIR, lapq_nxm1).  It never writes the device.
#
#   B <epoch> ios=<n> await_ms=<x> inflight=<n> util_pct=<x>
#       every interval, from /sys/block/<dev>/stat: the I/Os the block layer completed in the interval (reads +
#       writes + flushes) and their mean latency (the delta of the read, write and flush milliseconds over the delta
#       of those completions), the in-flight count and the busy share.  await_ms is '-' in an interval that
#       completed nothing: an interval where I/O was in flight but none completed is itself the stall, and the
#       next completing interval carries its whole wait.  Passive: it measures exactly the I/O the filesystem issues.
#   R <epoch> rd_ms=<x> rc=<dd's exit status; a failed read is not a fast one>
#       every interval (its own loop, so a slow read never delays the B samples), one 4 KiB O_DIRECT read at a
#       random 4 KiB-aligned offset of the device.  Read-only, so safe under either format.  The LUN is a file on
#       the lab host, so a read can be answered from the host's page cache: the secondary figure.
#   LATP_START / LATP_END lines frame the file.
set -u
DEV=${1:?device}
OUT=${2:?output file}
INT=${3:-2}
STOP=${4:?stop file}
MAX=${5:-3600}
[ -b "$DEV" ] || { echo "LATP_ABORT not a block device: $DEV" >> "$OUT"; exit 2; }
d=$(basename "$(readlink -f "$DEV")")
S=/sys/block/$d/stat
[ -r "$S" ] || { echo "LATP_ABORT no $S for $DEV" >> "$OUT"; exit 2; }
sz=$(cat "/sys/block/$d/size" 2>/dev/null)
[ -n "$sz" ] && [ "$sz" -gt 8 ] || { echo "LATP_ABORT no size for $d" >> "$OUT"; exit 2; }
nblk=$(( sz / 8 ))
end=$(( $(date +%s) + MAX ))
running() { [ ! -e "$STOP" ] && [ "$(date +%s)" -lt "$end" ]; }
echo "LATP_START host=$(hostname) dev=$DEV sysdev=$d blocks4k=$nblk interval_s=$INT epoch=$(date +%s.%N)" >> "$OUT"
(
    n=0
    while running; do
        off=$(( ((RANDOM << 30) | (RANDOM << 15) | RANDOM) % nblk ))
        t0=$(date +%s%N)
        timeout 120 dd if="$DEV" of=/dev/null bs=4096 count=1 skip="$off" iflag=direct 2>/dev/null
        rc=$?
        t1=$(date +%s%N)
        echo "R ${t0:0:10}.${t0:10:3} rd_ms=$(( (t1 - t0) / 1000000 )) rc=$rc"
        n=$((n + 1))
        sleep "$INT"
    done
    echo "LATP_R_END reads=$n"
) >> "$OUT" 2>&1 &
# stat fields: 1 reads, 4 read ms, 5 writes, 8 write ms, 9 in flight, 10 io_ticks ms, 16 flushes, 17 flush ms
read -r -a p < "$S"
pt=$(date +%s%N)
n=0
while running; do
    sleep "$INT"
    read -r -a c < "$S"
    ct=$(date +%s%N)
    dios=$(( c[0] - p[0] + c[4] - p[4] + ${c[15]:-0} - ${p[15]:-0} ))
    dms=$(( c[3] - p[3] + c[7] - p[7] + ${c[16]:-0} - ${p[16]:-0} ))
    dt=$(( (ct - pt) / 1000000 ))
    aw=-
    [ "$dios" -gt 0 ] && aw=$(awk -v a="$dms" -v b="$dios" 'BEGIN {printf "%.1f", a / b}')
    ut=$(awk -v a="$(( c[9] - p[9] ))" -v b="$dt" 'BEGIN {printf "%.0f", (b > 0 ? 100 * a / b : 0)}')
    echo "B ${ct:0:10}.${ct:10:3} ios=$dios await_ms=$aw inflight=${c[8]} util_pct=$ut" >> "$OUT"
    p=("${c[@]}"); pt=$ct
    n=$((n + 1))
done
wait
echo "LATP_END samples=$n epoch=$(date +%s.%N)" >> "$OUT"
