#!/bin/bash
# chk_btree_owner_controls.sh -- does chk_mxfs find a free-space or inode btree
# block that something else also claims
# (D-CHK-MXFS-MISSES-A-FREE-SPACE-BTREE-BLOCK-THAT-IS-ALSO-FREE)?
#
# The obligation-completion engine's second free of an extent its own freelist
# refill had turned into a btree block left, on lap olgc2f, AG 6 block 1406 as
# the CNT btree's root AND a one-block free extent in the BNO btree, with every
# count agreeing, and chk_mxfs -n called that volume clean (rc 0): its
# block-ownership checks held AGFL entries, inode chunks and fork blocks
# against free space, and never the blocks the trees themselves are built from.
#
# Each fixture is a freshly formatted 4 GiB image changed with
# tools/xfs_block_patch.py, which refreshes each block's CRC, so the only thing
# wrong is who owns one block; everything a count can say still agrees:
#   cntfree  AG 1's CNT root is also a one-block free extent in BOTH free-space
#            trees, the AGF's freeblks and the superblock's fdblocks raised by
#            one -- olgc2f's shape.
#   agflbno  the first of AG 1's AGFL entries replaced by AG 1's BNO root.
#   inofree  AG 1's inobt root also a one-block free extent, as cntfree.
# The fresh image must check clean with the btree-owner line OK.  Each fixture
# must fail (rc 4), name the block with its tree and its other owner, and fail
# on nothing else: then a checker without the check calls it clean, which is
# the defect, so run with CHK=<a chk_mxfs from before the check> this lap FAILs
# on every fixture -- the control.
#
# Bounds: the format through the loop device is mkfs_layout_identity.py's own
# (LOSETUP_S, MKFS_S).  A check of a 20 GiB 4K-native image took 0.25 s
# (2026-10-22, tests/chk_4kn_controls.sh), so each check of this 4 GiB image is
# bounded at 2 s as in tests/chk_freespace_rebuild_controls.sh.  A sparse copy
# of the image moves only what mkfs wrote (the zeroed 64 MiB journal and the
# headers), well under a second on clyde's NVMe: 10 s.  Each field patch is
# one python start, one read, one write: 5 s.
#
# Usage: tests/chk_btree_owner_controls.sh <label> [CHK=tools/chk_mxfs] [MKFS=tools/mkfs_mxfs]
# The images are written under ${TMPDIR:-/tmp}; removed on PASS, kept on FAIL.
# Exit 0 PASS, 1 FAIL, 2 ABORT.
set -u
LABEL=${1:?label}
CHK=${2:-tools/chk_mxfs}
MKFS=${3:-tools/mkfs_mxfs}
SECTOR=512
cd "$(dirname "$0")/.." || exit 2
W=$(mktemp -d "${TMPDIR:-/tmp}/chkbto_${LABEL}_XXXXXX") || exit 2
FRESH=$W/fresh.img
fails=0
ck() { if [ "$2" = "$3" ]; then echo "  PASS $1 ($2)"; else echo "  FAIL $1 got=$2 want=$3"; fails=$((fails+1)); fi; }
be16() { od -An -tu2 --endian=big -j "$2" -N2 "$1" | tr -d ' \n'; }
be32() { od -An -tu4 --endian=big -j "$2" -N4 "$1" | tr -d ' \n'; }
be64() { od -An -tu8 --endian=big -j "$2" -N8 "$1" | tr -d ' \n'; }
chk() { timeout 2 "$CHK" "$@"; }
# patch IMG BLOCK_OFF BLOCK_LEN CRC_OFF FIELD_OFF WIDTH VALUE (xfs_block_patch.py's arguments)
patch() { timeout 5 python3 tools/xfs_block_patch.py "$@" > /dev/null || { echo "ABORT: xfs_block_patch.py $* failed"; exit 2; }; }

echo "=== chk_btree_owner_controls label=$LABEL chk=$CHK mkfs=$MKFS $(date -u +%FT%TZ) ==="
tests/mkfs_layout_identity.py image "$MKFS" "$FRESH" 4096 "$SECTOR" > "$W/format.txt" 2>&1 || {
    echo "ABORT: the format failed: $(tail -3 "$W/format.txt" | tr '\n' ' ')"; exit 2; }
chk -v "$FRESH" > "$W/fresh.txt" 2>&1; rc=$?
ck "a fresh volume checks clean" "$rc" 0
ck "the fresh volume's btree blocks have one owner each" "$(grep -c 'Btree block owners \.* OK' "$W/fresh.txt")" 1
XO=$(sed -n 's/^  xfs_data_offset=\([0-9]*\).*/\1/p' "$W/fresh.txt" | head -1)
[ -n "$XO" ] || { echo "ABORT: no xfs_data_offset in the verbose check"; exit 2; }
BS=$(be32 "$FRESH" $((XO + 0x04)))
AGB=$(be32 "$FRESH" $((XO + 0x54)))
AGC=$(be32 "$FRESH" $((XO + 0x58)))
[ "$AGC" -ge 2 ] || { echo "ABORT: $AGC AGs; the fixtures are written in AG 1"; exit 2; }
BASE=$((XO + AGB * BS))                 # AG 1
AGF=$((BASE + SECTOR)) AGI=$((BASE + 2 * SECTOR)) AGFL=$((BASE + 3 * SECTOR))
BNO=$(be32 "$FRESH" $((AGF + 0x10))) CNT=$(be32 "$FRESH" $((AGF + 0x14)))
INO=$(be32 "$FRESH" $((AGI + 0x14)))
FLFIRST=$(be32 "$FRESH" $((AGF + 0x28))) FLCOUNT=$(be32 "$FRESH" $((AGF + 0x30)))
echo "  INFO blocksize=$BS agblocks=$AGB agcount=$AGC; AG 1: BNO root $BNO, CNT root $CNT, inobt root $INO, AGFL $FLCOUNT entr(ies) from $FLFIRST"

