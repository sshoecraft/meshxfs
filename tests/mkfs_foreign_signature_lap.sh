#!/bin/bash
# One lap of D-MKFS-FORCE-LEAVES-FOREIGN-SIGNATURES-BLKID-REPORTS-MXFS-AS-OCFS2: after
# mkfs.mxfs -f over a device that held another format, does any signature of that format
# survive for blkid, udev and every tool that trusts them to name the volume by?
#
# mkfs.mxfs writes only MeshXFS's own regions, so a foreign superblock outside them (OCFS2's at
# 8 KiB on the owner's QNAP LUN) survived 0.90.132's forced format and blkid -p reported the
# MeshXFS volume as ocfs2. The fix has three parts, each graded here:
#   wipe    mkfs.mxfs -f clears every signature libblkid finds (wipefs -a) before it writes
#           and refuses if anything remains (tools/mkfs_mxfs.c wipe_foreign_signatures)
#   export  mxfs_admin -e prints the volume's ID_FS_* from its own envelope, the program
#           61-mxfs-probe.rules imports after udev's builtin blkid (tools/mxfs_admin.c)
#   note    chk_mxfs names each leftover signature from wipefs's own listing, with the
#           wipefs -o line that removes it when it lies in the envelope, in bytes MXFS has not
#           written, and with no erase line when it lies in the XFS data area, where a file's
#           data may sit (tools/chk_mxfs.c foreign_signature_note)
# The udev rule's ordering and symlink edits need udev on a node and are not graded here.
#
# Per case (a foreign format F x a logical block size S), on a fresh 2048 MiB sparse image
# behind a loop device of S-byte logical blocks:
#   F is written by its own tool; wipefs -n must list it, or the case ABORTs (nothing to
#   clear: the case measures nothing)
#   MKFS -f DEV, then blkid -p (udev's view) and wipefs -n -p (every signature libblkid knows,
#   the GPT a protective MBR no longer announces included)
#     EXPOSED  a control arm: a signature of F is still listed after the format (the record's
#              own failure)
#     PASS     the fix arm: nothing listed, mxfs_admin -e prints ID_FS_TYPE=mxfs, chk_mxfs
#              exits 0 and prints no leftover-signature note
#     FAIL     anything listed after the fix arm's format, or the format refused
#   On a control's EXPOSED volume the note part is graded on every leftover: chk_mxfs must name
#   it at its offset; one in the envelope (below the envelope's xfs_data_offset) must carry a
#   wipefs -o line, and running that line must remove exactly it; one in the data area must
#   carry none. chk_mxfs must still exit 0 afterwards.
#
# Arms: the default is the fix: the tree's tools/mkfs_mxfs. MKFS_SIG_CONTROL=1 is 0.90.132's
# released mkfs.mxfs (dist/0.90.132/mxfs_0.90.132_amd64.deb), the build the record was seen on
# (512-byte devices only: 4K-native support came later). MKFS_SIG_CONTROL=revert is the tree's
# own tools/mkfs_mxfs.c with only the call of wipe_foreign_signatures taken out, built with
# tools/Makefile's flags into the lap's scratch directory (the lap prints the revert's diff
# and its sha256). Every arm grades with chk_mxfs and mxfs_admin, the tree's unless CHK or
# ADMIN names another build of them.
#
# FORMATS (default "ocfs2 btrfs gpt ext4 xfs") and SECTORS (default "512 4096") choose the
# cases; a format whose tool is not installed is skipped and named (SKIP), and a lap that ran
# no case ABORTs.
#
# Bounds, measured on clyde and test1 2026-11-03 (every step's wall is printed): losetup
# 0.01-0.02 s, the foreign formats 0.03-0.06 s (mkfs.ocfs2 0.23-0.43 s, sgdisk 1.03-1.05 s),
# mkfs.mxfs 0.06-0.09 s (0.34 s when it runs wipefs), chk_mxfs 0.04 s at 512 and 0.28-0.31 s
# at 4096. Each bound is about twice the
# slowest measured, rounded up to a whole second: losetup 1 s, a foreign format 3 s, mkfs 1 s,
# chk_mxfs 1 s, a probe 1 s, the package extraction 2 s and the revert's gcc (about 1 s) 3 s.
# The whole lap took 5.0-6.3 s for 8 cases.
#
# Usage: tests/mkfs_foreign_signature_lap.sh
# Exit: 0 PASS (fix arm) / EXPOSED (control arms), 1 FAIL, 2 the lap could not measure.
set -u
HERE=$(cd "$(dirname "$0")" && pwd)
ROOT=$HERE/..
while [ ! -f "$ROOT/tools/mkfs_mxfs.c" ] || [ ! -f "$ROOT/VERSION" ]; do
    [ "$ROOT" = / ] && { echo "RESULT: ABORT no tree root above $HERE"; exit 2; }
    ROOT=$(cd "$ROOT/.." && pwd)
