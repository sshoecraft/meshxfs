#!/bin/bash
# tests/config_lock_hold.sh — hold one configuration's run lock for a fixed
# time, the way another lane's run.sh holds it while it preps that
# configuration, so a lap can be started against a configuration that is
# provably busy.
#
# WHY IT EXISTS.  A lap that wraps run.sh in a bound of its own also counts the
# wait for the configuration's lock (tests/lib/runlock.sh runlock_config) behind
# another lane's run; whether a lap survives that wait was only ever seen when
# two lanes happened to collide.  This makes the collision certain: the lock is
# taken through the same function run.sh uses, so the holder line a refused or
# waiting run prints names this script, and released by exiting, so nothing is
# left to clean up if it is killed.
#
# Usage: tests/config_lock_hold.sh <slug> <seconds> [<what>]
#   <slug>     the configuration's file-name form (tools/configuration.py shell
#              <config> prints CFG_SLUG), e.g. 2-disk-caw-direct
#   <seconds>  how long to hold it once taken
# MXFS_CONFIG_LOCK_WAIT_S (default 300) bounds the wait to take it, as for a run.
# Prints 'HOLD taken slug=<s> secs=<n> t=<epoch>' once the lock is held and
# 'HOLD released ... t=<epoch>' as it lets go.
# Exit: 0 held for the whole time; 1 the lock could not be taken; 2 usage.
set -u
cd "$(dirname "$0")/.." || exit 2
SLUG=${1:?slug, e.g. 2-disk-caw-direct}
SECS=${2:?seconds to hold}
WHAT=${3:-config_lock_hold}
case $SECS in ''|*[!0-9]*) echo "seconds must be a number: [$SECS]" >&2; exit 2 ;; esac
. tests/lib/runlock.sh
export MXFS_CONFIG_LOCK_WAIT_S=${MXFS_CONFIG_LOCK_WAIT_S:-300}
# The holder's own wait is not a lap's: keep it out of any lap wait file.
unset MXFS_LAP_WAIT_FILE
runlock_config "$SLUG" "$WHAT (tests/config_lock_hold.sh, ${SECS}s)" || exit 1
echo "HOLD taken slug=$SLUG secs=$SECS t=$(date +%s.%N)"
sleep "$SECS"
echo "HOLD released slug=$SLUG t=$(date +%s.%N)"
exit 0
