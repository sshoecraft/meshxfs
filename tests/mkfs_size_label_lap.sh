#!/bin/bash
# One lap of D-MKFS-PRINTS-GIB-LABELLED-GB: do mkfs.mxfs and resize_mxfs label the sizes they
# print in the binary units they compute them in?
#
# human_size in tools/mkfs_mxfs.c and tools/resize_mxfs.c (the only two in tools/*.c) divides by
# 1024^3, 1024^2 and 1024 and printed the results as GB, MB and KB, so a 2 GiB device read
# '2.00 GB'. The fix prints GiB, MiB and KiB. The label is printed, never written to the volume.
#
# The lap formats a 2048 MiB loop image of 512-byte sectors through tests/mkfs_layout_identity.py
# image (the release's own way of running mkfs on the host), grows the image file to 3072 MiB and
# asks resize_mxfs for its plan (-n: a dry run, nothing written; resize_mxfs takes an image file),
# and reads what each printed:
#
#     EXPOSED  mkfs's print holds the device's size, 2.00 in a gigabyte-scale unit, and
#              resize's holds the new size, 3.00 in one (the GiB branch of each human_size was
#              taken)
#     PASS     every size either printed carries GiB, MiB or KiB, and none carries GB, MB or KB
#     FAIL     a size labelled GB, MB or KB
#
# The fix arm runs the candidate's tools/mkfs_mxfs and tools/resize_mxfs. MKFS_LABEL_REVERT=1 is
# the control: the same tools/mkfs_mxfs.c and tools/resize_mxfs.c with only each human_size's
# three labels put back to GB, MB and KB, built with tools/Makefile's flags into the lap's
# scratch directory; the lap prints the reverts' diff and its sha256 as the variant.
#
# Bound, measured 2026-11-03: the fix arm 0.22 s a lap (the format 0.1 s, the resize dry run
# 0.01 s), the control 1.52 s (its two gcc builds). The lap's bound is 4 s, twice the control
# rounded up to a whole second; the format is bounded at 2 s inside it and the dry run at 1 s.
#
# Usage: tests/mkfs_size_label_lap.sh
# Exit: 0 PASS, 1 FAIL, 2 the lap could not measure.
set -u
HERE=$(cd "$(dirname "$0")" && pwd)
ROOT=$HERE/..
while [ ! -f "$ROOT/tools/mkfs_mxfs.c" ] || [ ! -f "$ROOT/VERSION" ]; do
    [ "$ROOT" = / ] && { echo "RESULT: ABORT no tree root above $HERE"; exit 2; }
    ROOT=$(cd "$ROOT/.." && pwd)
done
cd "$ROOT" || exit 2
D=$(mktemp -d "${TMPDIR:-/tmp}/mkfs_size_label.XXXXXX") || exit 2
trap 'sudo -n rm -rf -- "$D"' EXIT
MKFS=$ROOT/tools/mkfs_mxfs
RESIZE=$ROOT/tools/resize_mxfs
echo "INFO MKFS_LABEL_REVERT=${MKFS_LABEL_REVERT:-(unset)}"
if [ "${MKFS_LABEL_REVERT:-0}" = 1 ]; then
    IFS=. read -r MA MI PA < VERSION
    : > "$D/revert.diff"
    for tool in mkfs_mxfs resize_mxfs; do
        cp "tools/$tool.c" "$D/$tool.c"
        s=$(grep -n '^static const char \*human_size' "$D/$tool.c" | cut -d: -f1)
        [ -n "$s" ] || { echo "RESULT: ABORT no human_size in tools/$tool.c"; exit 2; }
        sed -i "$s,$((s + 12))s/ GiB\"/ GB\"/; $s,$((s + 12))s/ MiB\"/ MB\"/; $s,$((s + 12))s/ KiB\"/ KB\"/" "$D/$tool.c"
        diff -u --label "a/tools/$tool.c" --label "b/tools/$tool.c" "tools/$tool.c" "$D/$tool.c" > "$D/revert.$tool.diff"
        [ "$(grep -c '^+ .*snprintf' "$D/revert.$tool.diff")" = 3 ] \
            || { echo "RESULT: ABORT the revert did not change exactly $tool's human_size's three labels"; cat "$D/revert.$tool.diff"; exit 2; }
        cat "$D/revert.$tool.diff" >> "$D/revert.diff"
        # -Itools: the copy sits outside tools/, and the sources include headers beside them
        timeout 3 gcc -Wall -Wextra -O2 -Iinclude -Itools -DMXFS_VERSION_MAJOR="$MA" -DMXFS_VERSION_MINOR="$MI" \
            -DMXFS_VERSION_PATCH="$PA" -o "$D/$tool" "$D/$tool.c" \
            || { echo "RESULT: ABORT the control build of $tool failed"; exit 2; }
    done
    cat "$D/revert.diff"
    echo "VARIANT: label-revert sha256=$(sha256sum < "$D/revert.diff" | cut -d' ' -f1)"
    MKFS=$D/mkfs_mxfs
    RESIZE=$D/resize_mxfs
