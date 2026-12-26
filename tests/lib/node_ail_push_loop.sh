#!/bin/bash
# node_ail_push_loop.sh — runs ON A RIG NODE (launched as /src/mxfs/tests/lib/
# node_ail_push_loop.sh; nodes mount the tree only at /src/mxfs).  Asks xfsaild
# to push the whole AIL of every mounted mxfs filesystem every <interval_ms>,
# through the test-only debugfs file /sys/kernel/debug/mxfs/<dev>/ail_push
# (xfs/xfs_mxfs_debug.c mxfs_dbg_ail_push_write), until killed.
#
# Each push writes back the buffers in the AIL, and a written-back buffer's log
# item is retired, so the next transaction that reads the block gets a fresh,
# untyped item -- the state D-BTREE-BLOCK-FREED-UNLOGGED-CARRIES-AN-UNTYPED-
# CANCEL-SURVIVOR-REFUSES-SLICE needs at the free.
# The pushes are what log pressure does on a busy node, issued more often.
#
# Usage: node_ail_push_loop.sh <interval_ms> <pidfile>
#   Writes its own pid to <pidfile> first; the caller stops it with
#   kill "$(cat <pidfile>)" (never by name).  Exits when killed or when the
#   node goes away.  Prints nothing; a push that fails (no mount yet, the mount
#   going away) is skipped, the loop goes on.
set -u
ms=${1:?interval_ms}; pidfile=${2:?pidfile}
case "$ms" in ''|*[!0-9]*) echo "interval_ms must be a number" >&2; exit 2 ;; esac
echo $$ > "$pidfile" || exit 2
iv=$(printf '%d.%03d' $((ms / 1000)) $((ms % 1000)))
while :; do
    for f in /sys/kernel/debug/mxfs/*/ail_push; do
        [ -w "$f" ] && echo 1 > "$f" 2>/dev/null
    done
    sleep "$iv"
done
