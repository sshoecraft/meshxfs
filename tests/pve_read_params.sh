#!/bin/bash
# tests/pve_read_params.sh "<param> [<param>...]" [label]
#
# Reads MXFS module parameters (and the loaded srcversion) on each host of a Proxmox pair and prints one line per
# host, 'PVE_PARAMS host=<addr> srcversion=<s> <param>=<value> ...', plus 'RESULT: PASS hosts=<n>' when every host
# answered.  Read-only: it writes nothing on the hosts.
#
# WHY.  A pair lap's own harness reads what it grades; the counters a defect's verification needs afterwards (the
# depth of every inactivation, inactive_stack_min / inactive_deep, after a run of clean departures:
# D-PVE1-WENT-SILENT-2S-INTO-A-CLEAN-DEPARTURE-AND-DID-NOT-COME-BACK) are read here as one queue line, so the
# queue's log carries them.
#
# PVE_PAIR "<addr> <addr>" or <addr>,<addr> (default the physical pair, 192.168.1.80 192.168.1.81, as
# scripts/pve_pair_update.sh).  Each host is one ssh bounded at 30 s.
# Bound: 2 x 30 s = 60 s.
set -u
PARAMS=${1:?usage: $0 "<param> [<param>...]" [label]}
LABEL=${2:-}
cd "$(dirname "$0")/.." || exit 2
PAIR=${PVE_PAIR:-192.168.1.80 192.168.1.81}
n=0; ok=0
for h in ${PAIR//,/ }; do
    n=$((n + 1))
    line=$(timeout 30 tools/mxfs_sshpass.sh "$h" "cd /sys/module/mxfs/parameters 2>/dev/null || { echo NOMODULE; exit 3; }; echo srcversion=\$(cat /sys/module/mxfs/srcversion) \$(for p in $PARAMS; do echo \$p=\$(cat \$p 2>/dev/null || echo absent); done)" < /dev/null 2>/dev/null | grep -a 'srcversion=\|NOMODULE' | tail -1)
    if [ -n "$line" ] && [ "$line" != NOMODULE ]; then ok=$((ok + 1)); fi
    echo "PVE_PARAMS${LABEL:+ label=$LABEL} host=$h ${line:-no answer}"
done
if [ "$ok" = "$n" ]; then echo "RESULT: PASS hosts=$n"; exit 0; fi
echo "RESULT: FAIL $ok of $n hosts answered"; exit 1
