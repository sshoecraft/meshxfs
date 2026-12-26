#!/bin/bash
# tests/one_magic_check.sh -- offline check of the tools on the one-magic envelope.
#
# Every MXFS volume carries the single envelope magic "MXFS"; a 4K-native volume
# is told by MXFS_FORMAT_F_LBS (0x100) and logical_block_size, as XFS tells
# sector sizes by a field and not by its magic.  For a 512-byte and a 4096-byte
# loop device this checks, with the tools named by MKFS CHK ADMIN RESIZE (default
# the tree's tools/):
#   mkfs -f        rc 0; envelope magic "MXFS", version 1, flags without 0x400
#                  (the dropped run-exclusion flag) or 0x01000000 (the dropped
#                  foreign-reader signature), 0x100 set exactly on the 4096 device;
#                  bytes 264..4095 of the envelope all zero (no signature bytes)
#   chk_mxfs -n    rc 0 on the fresh volume
#   mxfs_admin -l  rc 0
#   resize_mxfs    grows the volume into a larger backing file; chk_mxfs -n rc 0 after
#   mkfs -f again  over the existing volume, rc 0
# Lines 'ONEMAGIC <lbs> <check> ok|FAIL ...'; last line RESULT: PASS | FAIL.
# Needs sudo -n (losetup, raw device I/O).  Images live under a fresh mktemp -d in
# ONEMAGIC_WORKDIR (required: pick a disk no stall-graded lap is measuring).
# Budget: each tool call is bounded at 120 s; a 2 GiB format takes seconds.
set -u
cd "$(dirname "$0")/.." || exit 2
T=$PWD/tools
MKFS=${MKFS:-$T/mkfs_mxfs}; CHK=${CHK:-$T/chk_mxfs}
ADMIN=${ADMIN:-$T/mxfs_admin}; RESIZE=${RESIZE:-$T/resize_mxfs}
[ -n "${ONEMAGIC_WORKDIR:-}" ] || { echo "ONEMAGIC_WORKDIR is required"; exit 2; }
W=$(mktemp -d "$ONEMAGIC_WORKDIR/onemagic.XXXXXX") || exit 2
st() { timeout 120 sudo -n env RESIZE_MXFS_TEST_LOOP=1 MXFS_OFF_TEST_LOOP=1 "$@"; }
LOOPS=()
cleanup() {
    local l
    for l in "${LOOPS[@]}"; do st losetup -d "$l" 2>/dev/null; done
    rm -f -- "$W/v512.img" "$W/v4096.img"
    rmdir -- "$W" 2>/dev/null
}
trap cleanup EXIT
fails=0
ok() {  # ok <lbs> <check> <got> <want>
    if [ "$3" = "$4" ]; then echo "ONEMAGIC $1 $2 ok ($3)"
    else echo "ONEMAGIC $1 $2 FAIL got=$3 want=$4"; fails=$((fails + 1)); fi
}
# little-endian u32 at byte offset $2 of device $1's first 4 KiB
u32() { st dd if="$1" bs=4096 count=1 iflag=direct 2>/dev/null |
        od -An -tu4 -j "$2" -N4 | tr -d ' '; }
echo "=== one_magic_check mkfs=$(sha256sum < "$MKFS" | cut -c1-12) chk=$(sha256sum < "$CHK" | cut -c1-12) admin=$(sha256sum < "$ADMIN" | cut -c1-12) resize=$(sha256sum < "$RESIZE" | cut -c1-12) $(date -u +%FT%TZ) ==="

for lbs in 512 4096; do
    img=$W/v$lbs.img
    truncate -s 3G "$img" || { ok "$lbs" setup-truncate 1 0; continue; }
    l=$(st losetup -f --show --direct-io=on -b "$lbs" "$img") || { ok "$lbs" setup-losetup 1 0; continue; }
    LOOPS+=("$l")

    st "$MKFS" -f -d 2G "$l" > "$W/mkfs_$lbs.txt" 2>&1; ok "$lbs" mkfs-rc "$?" 0
    ok "$lbs" magic "$(u32 "$l" 0)" $((0x5346584D))       # "MXFS"
    ok "$lbs" version "$(u32 "$l" 4)" 1
    fl=$(u32 "$l" 8)
    ok "$lbs" no-runexcl-flag $(( fl & 0x400 )) 0
    ok "$lbs" no-signature-flag $(( fl & 0x01000000 )) 0
    ok "$lbs" lbs-flag $(( (fl & 0x100) != 0 )) $([ "$lbs" = 4096 ] && echo 1 || echo 0)
    nz=$(st dd if="$l" bs=4096 count=1 iflag=direct 2>/dev/null | od -An -tx1 -j 264 -v | tr -d ' \n' | tr -d 0 | wc -c)
    ok "$lbs" reserved-bytes-zero "$nz" 0

    st "$CHK" -n "$l" > "$W/chk_$lbs.txt" 2>&1; ok "$lbs" chk-n-rc "$?" 0
    st "$ADMIN" -l "$l" > "$W/admin_$lbs.txt" 2>&1; ok "$lbs" admin-l-rc "$?" 0

    truncate -s 4G "$img" && st losetup -c "$l"
    st "$RESIZE" "$l" > "$W/resize_$lbs.txt" 2>&1; ok "$lbs" resize-rc "$?" 0
    st "$CHK" -n "$l" > "$W/chk2_$lbs.txt" 2>&1; ok "$lbs" chk-n-after-resize-rc "$?" 0

    st "$MKFS" -f -d 2G "$l" > "$W/mkfs2_$lbs.txt" 2>&1; ok "$lbs" mkfs-again-rc "$?" 0
    for f in mkfs chk admin resize chk2 mkfs2; do
        [ -s "$W/${f}_$lbs.txt" ] && grep -aiE 'refused|error|FAIL' "$W/${f}_$lbs.txt" | head -3 | sed "s/^/    $f: /"
    done
done
echo "RESULT: $([ "$fails" = 0 ] && echo PASS || echo FAIL) one_magic_check fails=$fails"
[ "$fails" = 0 ]
