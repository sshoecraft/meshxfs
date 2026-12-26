#!/bin/bash
# tests/hll_loader_probe.sh <seconds> -- the smallest loaded lap: run under tests/with_host_load.sh LOAD=1, it touches
# the load's start mark at once (as a real lap does once its prep has passed), so the host load runs for <seconds>
# while this holds the host-load lock exclusive, then ends.  It touches no node and no LUN of its own.
#
# WHY.  D-HOST-LOAD-LOCK-LATER-LOADER-OVERTAKES-A-WAITING-LOADER-WHICH-ABORTS-AT-ITS-CAP needs a confirmation on the rig
# with two real loader queues side by side (tests/host_load_lock_selftest.sh loader_order proves the order off the
# rig): two lap queues of these laps, started a few seconds apart, read from their HOSTLOAD-LOCK lines in what order
# the loaders were granted against the order they asked, among the other lanes' laps on the same live lock.
#
# Prints 'HLL-PROBE start <utc> epoch=<s>' and 'HLL-PROBE end <utc> epoch=<s>', then 'RESULT: PASS hll_loader_probe
# ran <seconds> s' (RESULT: FAIL when the start mark could not be touched).
set -u
S=${1:?seconds}
case $S in ''|*[!0-9]*) echo "RESULT: FAIL hll_loader_probe: seconds must be a whole number: $S"; exit 2 ;; esac
HERE="$(cd "$(dirname "$0")/.." && pwd)"
. "$HERE/tests/lib/host_load_lock.sh"
hll_start_mark "hll_loader_probe"
rc=$?
[ "$rc" = 2 ] && { echo "RESULT: FAIL hll_loader_probe: the start mark could not be touched"; exit 1; }
echo "HLL-PROBE start $(date -u +%FT%TZ) epoch=$(date +%s.%N)"
sleep "$S"
echo "HLL-PROBE end $(date -u +%FT%TZ) epoch=$(date +%s.%N)"
echo "RESULT: PASS hll_loader_probe ran ${S} s"
