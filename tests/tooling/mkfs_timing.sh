#!/bin/bash
# mkfs_timing — mkfs_mxfs completes in seconds. Device-level (reads MXFS_DEV).
SUITE_TEST_NAME=mkfs_timing
MNT="${1:-/mnt/shared}"; NODES="${MXFS_NODES:-1}"
DEV="${MXFS_DEV:-/dev/sda}"; MKFS="${MKFS_MXFS:-/src/mxfs/tools/mkfs_mxfs}"
THRESH_MS="${MKFS_THRESHOLD_MS:-10000}"
# native-XFS timing baseline (run.sh DLM=xfs, N=1 only): time mkfs.xfs instead.
FSTYPE="${MXFS_EXPECT_FSTYPE:-mxfs}"
emit(){ echo "RESULT: $1 | test=$SUITE_TEST_NAME | nodes=$NODES | measured=$2 | reason=${3:-}"; }
# The row's budget covers the unmount before the mkfs as well as the mkfs it times, so each is stamped: an
# overrun killed at the budget then says which step held the time (D-1NETMESH-PASS-MKFS-TIMING-OVERRAN-ITS-10S-
# BUDGET-AND-KEPT-NO-RECORD: killed at 10 s with no record and a kernel log ending mid-unmount).
u0=$(date +%s%3N)
mountpoint -q "$MNT" && umount "$MNT" 2>/dev/null
u1=$(date +%s%3N)
echo "INFO mkfs_timing umount_ms=$((u1 - u0)) (before the mkfs; part of the row's budget, not of its measurement) dev=$DEV"
if [ "$FSTYPE" = xfs ]; then
    t0=$(date +%s%3N); mkfs.xfs -f "$DEV" >/tmp/mkfs_timing.$$ 2>&1; rc=$?; t1=$(date +%s%3N)
else
[ -x "$MKFS" ] || { emit FAIL setup "mkfs tool missing $MKFS"; exit 1; }
t0=$(date +%s%3N); "$MKFS" -f "$DEV" >/tmp/mkfs_timing.$$ 2>&1; rc=$?; t1=$(date +%s%3N)
fi
ms=$((t1-t0))
# the tool's own per-region times when MKFS_MXFS_PHASE_TIMES=1 asked for them (otherwise none are printed)
grep -a '^mkfs.mxfs: PHASE ' /tmp/mkfs_timing.$$ 2>/dev/null | sed 's/^/INFO /'
# mkfs_mxfs's run exclusion over an existing volume waits a fixed heartbeat window (it prints 'rechecking heartbeat
# liveness for N ms'): a designed wait for the proof that no node is mounted, not format work, so the threshold grades
# the rest and the window is reported beside it (the row's budget carries it: tests/tooling/manifest)
win_ms=$(sed -n 's/.*rechecking heartbeat liveness for \([0-9]*\) ms.*/\1/p' /tmp/mkfs_timing.$$ 2>/dev/null | head -1)
win_ms=${win_ms:-0}
rm -f /tmp/mkfs_timing.$$
fmt_ms=$((ms - win_ms))
[ $rc -eq 0 ] || { emit FAIL "rc=$rc ms=${ms}" "mkfs_mxfs failed"; exit 1; }
[ $fmt_ms -le $THRESH_MS ] && emit PASS "${fmt_ms}ms format + ${win_ms}ms exclusion window = ${ms}ms (threshold<=${THRESH_MS}ms on the format) umount_ms=$((u1 - u0))" || emit FAIL "${fmt_ms}ms format + ${win_ms}ms exclusion window umount_ms=$((u1 - u0))" "the format exceeds ${THRESH_MS}ms"
