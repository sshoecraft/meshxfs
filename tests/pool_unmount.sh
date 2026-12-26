#!/bin/bash
# tests/pool_unmount.sh — unmount MXFS and unload the module on each node of a
# lap queue's pool, for a lap that swaps in a module of its own after a run.sh
# prep (which leaves the volume mounted and the module loaded).
#
# WHY.  tests/fourkn_merge_disk_load_ab.sh (through tests/fourkn_merge_2node.sh)
# rmmods and insmods its own build; queued after './run.sh <config> --pool
# prep_cluster' (which binds the pool LUN the lap needs), every lap of lapq_vrq4
# aborted at once: 'rmmod: ERROR: Module mxfs is in use' / 'insmod: ... File
# exists' (2026-11-09).  The prep is still the way the pool binds the LUN; this
# is the step between it and such a lap.
#
# Each node in turn: 'timeout 30 umount /mnt/shared' when it is mounted, then
# 'timeout 20 rmmod mxfs' when the module is loaded, each bounded (a umount that
# hangs is a finding, never retried here).  The bounds: an idle 2-node unmount
# takes a few seconds (the last member's ~7 s measured in join_during_takeover's
# log); rmmod well under one.
#
# Usage: MXFS_NODE_LIST=<n1,n2,...> tests/pool_unmount.sh   (a lap queue sets it)
# Prints one line per node: node=<n> mounted_before=<0|1> umount_rc=<rc|-> rmmod_rc=<rc|-> loaded_after=<0|1>
# Exit 0 when every node ends unmounted with the module out, 1 otherwise.
set -u
cd "$(dirname "$0")/.." || exit 1
NL=${MXFS_NODE_LIST:?MXFS_NODE_LIST: the pool nodes (a lap queue with #@pool N sets it)}
SSH=tools/mxfs_sshpass.sh
bad=0
for n in ${NL//,/ }; do
    out=$(timeout 70 "$SSH" "$n" "m=0; grep -q ' /mnt/shared mxfs ' /proc/mounts && m=1; urc=-; if [ \$m = 1 ]; then timeout 30 umount /mnt/shared; urc=\$?; fi; rrc=-; if [ -d /sys/module/mxfs ]; then timeout 20 rmmod mxfs; rrc=\$?; fi; l=0; [ -d /sys/module/mxfs ] && l=1; echo \"POOLUMOUNT mounted_before=\$m umount_rc=\$urc rmmod_rc=\$rrc loaded_after=\$l\"" 2>/dev/null | grep -a '^POOLUMOUNT')
    if [ -z "$out" ]; then
        echo "node=$n no answer (ssh or a bounded step did not return)"
        bad=1
        continue
    fi
    echo "node=$n ${out#POOLUMOUNT }"
    case $out in *loaded_after=0*) ;; *) bad=1 ;; esac
done
[ "$bad" = 0 ] && echo "RESULT: PASS nodes=[$NL] unmounted, module out" || echo "RESULT: FAIL nodes=[$NL]"
exit "$bad"