# insert_rec IMG ROOT START COUNT: the record [START COUNT] becomes the leaf's
# first, every other record moves up one.  The caller has checked that first is
# where the record sorts in both trees.
insert_rec() {
    local img=$1 leaf=$((BASE + $2 * BS)) n i
    n=$(be16 "$img" $((leaf + 6)))
    for ((i = n - 1; i >= 0; i--)); do
        patch "$img" "$leaf" "$BS" 0x34 $((0x38 + (i + 1) * 8)) 4 "$(be32 "$img" $((leaf + 0x38 + i * 8)))"
        patch "$img" "$leaf" "$BS" 0x34 $((0x3C + (i + 1) * 8)) 4 "$(be32 "$img" $((leaf + 0x3C + i * 8)))"
    done
    patch "$img" "$leaf" "$BS" 0x34 0x38 4 "$3"
    patch "$img" "$leaf" "$BS" 0x34 0x3C 4 "$4"
    patch "$img" "$leaf" "$BS" 0x34 6 2 $((n + 1))
}
# alsofree IMG BLOCK: BLOCK becomes a one-block free extent in both trees, and
# the AGF's freeblks and the superblock's fdblocks count it
alsofree() {
    local img=$1 b=$2 bleaf=$((BASE + BNO * BS)) cleaf=$((BASE + CNT * BS))
    [ "$(be16 "$img" $((bleaf + 4)))" = 0 ] && [ "$(be16 "$img" $((cleaf + 4)))" = 0 ] || {
        echo "ABORT: AG 1's free-space trees are not single leaves"; exit 2; }
    [ "$b" -lt "$(be32 "$img" $((bleaf + 0x38)))" ] || {
        echo "ABORT: block $b does not sort before AG 1's first free extent"; exit 2; }
    [ "$(be32 "$img" $((cleaf + 0x3C)))" -gt 1 ] || {
        echo "ABORT: AG 1's smallest free extent is one block; [$b 1] does not sort first"; exit 2; }
    insert_rec "$img" "$BNO" "$b" 1
    insert_rec "$img" "$CNT" "$b" 1
    patch "$img" "$AGF" "$SECTOR" 0xD8 0x34 4 +1
    patch "$img" "$XO" "$SECTOR" 0xE0 0x90 8 +1
}
# fixture NAME BLOCK TREE OWNER: check NAME's image and grade it
fixture() {
    local name=$1 b=$2 tree=$3 owner=$4 out=$W/$1.txt rc total own
    chk "$W/$name.img" > "$out" 2>&1; rc=$?
    total=$(grep -c '^  ERROR: ' "$out")
    own=$(grep -c "^  ERROR: AG 1 block $b is a block of the $tree btree AND $owner -- the block has two owners" "$out")
    echo "  INFO $name: rc=$rc errors=$total; $(grep -a 'Btree block owners\|^chk_mxfs: ' "$out" | tr '\n' ' ' | cut -c1-240)"
    ck "$name: the check fails" "$rc" 4
    ck "$name: it names AG 1 block $b as a block of the $tree btree AND $owner" "$own" 1
    ck "$name: that finding is the only error (every count agrees)" "$total" 1
}

cp --sparse=always "$FRESH" "$W/cntfree.img" || { echo "ABORT: copy failed"; exit 2; }
alsofree "$W/cntfree.img" "$CNT"
fixture cntfree "$CNT" CNT "free in the BNO btree"

[ "$FLCOUNT" -ge 1 ] || { echo "ABORT: AG 1's AGFL is empty"; exit 2; }
cp --sparse=always "$FRESH" "$W/agflbno.img" || { echo "ABORT: copy failed"; exit 2; }
patch "$W/agflbno.img" "$AGFL" "$SECTOR" 0x20 $((0x24 + FLFIRST * 4)) 4 "$BNO"
fixture agflbno "$BNO" BNO "on the AGFL"

cp --sparse=always "$FRESH" "$W/inofree.img" || { echo "ABORT: copy failed"; exit 2; }
alsofree "$W/inofree.img" "$INO"
fixture inofree "$INO" inobt "free in the BNO btree"

echo "=== chk_btree_owner_controls $LABEL: fails=$fails out=$W $(date -u +%FT%TZ) ==="
if [ "$fails" -eq 0 ]; then
    rm -f "$FRESH" "$FRESH.random" "$FRESH.mkfs.txt" "$W/cntfree.img" "$W/agflbno.img" "$W/inofree.img"
    exit 0
fi
exit 1
