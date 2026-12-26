#!/bin/bash
# host_reach_sampler.sh — time, every few seconds, the two things every ssh the
# rig harnesses make from this host does first: resolve a node's name
# (tools/mxfs_sshpass.sh runs `getent ahostsv4 <name>` before ssh) and open a
# TCP connection to its port 22.  One line per sample, so a window in which the
# host's ssh calls never reached any guest (scripts/lab_power.sh reporting a
# booted guest NOT UP, a prep's ssh calls arriving nowhere for minutes) can be
# divided into "the name did not resolve" and "the connection did not open".
#
# Usage: tools/host_reach_sampler.sh <out-file> <node>...
#   INTERVAL_S (default 5)    seconds between samples
#   DURATION_S (default 21600) the sampler exits after this long
# Each line: <utc iso> <node> resolve_ms=<ms> rc=<rc> addr=<addr> connect_ms=<ms> rc=<rc>
# A step is bounded at 10 s (resolve) and 10 s (connect); rc 124 is a timeout.
set -u
OUT="${1:?usage: host_reach_sampler.sh <out-file> <node>...}"
shift
[ "$#" -gt 0 ] || { echo "usage: host_reach_sampler.sh <out-file> <node>..."; exit 2; }
INTERVAL_S="${INTERVAL_S:-5}"
DURATION_S="${DURATION_S:-21600}"
DOMAIN="${DOMAIN:-vm.localdomain}"
end=$(( SECONDS + DURATION_S ))
ms() { date +%s%3N; }
while [ "$SECONDS" -lt "$end" ]; do
    for n in "$@"; do
        t0=$(ms)
        addr=$(timeout 10 getent ahostsv4 "$n.$DOMAIN" 2>/dev/null | awk 'NR==1{print $1}')
        rrc=$?
        t1=$(ms)
        crc=-1
        t2=$t1
        if [ -n "$addr" ]; then
            timeout 10 bash -c 'exec 3<>/dev/tcp/$0/22' "$addr" 2>/dev/null
            crc=$?
            t2=$(ms)
        fi
        echo "$(date -u +%FT%T.%3NZ) $n resolve_ms=$((t1 - t0)) rc=$rrc addr=${addr:--} connect_ms=$((t2 - t1)) rc=$crc"
    done >> "$OUT"
    sleep "$INTERVAL_S"
done