fi
[ -x "$RESIZE" ] || { echo "RESULT: ABORT $RESIZE is not built (make tools)"; exit 2; }
timeout 2 python3 tests/mkfs_layout_identity.py image "$MKFS" "$D/img" 2048 512
rc=$?
[ "$rc" = 0 ] && [ -s "$D/img.mkfs.txt" ] || { echo "RESULT: ABORT the format did not complete (rc=$rc)"; exit 2; }
echo "--- what mkfs printed"
cat "$D/img.mkfs.txt"
truncate -s 3072M "$D/img" || { echo "RESULT: ABORT cannot grow the image"; exit 2; }
t0=$(date +%s.%N)
timeout 1 "$RESIZE" -n "$D/img" > "$D/resize.txt" 2>&1
rrc=$?
echo "--- what resize_mxfs -n printed (rc=$rrc RESIZE_S=$(awk -v a="$t0" -v b="$(date +%s.%N)" 'BEGIN { printf "%.2f", b - a }'))"
cat "$D/resize.txt"
echo "---"
[ "$rrc" = 0 ] || { echo "RESULT: ABORT resize_mxfs -n failed (rc=$rrc)"; exit 2; }
if ! grep -qE '(^|[^0-9.])2\.00 Gi?B' "$D/img.mkfs.txt"; then
    echo "RESULT: ABORT mkfs's print holds no 2.00 GB or GiB size: the GiB branch was not reached"
    exit 2
fi
if ! grep -qE 'New device size: 3\.00 Gi?B' "$D/resize.txt"; then
    echo "RESULT: ABORT resize's print holds no 3.00 GB or GiB new size: the GiB branch was not reached"
    exit 2
fi
echo "EXPOSED: mkfs printed the 2048 MiB device's size and resize_mxfs the 3072 MiB one in a gigabyte-scale unit"
bad=""
for f in img.mkfs.txt resize.txt; do
    b=$(grep -oE '[0-9]+\.[0-9]+ [KMG]B([^a-zA-Z]|$)' "$D/$f" | sort | uniq -c | tr '\n' ' ')
    [ -n "$b" ] && bad="$bad ${f%%.txt}: $b"
done
good_m=$(grep -cE '[0-9]+\.[0-9]+ [KMG]iB' "$D/img.mkfs.txt")
good_r=$(grep -cE '[0-9]+\.[0-9]+ [KMG]iB' "$D/resize.txt")
if [ -n "$bad" ]; then
    echo "LAP mkfs_size_label FAIL: sizes labelled in decimal units for binary values:$bad"
    exit 1
fi
if [ "$good_m" -lt 1 ] || [ "$good_r" -lt 1 ]; then
    echo "LAP mkfs_size_label FAIL: no size labelled GiB, MiB or KiB (mkfs $good_m line(s), resize $good_r)"
    exit 1
fi
echo "LAP mkfs_size_label PASS: mkfs $good_m and resize_mxfs $good_r line(s) of sizes, every one labelled GiB, MiB or KiB"
exit 0
