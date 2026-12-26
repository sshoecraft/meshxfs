#!/bin/bash
#
# drbd_release_verify.sh — everything a release that claims 2/net/mesh/drbd
# must pass on the build being released, in one run, detached.
#
# 2/net/mesh/drbd has no pool LUN to share and no SCSI fence, so it is not a
# column of the board the other configurations are graded on; it is verified
# by its own rig (scripts/drbd_rig.sh) and its own board
# (/mxfs/evidence/drbd_rig/criteria.json).  That made it easy to leave
# out: 0.90.42 and the first run of 0.90.48 re-verified sixteen configurations
# and never ran this one.  scripts/release.sh --publish now refuses a version
# whose evidence file from this script does not end in a PASS
# (data/configurations.json, released_by_own_rig).
#
# Usage: [MXFS_GROUP=g2] tests/drbd_release_verify.sh VERSION
#
# Steps, each a scripts/drbd_rig.sh subcommand with its own bounds, each
# logged with its exit code; a failing step does not stop the run, so one run
# shows every failure:
#   up                 two VMs, a LUN each, DRBD dual-primary, the fence authority
#   mxfs + suite       the cluster suite on /dev/drbd0 (its own board)
#   remount-test       clean unmount/remount, a crash-cut retirement, a whole-cluster restart
#   death-test         a node destroyed with MXFS mounted: fenced, certified, replayed, rejoined
#   fence-test         the replication link cut: one node powers the other off and resumes
#   split-test         the link cut on both sides at once: exactly one winner
#   resolve-test       /dev/drbd0 is never resolved to its backing disk; a loop mount is refused
#   outage-test        both nodes die at once and the pair recovers every fsynced file
#   takeover-test      a pair outage whose recovery owner fails: taken over by itself, and by the peer
#   down               unmount, DRBD down, both LUNs returned
#   fourkn-test        DRBD over backing disks of 4096-byte blocks (a 4K-native
#                      device) and, as its control, of 512: on a throwaway
#                      resource over loop devices, mkfs, both mount, data both
#                      ways, inodes that share blocks changed from both nodes,
#                      remount, chk_mxfs (docs/4kn-support.md)
# `mxfs` (load, mkfs, mount on both) runs before every test, so each starts
# from a formed pair whatever the test before it left.  fourkn-test needs no
# pool LUN and takes the rig's own resource down itself, so it runs after
# `down`.
#
# The module verified is the tree's mxfs.ko; its srcversion is on the first
# line, and the verdict line names it.
#
# Output: /mxfs/evidence/drbd_release_verify_<VERSION>.out, last line
#   DRBD_RELEASE_VERIFY PASS|FAIL version=<V> srcversion=<S> failed=[...]
#
# Never run beside a board on the same rig group: run.sh treats this rig's
# lock holders as orphans of a dead run and kills them.
#
set -u
V="${1:?usage: tests/drbd_release_verify.sh VERSION}"
HERE="$(cd "$(dirname "$0")/.." && pwd)"
cd "$HERE" || exit 1
# Hold the pair's VMs for the whole run (tools/vm_pool.sh): the steps between
# the suite's run.sh and the end -- death, fence, outage, takeover -- run no
# run.sh to hold them, and each run.sh releases its nodes when it ends.  Once
# this script ends they are shut off after the pool's grace.
. tests/lib/runlock.sh
RIG_VMS=$(tools/mxfs_lab.sh group "${MXFS_GROUP:-g2}")
vmhold_take "drbd_release_verify $V" $RIG_VMS || { echo "could not hold [$RIG_VMS]"; exit 1; }
( setsid tools/vm_pool.sh release --after $$ $RIG_VMS </dev/null >/dev/null 2>&1 & )   # never a child a bare wait would block on
O="/mxfs/evidence/drbd_release_verify_$V.out"
SV=$(modinfo -F srcversion mxfs.ko 2>/dev/null)
MV=$(modinfo -F version mxfs.ko 2>/dev/null)
# The previous run's record is kept under its own start time, never truncated:
# a rerun started after a failed one wiped the only full record of that failure
# (0.90.134's 17:59Z run, overwritten at 19:05Z).
if [ -s "$O" ]; then
    prev=$(sed -n '1s/^=== \([0-9-]*\)T\([0-9]*\):\([0-9]*\):\([0-9]*\)Z .*/\1T\2\3\4Z/p' "$O" | tr -d '-')
    mv -n "$O" "/mxfs/evidence/drbd_release_verify_${V}_${prev:-$(date -u -r "$O" +%Y%m%dT%H%M%SZ)}.out"
