#!/bin/bash
#
# drbd_takeover_check.sh — the DRBD verification's takeover steps alone, on the
# tree's mxfs.ko: up, then takeover-test self and foreign (each after a fresh
# `mxfs`), then down.
#
# WHY.  tests/drbd_release_verify.sh runs every DRBD step (about an hour) and
# is the release's record; a fix to one step is checked first with this, which
# takes the same steps in the same order as the verification does for them, so
# its verdict means the same thing for those steps.  It never replaces the full
# verification on the build being released.
#
# Usage: [MXFS_GROUP=g2] tests/drbd_takeover_check.sh
# Output: /mxfs/evidence/drbd_takeover_check_<UTC stamp>.out, last line
#   DRBD_TAKEOVER_CHECK PASS|FAIL srcversion=<S> failed=[...]
# Bounds are each drbd_rig.sh subcommand's own.
#
# Hold the pair's VMs for the whole run (tools/vm_pool.sh), as the full
# verification does: between steps no run.sh holds them.  Never run beside a
# board on the same rig group.
HERE="$(cd "$(dirname "$0")/.." && pwd)"
cd "$HERE" || exit 1
. tests/lib/runlock.sh
RIG_VMS=$(tools/mxfs_lab.sh group "${MXFS_GROUP:-g2}")
vmhold_take "drbd_takeover_check" $RIG_VMS || { echo "could not hold [$RIG_VMS]"; exit 1; }
( setsid tools/vm_pool.sh release --after $$ $RIG_VMS </dev/null >/dev/null 2>&1 & )   # never a child a bare wait would block on
O="/mxfs/evidence/drbd_takeover_check_$(date -u +%Y%m%dT%H%M%SZ).out"
SV=$(modinfo -F srcversion mxfs.ko 2>/dev/null)
echo "=== $(date -u +%FT%TZ) drbd_takeover_check srcversion=$SV group=${MXFS_GROUP:-g2} ===" > "$O"
echo "$O"
failed=""
step() {  # step <label> <drbd_rig args...>
    local label=$1 rc
    shift
    echo "=== $(date -u +%FT%TZ) STEP $label: scripts/drbd_rig.sh $* ===" >> "$O"
    scripts/drbd_rig.sh "$@" >> "$O" 2>&1
    rc=$?
    echo "=== STEP $label rc=$rc ($(date -u +%FT%TZ)) ===" >> "$O"
    [ "$rc" = 0 ] || failed="$failed $label"
    return $rc
}
if step up up; then
    for who in self foreign; do
        step "mxfs-takeover-$who" mxfs && step "takeover-$who" takeover-test "$who"
    done
fi
step down down
if [ -z "$failed" ]; then
    echo "DRBD_TAKEOVER_CHECK PASS srcversion=$SV failed=[]" >> "$O"
    exit 0
fi
echo "DRBD_TAKEOVER_CHECK FAIL srcversion=$SV failed=[${failed# }]" >> "$O"
exit 1