done
cd "$ROOT" || exit 2
sudo -n true 2>/dev/null || { echo "RESULT: ABORT the lap needs sudo -n for its loop devices"; exit 2; }

FORMATS=${FORMATS:-ocfs2 btrfs gpt ext4 xfs}
SECTORS=${SECTORS:-512 4096}
LOSETUP_S=1
FOREIGN_S=3
MKFS_S=1
CHK_S=1
PROBE_S=1
SIZE_MIB=2048

D=$(mktemp -d "${TMPDIR:-/tmp}/mkfs_foreign_sig.XXXXXX") || exit 2
LOOPS=""
cleanup() {
    local l
    for l in $LOOPS; do
        sudo -n timeout "$LOSETUP_S" losetup -d "$l" 2>/dev/null
    done
    case "$D" in
        "${TMPDIR:-/tmp}"/mkfs_foreign_sig.??????) sudo -n rm -rf -- "$D" ;;
    esac
}
trap cleanup EXIT

CHK=${CHK:-$ROOT/tools/chk_mxfs}
ADMIN=${ADMIN:-$ROOT/tools/mxfs_admin}
# the fix arm's mkfs: the tree's unless MKFS names a build of it elsewhere (a build checked
# while rig lanes run on the tree's binaries); CHK, ADMIN and MKFS must be one build
MKFS=${MKFS:-$ROOT/tools/mkfs_mxfs}
for b in "$MKFS" "$CHK" "$ADMIN"; do
    [ -x "$b" ] || { echo "RESULT: ABORT $b is not built (make tools)"; exit 2; }
done
ARM=fix
case "${MKFS_SIG_CONTROL:-0}" in
    0) ;;
    1)
        ARM=control-0.90.132
        DEB=$ROOT/dist/0.90.132/mxfs_0.90.132_amd64.deb
        [ -f "$DEB" ] || { echo "RESULT: ABORT no $DEB for the control"; exit 2; }
        timeout 2 dpkg-deb -x "$DEB" "$D/ref" || { echo "RESULT: ABORT cannot extract $DEB"; exit 2; }
        MKFS=$D/ref/usr/sbin/mkfs.mxfs
        [ -x "$MKFS" ] || { echo "RESULT: ABORT $DEB holds no usr/sbin/mkfs.mxfs"; exit 2; }
        ;;
    revert)
        ARM=control-revert
        cp tools/mkfs_mxfs.c "$D/mkfs_mxfs.c"
        n=$(grep -c 'wipe_foreign_signatures(device) != 0' "$D/mkfs_mxfs.c")
        [ "$n" = 1 ] || { echo "RESULT: ABORT expected one call of wipe_foreign_signatures, found $n"; exit 2; }
        # delete '} else if (... wipe_foreign_signatures(device) != 0) {' and its 'return 1;':
        # the branch's own closing brace then closes 'if (!force) {'
        sed -i '/^    } else if (.*wipe_foreign_signatures(device) != 0) {$/{N;/\n        return 1;$/d}' "$D/mkfs_mxfs.c"
        diff -u --label a/tools/mkfs_mxfs.c --label b/tools/mkfs_mxfs.c tools/mkfs_mxfs.c "$D/mkfs_mxfs.c" > "$D/revert.diff"
        [ "$(grep -c '^-[^-]' "$D/revert.diff")" = 2 ] && [ "$(grep -c '^+[^+]' "$D/revert.diff")" = 0 ] \
            || { echo "RESULT: ABORT the revert did not take out exactly the wipe call"; cat "$D/revert.diff"; exit 2; }
        cat "$D/revert.diff"
        echo "VARIANT: wipe-revert sha256=$(sha256sum < "$D/revert.diff" | cut -d' ' -f1)"
        IFS=. read -r MA MI PA < VERSION
        # -Itools: the copy sits outside tools/, and mkfs_mxfs.c includes headers beside it
        timeout 3 gcc -Wall -Wextra -O2 -Iinclude -Itools -DMXFS_VERSION_MAJOR="$MA" -DMXFS_VERSION_MINOR="$MI" \
            -DMXFS_VERSION_PATCH="$PA" -o "$D/mkfs_mxfs" "$D/mkfs_mxfs.c" 2> "$D/revert.gcc.txt" \
            || { echo "RESULT: ABORT the control build failed"; cat "$D/revert.gcc.txt"; exit 2; }
        MKFS=$D/mkfs_mxfs
        ;;
    *) echo "RESULT: ABORT MKFS_SIG_CONTROL is 0, 1 or revert, not ${MKFS_SIG_CONTROL}"; exit 2 ;;