fi
: > "$O"
echo "=== $(date -u +%FT%TZ) drbd_release_verify version=$V module_version=$MV srcversion=$SV group=${MXFS_GROUP:-g2} ===" >> "$O"
[ "$MV" = "$V" ] || { echo "DRBD_RELEASE_VERIFY FAIL version=$V srcversion=$SV failed=[the tree's mxfs.ko is version '$MV', not $V]" >> "$O"; exit 1; }
# THE HOST LOCK (run.sh, PERF_LOCK and its turnstile).  run.sh gives a throughput
# row the host to itself and runs every other row under a shared hold; the steps
# here that run no run.sh held nothing, so they ran beside such a row and each
# spoiled the other: on 2026-12-20 a 4-node sustained_io kept sda 99% busy from
# 02:01:34Z to 02:03:01Z, mkfs in the step before the death test was cut off at
# its 60 s bound (it takes 20 s), and every later step failed on the split pair.
# The wait is one row in flight at the largest rig group (140 s a node at 16)
# plus a throughput row's budget (136 s); waits seen were 35 to 340 s.
HOST_WAIT_S=$(( 140 * 16 + 136 ))
HOST_FD=""
host_share() {
    local tfd t0=$SECONDS
    exec {tfd}>>/tmp/mxfs_perf.turnstile || return 1
    flock -w "$HOST_WAIT_S" "$tfd" || { exec {tfd}>&-; return 1; }
    exec {HOST_FD}>>/tmp/mxfs_perf.lock
    flock -w "$HOST_WAIT_S" -s "$HOST_FD" || { exec {HOST_FD}>&- {tfd}>&-; return 1; }
    exec {tfd}>&-
    [ $(( SECONDS - t0 )) -gt 0 ] && echo "(waited $(( SECONDS - t0 )) s for the shared host lock)" >> "$O"
    return 0
}
failed=""
step() {  # step <label> <drbd_rig args...>
    local label=$1 rc
    shift
    echo "=== $(date -u +%FT%TZ) STEP $label: scripts/drbd_rig.sh $* ===" >> "$O"
    if [ "$label" = suite ]; then   # its run.sh takes the host lock row by row
        scripts/drbd_rig.sh "$@" >> "$O" 2>&1
        rc=$?
    elif host_share; then
        # the rig's holders outlive the step, so the step runs without the lock's descriptor
        eval 'scripts/drbd_rig.sh "$@" >> "$O" 2>&1 '"$HOST_FD>&-"
        rc=$?
        exec {HOST_FD}>&-
    else
        echo "step not run: the shared host lock was not obtained in $HOST_WAIT_S s" >> "$O"
        rc=1
    fi
    echo "=== STEP $label rc=$rc ($(date -u +%FT%TZ)) ===" >> "$O"
    [ "$rc" = 0 ] || failed="$failed $label"
    return $rc
}
# The suite step's own exit code is run.sh's, and run.sh exits 0 with rows
# failed: this verification printed PASS over a red board.  The suite step
# passes only when the DRBD board itself reads green.
board_green() {
    local out
    # harness-lint: ok - graded on the build of each row's newest run; the module check above pins it to this tree's
    out=$(python3 tools/criteria.py 2/net/mesh/drbd 2>&1)
    echo "$out" | grep -E '^Total:|^VERDICT:' >> "$O"
    if echo "$out" | grep -q 'VERDICT: every criterion green'; then
        echo "=== STEP suite-board rc=0 ===" >> "$O"
        return 0
    fi
    echo "$out" | grep -E '^[0-9]+ +\|' | grep -vE '\| PASS ' >> "$O"
    echo "=== STEP suite-board rc=1 ===" >> "$O"
    failed="$failed suite-board"
    return 1
}
# The rig's backing-LUN fio legs are a speed baseline, not a check of this
# release, and they run flat out for 3 minutes on the one drive that carries
# every lane's LUN.  Under the SHARED hold above they ran beside the boards: on
# 2026-12-20 from 02:08:36Z to 02:09:07Z they took the 16-node TCP board's
# ledger commits from 2-15 ms to 100-300 ms in the middle of its whole-cluster
# unmount, whose chk_clean row failed.
export DRBD_RIG_NO_BASELINE=1
if step up up; then
    # SUITE=board: the suite's rows are not run again when the DRBD board already reads green on this
    # build (board_green grades each row's newest run on the tree's srcversion) -- for a rerun after a
    # failure in the steps behind the suite.  A board that is not green still fails the verification.
    if [ "${SUITE:-run}" = board ]; then
        echo "=== STEP suite not run again (SUITE=board): graded from the DRBD board below ===" >> "$O"
    else
        step mxfs-suite mxfs && step suite suite
    fi
    board_green
    for t in remount-test death-test fence-test split-test resolve-test outage-test; do
        step "mxfs-$t" mxfs && step "$t" "$t"
    done
    for who in self foreign; do
        step "mxfs-takeover-$who" mxfs && step "takeover-$who" takeover-test "$who"
    done
fi
step down down
step fourkn-test fourkn-test
if [ -z "$failed" ]; then
    echo "DRBD_RELEASE_VERIFY PASS version=$V srcversion=$SV failed=[]" >> "$O"
    exit 0
fi
echo "DRBD_RELEASE_VERIFY FAIL version=$V srcversion=$SV failed=[${failed# }]" >> "$O"
exit 1
