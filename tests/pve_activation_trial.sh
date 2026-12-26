#!/bin/bash
# pve_activation_trial.sh — one trial of tests/pve_plugin_activation_race.sh,
# run on the Proxmox host itself: the storage fully unmounted, N activations of
# it started at once ('pvesm status --storage <store>', which activates every
# storage it reports), all waited for, then the mxfs mounts on its path counted
# and taken down one at a time.
#
# Usage (on the host): bash pve_activation_trial.sh <store> <path> <n>
# Prints, in order:
#   BEFORE <mxfs mounts on the path before the trial>
#   TRIALRES mounts=<after> rcs=<each activation's exit, in start order>
#            status=<the storage's status column each activation printed: active, inactive, or
#            none when its output held no line for the storage> ms=<wall>
#   ERR <j>: <the last lines an activation wrote to stderr>   (any that wrote some)
#   UMOUNTS <umounts that succeeded> left=<mxfs mounts still on the path>
# Each activation is bounded at 55 s: one mount of an idle one-node volume takes
# ~5 s, and a serialized activation waits for the one ahead of it.  An
# activation the bound killed reports 124.
set -u
S=${1:?store} P=${2:?path} N=${3:?n}
cnt() { grep -c " $P mxfs " /proc/mounts; }
for k in $(seq 1 $((N + 2))); do
    [ "$(cnt)" -gt 0 ] || break
    timeout 10 umount "$P"
done
echo "BEFORE $(cnt)"
t0=$(date +%s%3N)
for j in $(seq 1 "$N"); do
    ( timeout 55 pvesm status --storage "$S" > "/tmp/actrace.$j.out" 2> "/tmp/actrace.$j.err"
      echo $? > "/tmp/actrace.$j.rc" ) &
done
wait
rcs=""; st=""
for j in $(seq 1 "$N"); do
    rcs="$rcs${rcs:+,}$(cat "/tmp/actrace.$j.rc" 2>/dev/null || echo none)"
    # pvesm status columns: Name Type Status Total Used Available %
    s=$(awk -v s="$S" '$1 == s {print $3; exit}' "/tmp/actrace.$j.out" 2>/dev/null)
    st="$st${st:+,}${s:-none}"
done
echo "TRIALRES mounts=$(cnt) rcs=$rcs status=$st ms=$(( $(date +%s%3N) - t0 ))"
for j in $(seq 1 "$N"); do
    [ -s "/tmp/actrace.$j.err" ] && echo "ERR $j: $(tail -2 "/tmp/actrace.$j.err" | tr '\n' ' ')"
done
u=0
for k in $(seq 1 $((N + 2))); do
    [ "$(cnt)" -gt 0 ] || break
    timeout 10 umount "$P" && u=$((u + 1))
done
echo "UMOUNTS $u left=$(cnt)"
