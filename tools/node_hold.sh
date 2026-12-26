#!/bin/bash
# tools/node_hold.sh <what> <node>[,<node>...] <command...>
#
# Runs <command> while holding each named node's run lock, the same
# /tmp/mxfs_node.<node>.lock that run.sh, harness/row.sh (the comparison
# benchmark and integrity rows) and tests/multi_mount.sh take for a node
# (tests/lib/runlock.sh runlock_nodes), for the command's whole life.
#
# Why.  The physical Proxmox pair (192.168.1.80, 192.168.1.81) is used both by
# the benchmark's pair tracks, which take those two locks, and by defect laps
# driven through tests/lap_queue.sh, whose pair scripts (pve_pair_update.sh,
# pve_depart_wall.sh, ...) take none.  A pair lap queue started under this
# holds the pair against a benchmark row for as long as it runs, and a
# benchmark row already holding it makes this refuse at once instead of two
# programs reformatting and remounting one DRBD device under each other.
#
# The locks are flock(2) on file descriptors this shell opens; exec hands them
# to <command>, so they are released when it exits, however it exits.
#
# Exit: 3 when a node is held by another run (its holder line is printed);
# otherwise <command>'s own exit.
set -u
WHAT=${1:?what}
NODES=${2:?node list}
shift 2
[ $# -ge 1 ] || { echo "usage: $0 <what> <node>[,<node>...] <command...>" >&2; exit 2; }
cd "$(dirname "$0")/.." || exit 2
. tests/lib/runlock.sh
# shellcheck disable=SC2086  # the comma list becomes the node words on purpose
runlock_nodes "$WHAT" ${NODES//,/ } || exit 3
echo "NODE_HOLD held=[$NODES] what=[$WHAT] pid=$$ $(date -u +%FT%TZ)"
exec "$@"
