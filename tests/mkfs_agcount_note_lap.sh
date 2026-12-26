#!/bin/bash
# One lap of D-MKFS-DEFAULT-FORMAT-WARNS-AGCOUNT-BELOW-32-ON-EVERY-LUN-UNDER-64GB: does a default
# format of an ordinary LUN print a sizing WARNING?
#
# The default node count is the node limit (32 log slices). On a device under ~64 GB that gives
# fewer than 32 allocation groups, and nodes in slots >= agcount share a home AG: a pace cost
# once that many nodes mount, never a correctness one. 0.90.132's mkfs.mxfs printed a WARNING
# with a minimum device size on every such default format, which reads as "device too small".
# The fix prints one informational line for a default format and keeps the warning for an
# explicit -n above agcount (tools/mkfs_mxfs.c format_xfs_native).
#
# Cases, each a fresh sparse image behind a loop device of SECTOR-byte logical blocks (512 and
# 4096), formatted with MKFS -f:
#   small/default   50 GiB, no -n: 24 AGs for 32 slots
#                     EXPOSED  (control) a WARNING
#                     PASS     (fix) no WARNING, exactly one 'allocation groups for 32 node
#                              slots' line naming slots 24-31
#   small/explicit  50 GiB, -n 32: the WARNING, in both arms (the user's own count)
#   large/default   72 GiB, no -n: 32 or more AGs, neither line, in both arms
# Every format must exit 0 and chk_mxfs must find the volume clean.
#
# Arms: the default is the fix, MKFS=tools/mkfs_mxfs unless MKFS names another build of the
# tree's source. MKFS_AGNOTE_CONTROL=1 is 0.90.132's released mkfs.mxfs
# (dist/0.90.132/mxfs_0.90.132_amd64.deb), the build the record was seen on (512-byte devices
# only: 4K-native support came later).
#
# Bounds, measured on clyde 2026-11-03: a 50 GiB format 0.31-0.34 s (it writes ~2.4 GB of log
# into the sparse image); twice, rounded up: 1 s. losetup, chk_mxfs and the probes 1 s each.
#
# Usage: tests/mkfs_agcount_note_lap.sh
# Exit: 0 PASS (fix arm) / EXPOSED (control), 1 FAIL, 2 the lap could not measure.
set -u
HERE=$(cd "$(dirname "$0")" && pwd)
ROOT=$HERE/..
while [ ! -f "$ROOT/tools/mkfs_mxfs.c" ] || [ ! -f "$ROOT/VERSION" ]; do
    [ "$ROOT" = / ] && { echo "RESULT: ABORT no tree root above $HERE"; exit 2; }
    ROOT=$(cd "$ROOT/.." && pwd)
done
cd "$ROOT" || exit 2
sudo -n true 2>/dev/null || { echo "RESULT: ABORT the lap needs sudo -n for its loop devices"; exit 2; }
SECTORS=${SECTORS:-512 4096}
CHK=${CHK:-$ROOT/tools/chk_mxfs}
D=$(mktemp -d "${TMPDIR:-/tmp}/mkfs_agcount_note.XXXXXX") || exit 2
LOOP=""
cleanup() {
    [ -n "$LOOP" ] && sudo -n timeout 1 losetup -d "$LOOP"
    case "$D" in
        "${TMPDIR:-/tmp}"/mkfs_agcount_note.??????) sudo -n rm -rf -- "$D" ;;
    esac
}
trap cleanup EXIT

ARM=fix
MKFS=${MKFS:-$ROOT/tools/mkfs_mxfs}
if [ "${MKFS_AGNOTE_CONTROL:-0}" = 1 ]; then
    ARM=control
    DEB=$ROOT/dist/0.90.132/mxfs_0.90.132_amd64.deb
    [ -f "$DEB" ] || { echo "RESULT: ABORT no $DEB for the control"; exit 2; }
    timeout 2 dpkg-deb -x "$DEB" "$D/ref" || { echo "RESULT: ABORT cannot extract $DEB"; exit 2; }
    MKFS=$D/ref/usr/sbin/mkfs.mxfs
    SECTORS=512