esac
echo "INFO arm=$ARM mkfs=$MKFS sha256=$(sha256sum < "$MKFS" | cut -d' ' -f1)"
echo "INFO chk_mxfs=$CHK sha256=$(sha256sum < "$CHK" | cut -d' ' -f1)"
echo "INFO mxfs_admin=$ADMIN sha256=$(sha256sum < "$ADMIN" | cut -d' ' -f1)"
echo "INFO formats=[$FORMATS] sectors=[$SECTORS] $(blkid -V 2>&1 | head -1)"

now() { date +%s.%N; }
since() { awk -v a="$1" -v b="$(now)" 'BEGIN { printf "%.2f", b - a }'; }

# what udev's builtin sees (blkid's low-level probe), and every signature libblkid knows,
# offset first and type last (wipefs -n -p; it also lists a GPT whose protective MBR is gone)
blkid_view() { sudo -n timeout "$PROBE_S" blkid -p -o export -- "$1" 2>/dev/null | grep -E '^(TYPE|PTTYPE)=' | tr '\n' ' '; }
sigs() { sudo -n timeout "$PROBE_S" wipefs -n -p -- "$1" 2>/dev/null | grep -v '^#' | awk -F, 'NF >= 2 { print $1 "," $NF }'; }
sigs_line() { sigs "$1" | tr '\n' ' '; }

tool_for() {
    case "$1" in
        ocfs2) echo mkfs.ocfs2 ;;
        btrfs) echo mkfs.btrfs ;;
        gpt) echo sgdisk ;;
        ext4) echo mkfs.ext4 ;;
        xfs) echo mkfs.xfs ;;
        *) echo "" ;;
    esac
}

foreign_format() {
    local fmt=$1 dev=$2
    case "$fmt" in
        ocfs2) sudo -n timeout "$FOREIGN_S" mkfs.ocfs2 -q -F -N 2 -L lapocfs2 "$dev" ;;
        btrfs) sudo -n timeout "$FOREIGN_S" mkfs.btrfs -q -f -L lapbtrfs "$dev" ;;
        gpt) sudo -n timeout "$FOREIGN_S" sgdisk -o -n 1:0:0 -t 1:8300 "$dev" ;;
        ext4) sudo -n timeout "$FOREIGN_S" mkfs.ext4 -q -F -L lapext4 "$dev" ;;
        xfs) sudo -n timeout "$FOREIGN_S" mkfs.xfs -q -f -L lapxfs "$dev" ;;
    esac
}

