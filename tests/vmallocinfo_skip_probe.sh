#!/bin/bash
# tests/vmallocinfo_skip_probe.sh — does a read of /proc/vmallocinfo miss an allocation that is mapped
# the whole time?
#
# harness/node/modload.sh decides a module has given its init sections back, and first that it can see
# the module at all, by looking its addresses up in /proc/vmallocinfo (settle(): the module's .text must
# be found inside an allocation, or the loader prints MODLOAD_FAIL '<module>: its code is not found in
# /proc/vmallocinfo' and stops).  On kernels before 6.9 that file is a seq_file over vmap_area_list
# restarted BY INDEX at every read(): seq_file hands out one page per read() call, and each call takes the
# lock again and walks to the n-th entry.  An allocation freed between two of a reader's read() calls,
# anywhere below the reader's position, moves every later entry down by one, so the entry at the
# boundary is never printed.  Module allocations sit at the top of the address space, at the end of the
# list, so every vfree in the vmalloc area during a read can hide one of them.
#
# This reads the file the way modload.sh's mapped() does (awk over the whole file, one membership test
# per read) N times and counts the reads in which an allocation that stays mapped throughout is absent.
# A miss on any read is the skip; a run with no miss says nothing about it unless something freed
# vmalloc memory during the reads (the churn counts are printed so that can be told).
#
#   tests/vmallocinfo_skip_probe.sh [reads] [module]    as root on the host or a guest.  [module]
#       (default: the loaded module with the highest .text address) must stay loaded during the run.
#   CHURN_MOD=<module>  also load and unload <module> in a loop while reading (a guest only: it must be
#       a module nothing uses), so frees happen during the reads.
#
# Prints: 'VMI_PROBE module=<m> text=<addr> reads=<n> misses=<k> lines_min=<a> lines_max=<b>
#          churn_cycles=<c>' and exits 0, or 2 when the probe cannot run.
set -u
READS=${1:-2000}
MOD=${2:-}
[ "$(id -u)" = 0 ] || { echo "VMI_PROBE_FAIL needs root"; exit 2; }
[ -r /proc/vmallocinfo ] || { echo "VMI_PROBE_FAIL /proc/vmallocinfo is not readable"; exit 2; }
if [ -z "$MOD" ]; then
    MOD=$(for m in /sys/module/*/sections/.text; do
              n=${m#/sys/module/}; n=${n%%/*}
              echo "$(cat "$m" 2>/dev/null) $n"
          done | sort | tail -1 | awk '{print $2}')
fi
TEXT=$(cat /sys/module/"$MOD"/sections/.text 2>/dev/null)
case "$TEXT" in
    0x0000000000000000|"") echo "VMI_PROBE_FAIL /sys/module/$MOD/sections/.text gives no real address ('$TEXT', kptr_restrict=$(cat /proc/sys/kernel/kptr_restrict))"; exit 2 ;;
esac
CHURN=0
if [ -n "${CHURN_MOD:-}" ]; then
    cnt=$(mktemp)
    ( i=0; while :; do modprobe -q "$CHURN_MOD" && modprobe -q -r "$CHURN_MOD"; i=$((i + 1)); echo "$i" > "$cnt"; done ) &
    CHURN=$!
    trap 'kill "$CHURN" 2>/dev/null; wait "$CHURN" 2>/dev/null; modprobe -q -r "$CHURN_MOD" 2>/dev/null; rm -f "$cnt"' EXIT
fi
miss=0 lmin=0 lmax=0
for ((r = 0; r < READS; r++)); do
    # the same test as modload.sh mapped(): string comparison of 'x'-prefixed 16-digit addresses
    out=$(awk -v k="x$TEXT" '{ n++; split($1, a, "-"); if (("x" a[1]) <= k && k < ("x" a[2])) f = 1 }
                            END { print (f ? 1 : 0), n }' /proc/vmallocinfo)
    set -- $out
    [ "$1" = 1 ] || miss=$((miss + 1))
    [ "$lmin" = 0 ] || [ "$2" -lt "$lmin" ] && lmin=$2
    [ "$2" -gt "$lmax" ] && lmax=$2
done
cycles=0
[ -n "${CHURN_MOD:-}" ] && cycles=$(cat "$cnt" 2>/dev/null || echo 0)
echo "VMI_PROBE module=$MOD text=$TEXT reads=$READS misses=$miss lines_min=$lmin lines_max=$lmax churn_cycles=$cycles kernel=$(uname -r)"
exit 0