fi
[ -x "$MKFS" ] && [ -x "$CHK" ] || { echo "RESULT: ABORT $MKFS or $CHK is not built"; exit 2; }
echo "INFO arm=$ARM mkfs=$MKFS sha256=$(sha256sum < "$MKFS" | cut -d' ' -f1) sectors=[$SECTORS]"

now() { date +%s.%N; }
since() { awk -v a="$1" -v b="$(now)" 'BEGIN { printf "%.2f", b - a }'; }

ran=0 failed=0 exposed=0
for ss in $SECTORS; do
    for c in small/default small/explicit large/default; do
        size=50G; args=""
        case "$c" in
            large/*) size=72G ;;
        esac
        case "$c" in
            */explicit) args="-n 32" ;;
        esac
        truncate -s "$size" "$D/img" || exit 2
        LOOP=$(sudo -n timeout 1 losetup -f --show --sector-size "$ss" "$D/img")
        [ -n "$LOOP" ] || { echo "RESULT: ABORT losetup failed"; exit 2; }
        t=$(now)
        sudo -n timeout 1 "$MKFS" -f $args "$LOOP" > "$D/out" 2> "$D/err"
        mrc=$?
        ms=$(since "$t")
        sudo -n timeout 1 "$CHK" "$LOOP" > "$D/chk" 2>&1
        crc=$?
        warn=$(grep -c 'WARNING: agcount' "$D/err")
        note=$(grep -c 'allocation groups for 32 node slots' "$D/out")
        echo "CASE $c/$ss size=$size args=[$args] mkfs rc=$mrc s=$ms chk rc=$crc warnings=$warn notes=$note"
        grep -h -E 'WARNING: agcount|allocation groups for' "$D/out" "$D/err" | cut -c1-160 | sed 's/^/    /'
        ran=$((ran + 1))
        why=""
        [ "$mrc" = 0 ] || why="$why mkfs rc=$mrc;"
        [ "$crc" = 0 ] || why="$why chk_mxfs rc=$crc;"
        case "$c" in
            small/default)
                if [ "$ARM" = control ]; then
                    [ "$warn" = 1 ] && exposed=$((exposed + 1)) && echo "  EXPOSED: the default format printed the sizing WARNING"
                else
                    [ "$warn" = 0 ] || why="$why the default format printed the WARNING;"
                    [ "$note" = 1 ] || why="$why $note informational line(s), not one;"
                    grep -q 'nodes in slots 24-31 share a home AG' "$D/out" || why="$why the line does not name slots 24-31;"
                fi
                ;;
            small/explicit)
                [ "$warn" = 1 ] || why="$why an explicit -n 32 above the AG count printed no WARNING;"
                ;;
            large/default)
                [ "$warn" = 0 ] && [ "$note" = 0 ] || why="$why a device with 32+ AGs printed a sharing line;"
                ;;
        esac
        if [ -n "$why" ]; then
            echo "  FAIL:$why"
            failed=$((failed + 1))
        fi
        sudo -n timeout 1 losetup -d "$LOOP"
        LOOP=""
        rm -f -- "$D/img"
    done
done
echo "SUMMARY arm=$ARM ran=$ran failed=$failed exposed=$exposed"
[ "$failed" = 0 ] || { echo "LAP mkfs_agcount_note FAIL: $failed case(s)"; exit 1; }
if [ "$ARM" = control ]; then
    [ "$exposed" -gt 0 ] || { echo "RESULT: ABORT the control printed no WARNING on a default format"; exit 2; }
    echo "LAP mkfs_agcount_note EXPOSED: 0.90.132's default format printed the sizing WARNING"
    exit 0
fi
echo "LAP mkfs_agcount_note PASS: $ran case(s)"
exit 0