# grade_note DEV CASE: the note part, on a volume a control left leftovers on. Prints its
# findings; returns 0 when every leftover was named and handled as the note promises.
grade_note() {
    local dev=$1 c=$2 xdo bad=0 off type note erase rest
    xdo=$(sudo -n timeout "$PROBE_S" od -An -t u8 -j 88 -N 8 "$dev" | tr -d ' ')
    [ -n "$xdo" ] || { echo "  note: cannot read xfs_data_offset"; return 1; }
    sudo -n timeout "$CHK_S" "$CHK" "$dev" > "$D/$c.chk.txt" 2>&1
    echo "  chk_mxfs rc=$? on the stale volume; xfs_data_offset=$xdo"
    grep -A2 '^note: a leftover' "$D/$c.chk.txt" | sed 's/^/    chk: /'
    while IFS=, read -r off type; do
        [ -n "$off" ] || continue
        note=$(grep -F "note: a leftover '$type' signature at offset $off " "$D/$c.chk.txt")
        if [ -z "$note" ]; then
            echo "  note: $type@$off was not named"
            bad=1
            continue
        fi
        erase=$(grep -F "remove it with: wipefs -o $off $dev" "$D/$c.chk.txt")
        if [ $((off)) -lt "$xdo" ]; then
            if [ -z "$erase" ]; then
                echo "  note: $type@$off lies in the envelope and got no wipefs -o line"
                bad=1
                continue
            fi
            sudo -n timeout "$PROBE_S" wipefs -q -o "$off" "$dev" > /dev/null 2>&1 \
                || { echo "  note: the line 'wipefs -o $off $dev' failed"; bad=1; continue; }
            rest=$(sigs "$dev" | grep -c "^$off,")
            [ "$rest" = 0 ] || { echo "  note: $type@$off still listed after its line ran"; bad=1; }
            echo "  note: $type@$off (envelope) named with its line; the line removed it"
        else
            if [ -n "$erase" ]; then
                echo "  note: $type@$off lies in the data area and got an erase line"
                bad=1
                continue
            fi
            echo "$note" | grep -q 'in the XFS data area' \
                || { echo "  note: $type@$off lies in the data area and was not named so"; bad=1; }
            echo "  note: $type@$off (data area) named, no erase line"
        fi
    done < <(sigs "$dev")
    sudo -n timeout "$CHK_S" "$CHK" "$dev" > "$D/$c.chk2.txt" 2>&1
    local crc=$?
    echo "  chk_mxfs rc=$crc after the note's lines ran; still listed: [$(sigs_line "$dev")]"
    [ "$crc" = 0 ] || { echo "  note: chk_mxfs rc=$crc after the note's lines"; bad=1; }
    return $bad
}

ran=0 failed=0 exposed=0 aborted=0
for ss in $SECTORS; do
    for fmt in $FORMATS; do
        c="$fmt.$ss"
        tool=$(tool_for "$fmt")
        [ -n "$tool" ] || { echo "RESULT: ABORT unknown format $fmt"; exit 2; }
        if ! command -v "$tool" > /dev/null 2>&1; then
            echo "SKIP $fmt/$ss: $tool is not installed"
            continue
        fi
        img=$D/$c.img
        truncate -s "${SIZE_MIB}M" "$img" || exit 2
        t=$(now)
        dev=$(sudo -n timeout "$LOSETUP_S" losetup -f --show --sector-size "$ss" "$img")
        if [ -z "$dev" ]; then
            echo "CASE $fmt/$ss ABORT: losetup failed"
            aborted=$((aborted + 1))
            continue
        fi
        LOOPS="$LOOPS $dev"
        echo "CASE $fmt/$ss dev=$dev losetup_s=$(since "$t") lbs=$(sudo -n blockdev --getss "$dev")"
        t=$(now)
        foreign_format "$fmt" "$dev" > "$D/$c.foreign.txt" 2>&1
        frc=$?
        echo "  foreign $fmt rc=$frc s=$(since "$t")"
        before=$(sigs_line "$dev")
        echo "  before: blkid=[$(blkid_view "$dev")] wipefs=[$before]"
        if [ "$frc" != 0 ] || [ -z "$before" ]; then
            echo "CASE $fmt/$ss ABORT: $fmt left nothing for wipefs to list (rc=$frc)"
            sed 's/^/    /' "$D/$c.foreign.txt" | head -8
            aborted=$((aborted + 1))
        else
            ran=$((ran + 1))
            t=$(now)
            sudo -n timeout "$MKFS_S" "$MKFS" -f "$dev" > "$D/$c.mkfs.txt" 2>&1
            mrc=$?
            echo "  mkfs rc=$mrc s=$(since "$t")"
            grep -E 'clearing|still holds|wipefs' "$D/$c.mkfs.txt" | sed 's/^/    mkfs: /'
            after_b=$(blkid_view "$dev")
            after_w=$(sigs_line "$dev")
            echo "  after: blkid=[$after_b] wipefs=[$after_w]"
            exp=$(sudo -n timeout "$PROBE_S" "$ADMIN" -e "$dev" 2>&1)
            erc=$?
            etype=$(printf '%s\n' "$exp" | sed -n 's/^ID_FS_TYPE=//p')
            echo "  mxfs_admin -e rc=$erc ID_FS_TYPE=${etype:-(none)}"
            if [ "$ARM" = fix ]; then
                t=$(now)
                sudo -n timeout "$CHK_S" "$CHK" "$dev" > "$D/$c.chk.txt" 2>&1
                crc=$?
                note=$(grep -c '^note: a leftover' "$D/$c.chk.txt")
                echo "  chk_mxfs rc=$crc s=$(since "$t") leftover notes=$note"
                why=""
                # a clean format leaves nothing for blkid and wipefs to see
                own_b=""; own_w=""
                [ "$mrc" = 0 ] || why="$why mkfs rc=$mrc;"
                [ "$after_b" = "$own_b" ] || why="$why blkid -p reports [$after_b], not [$own_b];"
                [ "$after_w" = "$own_w" ] || why="$why wipefs -n lists [$after_w], not [$own_w];"
                [ "$erc" = 0 ] && [ "$etype" = mxfs ] || why="$why mxfs_admin -e rc=$erc type=${etype:-none};"
                [ "$crc" = 0 ] || why="$why chk_mxfs rc=$crc;"
                [ "$note" = 0 ] || why="$why chk_mxfs printed $note leftover note(s) on a clean format;"
                if [ -z "$why" ]; then
                    echo "CASE $fmt/$ss PASS: [$before] cleared by the format; mxfs_admin -e names it mxfs; chk_mxfs clean"
                else
                    echo "CASE $fmt/$ss FAIL:$why"
                    sed 's/^/    mkfs: /' "$D/$c.mkfs.txt" | tail -6
                    failed=$((failed + 1))
                fi
            elif [ "$mrc" != 0 ]; then
                echo "CASE $fmt/$ss ABORT: the control's format failed rc=$mrc"
                sed 's/^/    mkfs: /' "$D/$c.mkfs.txt" | tail -3
                ran=$((ran - 1))
                aborted=$((aborted + 1))
            elif [ -z "$after_w" ]; then
                echo "CASE $fmt/$ss NOT-EXPOSED: the control's format overwrote [$before]"
            else
                exposed=$((exposed + 1))
                echo "CASE $fmt/$ss EXPOSED: after the control's mkfs -f, blkid=[$after_b] wipefs=[$after_w] on a MeshXFS volume"
                why=""
                [ "$erc" = 0 ] && [ "$etype" = mxfs ] || why="$why mxfs_admin -e rc=$erc type=${etype:-none} on the stale volume;"
                grade_note "$dev" "$c" || why="$why the note part failed;"
                if [ -n "$why" ]; then
                    echo "CASE $fmt/$ss NOTE-FAIL:$why"
                    failed=$((failed + 1))
                fi
            fi
        fi
        sudo -n timeout "$LOSETUP_S" losetup -d "$dev"
        LOOPS=${LOOPS/ $dev/}
        rm -f -- "$img"
    done
done
echo "SUMMARY arm=$ARM ran=$ran failed=$failed exposed=$exposed aborted=$aborted"
[ "$ran" -gt 0 ] || { echo "RESULT: ABORT no case ran"; exit 2; }
if [ "$ARM" = fix ]; then
    [ "$failed" = 0 ] && [ "$aborted" = 0 ] && { echo "LAP mkfs_foreign_signature PASS: $ran case(s)"; exit 0; }
    [ "$failed" = 0 ] && { echo "RESULT: ABORT $aborted case(s) measured nothing"; exit 2; }
    echo "LAP mkfs_foreign_signature FAIL: $failed of $ran case(s)"
    exit 1
fi
[ "$failed" = 0 ] || { echo "LAP mkfs_foreign_signature FAIL: $failed exposed case(s) failed the note part"; exit 1; }
[ "$exposed" -gt 0 ] || { echo "RESULT: ABORT the control exposed nothing: no case left a signature"; exit 2; }
echo "LAP mkfs_foreign_signature EXPOSED: $exposed of $ran case(s) kept a foreign signature through the control's format"
exit 0
