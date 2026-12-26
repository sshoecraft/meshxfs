#!/bin/bash
# tests/release_drain_coverage_check.sh -- static check that every on-disk block type an inode owns is landed by the
# EX-release drain before the unlock, or carries an open defect id.
#
# Why: D-2CAW-PEER-XATTR-READS-FAIL-UNTIL-THE-WRITER-FLUSHES showed a whole class of inode-owned metadata escaping the
# release drain: the attr dabtree was never scanned, only the bmbt, and a peer granted the inode read attr blocks the
# writer still held only in memory and its log (EUCLEAN on every getxattr).  A peer reads these blocks from the
# platter under the inode lock, so a logged-but-unwritten one is a stale read.  This check keeps that class closed: it
# reads the scan code and the release path and fails when a block type, or an inode mode that can own it, is not
# reached by a release-time flush, unless the row names a defect id that is still OPEN in the queue.
#
# What a row checks (all static greps, no rig):
#   ops   the buf_ops struct in libxfs names the type's magic (so the table describes the real verifier);
#   pred  the owner predicate the scan uses tests that buf_ops;
#   scan  the scan calls the predicate and is called in FLUSH mode on the release path;
#   gate  for each inode mode that can own the type, the release site that runs the scan admits that mode;
#   stale the scan's write half never writes an XBF_STALE buffer (a block freed in the tenure: its free is retired
#         by the log force, and the block may already belong to someone else).  A block reused within the tenure
#         by another inode carries the new owner, so the new owner's release finds it; reuse by the same inode
#         clears XBF_STALE at the get and is landed as live work.
# A row that fails passes only with GAP=<id> and that id open (tools/defects.py show <id> exits 0).  When the fix
# lands and the row passes, the GAP stays until the record is removed with its verification; the check reports it.
#
# Not applicable, checked rather than assumed: quota (dquot blocks) and realtime (rtbitmap/rtsummary) are excluded
# from mxfs.ko (Kbuild comment and #undef CONFIG_XFS_QUOTA / CONFIG_XFS_RT in xfs/xfs_platform.h).  Shortform /
# local forks and the inode core live in the inode cluster, landed by the inode item drain, not by these scans.
# Regular-file data blocks are page-cache writeback (mxfs_bast_drain_site_abba), not metadata.
#
# Exit: 0 every row covered or gapped with an open record; 1 otherwise; 2 a source file is missing.
set -u
cd "$(dirname "$0")/.." || exit 2
SCAN=xfs/xfs_mxfs_dir_bmbt.c
BAST=xfs/xfs_mxfs_bast.c
DIRDATA=xfs/xfs_mxfs_dir_data.c
SHARD=xfs/xfs_mxfs_dirshard.c
for f in "$SCAN" "$BAST" "$DIRDATA" "$SHARD" Kbuild xfs/xfs_platform.h tools/defects.py; do
    [ -r "$f" ] || { echo "MISSING $f"; exit 2; }
done

# body <file> <function>: the definition (a column-0 line naming the function, not a prototype) to the first
# column-0 '}'
body() {
    awk -v f="$2" '
        !inb && ($0 ~ "^" f "\\(" || $0 ~ "^[A-Za-z].*[ *]" f "\\(") && $0 !~ /;[[:space:]]*$/ { inb = 1 }
        inb { print }
        inb && /^}/ { exit }' "$1"
}
# before <file> <string> <n>: the n lines before the first line containing the fixed string, and that line
before() {
    awk -v s="$2" -v n="$3" '{ buf[NR % (n + 1)] = $0 } index($0, s) { for (i = NR - n; i <= NR; i++) if (i > 0) print buf[i % (n + 1)]; exit }' "$1"
}
# ops_magic <ops> <magic>: the libxfs (or mxfs) buf_ops definition names the magic in its first lines
ops_magic() {
    grep -h -A3 "^const struct xfs_buf_ops $1 = {" xfs/libxfs/*.c xfs/*.c 2>/dev/null | grep -q "$2"
}

fail=0; rows=0; gaps=0; pending=0
# row <type> <magic> <ops> <check-result 0|1> <detail> [GAP=<id>]
row() {
    local type=$1 magic=$2 ops=$3 ok=$4 detail=$5 gap=${6:-}
    local id=${gap#GAP=}
    rows=$((rows + 1))
    if [ "$ok" = 0 ]; then
        if [ -n "$gap" ]; then
            if tools/defects.py show "$id" > /dev/null 2>&1; then
                pending=$((pending + 1))
                echo "COVERED  $type ($magic, $ops): $detail -- still lists open $id: remove it from this row when the record is removed"
            else
                echo "COVERED  $type ($magic, $ops): $detail (record $id closed; drop the GAP from this row)"
            fi
        else
            echo "COVERED  $type ($magic, $ops): $detail"
        fi
        return
    fi
    if [ -n "$gap" ] && tools/defects.py show "$id" > /dev/null 2>&1; then
        gaps=$((gaps + 1))
        echo "GAP      $type ($magic, $ops): $detail -- open defect $id"
        return
    fi
    fail=$((fail + 1))
    if [ -n "$gap" ]; then
        echo "FAIL     $type ($magic, $ops): $detail -- $id is not an open record"
    else
        echo "FAIL     $type ($magic, $ops): $detail -- no open defect id beside it"
    fi
}
t() { "$@" > /dev/null 2>&1 && echo 0 || echo 1; }   # 0 when the command succeeds
has() { grep -q -- "$2" <<<"$1"; }

DIR3_PRED=$(body "$SCAN" mxfs_dir_buf_is_owned_dir3)
OWNER_SCAN=$(body "$SCAN" mxfs_dir_data_owner_scan)
ATTR_PRED=$(body "$SCAN" mxfs_attr_buf_owned)
ATTR_SCAN=$(body "$SCAN" mxfs_attr_dabtree_scan)
BMBT_SCAN=$(body "$SCAN" mxfs_dir_bmbt_scan)
SHARD_PRED=$(body "$SHARD" mxfs_dirshard_buf_of_parent)
REL_CORE=$(body "$BAST" mxfs_bast_flush_inode_core_for_release)
for v in DIR3_PRED OWNER_SCAN ATTR_PRED ATTR_SCAN BMBT_SCAN SHARD_PRED REL_CORE; do
    [ -n "${!v}" ] || { echo "FAIL     cannot find the body behind $v: the scan or release code moved; update this check"; exit 1; }
done
# the release block's own gate: its first if (...) condition, up to the line that opens the block
REL_GATE=$(awk '/^\tif \(/ { g = 1 } g { print } g && /\{[[:space:]]*$/ { exit }' <<<"$REL_CORE")
# the attr drain's gate and the regular-file bmbt drain's gate: the lines before their check-mode calls
ATTR_GATE=$(before "$BAST" 'mxfs_attr_dabtree_scan(ip, false, &an)' 8)
BMBT_GATE=$(before "$BAST" 'for (bw = 0; !mxfs_dir_bmbt_scan(ip, false)' 9)
for v in ATTR_GATE BMBT_GATE; do
    [ -n "${!v}" ] || { echo "FAIL     cannot find the release-site gate behind $v: the release code moved; update this check"; exit 1; }
done
# a flush-mode release call of each scan
rel_attr=$(t grep -q 'mxfs_attr_dabtree_scan(ip, true' "$BAST")
rel_bmbt_reg=$(t grep -q 'mxfs_dir_bmbt_scan(ip, true)' "$BAST")
rel_bmbt_dir=$(t grep -q 'mxfs_dir_bmbt_scan(ip, true)' "$DIRDATA")
rel_owner=$(t grep -q 'mxfs_dir_data_owner_scan(ip, true)' "$DIRDATA")
stale_ok() { has "$1" 'XBF_STALE'; }

# ---- directory blocks: the dir owner scan (dirs only own them) ----
for spec in "dir3 data:MXFS_DIR2_DATA_MAGIC:xfs_dir3_data_buf_ops" \
            "dir3 block:MXFS_DIR2_BLOCK_MAGIC:xfs_dir3_block_buf_ops" \
            "dir3 free:MXFS_DIR2_FREE_MAGIC:xfs_dir3_free_buf_ops" \
            "dir3 leaf1:MXFS_DIR2_LEAF1_MAGIC:xfs_dir3_leaf1_buf_ops" \
            "dir3 leafn:MXFS_DIR2_LEAFN_MAGIC:xfs_dir3_leafn_buf_ops" \
            "da3 node (dir data fork):MXFS_DA_NODE_MAGIC:xfs_da3_node_buf_ops"; do
    IFS=: read -r ty mg op <<<"$spec"
    ok=0; why="pred mxfs_dir_buf_is_owned_dir3, scan mxfs_dir_data_owner_scan(ip, true) in $DIRDATA, mode DIR"
    ops_magic "$op" "$mg" || { ok=1; why="$why; $op does not name $mg"; }
    has "$DIR3_PRED" "&$op" || { ok=1; why="$why; the predicate does not test $op"; }
    has "$OWNER_SCAN" 'mxfs_dir_buf_is_owned_dir3(' || { ok=1; why="$why; the scan does not call the predicate"; }
    [ "$rel_owner" = 0 ] || { ok=1; why="$why; no flush-mode release call"; }
    stale_ok "$OWNER_SCAN" || { ok=1; why="$why; the scan does not exclude XBF_STALE"; }
    row "$ty" "$mg" "$op" "$ok" "$why"
done

# ---- the sharded directory's manifest block (a holder data block named by its parent) ----
ok=0; why="pred mxfs_dirshard_buf_of_parent, called by mxfs_dir_data_owner_scan, mode DIR"
ops_magic mxfs_dirshard_buf_ops MXFS_DIRSHARD_BLK_MAGIC || { ok=1; why="$why; mxfs_dirshard_buf_ops does not name MXFS_DIRSHARD_BLK_MAGIC"; }
has "$SHARD_PRED" 'mxfs_dirshard_buf_ops' || { ok=1; why="$why; the predicate does not test mxfs_dirshard_buf_ops"; }
has "$OWNER_SCAN" 'mxfs_dirshard_buf_of_parent(' || { ok=1; why="$why; the owner scan does not call it"; }
[ "$rel_owner" = 0 ] || { ok=1; why="$why; no flush-mode release call"; }
row "dirshard manifest" MXFS_DIRSHARD_BLK_MAGIC mxfs_dirshard_buf_ops "$ok" "$why"

# ---- attr tree blocks: the attr dabtree scan, per mode that can own an attr fork ----
for spec in "attr3 leaf:MXFS_ATTR_LEAF_MAGIC:xfs_attr3_leaf_buf_ops" \
            "da3 node (attr fork):MXFS_DA_NODE_MAGIC:xfs_da3_node_buf_ops" \
            "attr3 remote value:MXFS_ATTR3_RMT_MAGIC:xfs_attr3_rmt_buf_ops"; do
    IFS=: read -r ty mg op <<<"$spec"
    base=0; why="pred mxfs_attr_buf_owned, scan mxfs_attr_dabtree_scan(ip, true) in $BAST"
    ops_magic "$op" "$mg" || { base=1; why="$why; $op does not name $mg"; }
    has "$ATTR_PRED" "&$op" || { base=1; why="$why; the predicate does not test $op"; }
    has "$ATTR_SCAN" 'mxfs_attr_buf_owned(' || { base=1; why="$why; the scan does not call the predicate"; }
    [ "$rel_attr" = 0 ] || { base=1; why="$why; no flush-mode release call"; }
    stale_ok "$ATTR_SCAN" || { base=1; why="$why; the scan does not exclude XBF_STALE"; }
    for mode in REG DIR LNK; do
        ok=$base; w="$why, mode $mode"
        has "$ATTR_GATE" "S_IS$mode(" || { ok=1; w="$w; the attr drain's gate does not admit S_IS$mode"; }
        has "$REL_GATE" "S_IS$mode(" || { ok=1; w="$w; the release block's gate does not admit S_IS$mode"; }
        row "$ty [$mode]" "$mg" "$op" "$ok" "$w"
    done
done

# ---- extent-tree (bmbt) blocks of either fork: the bmbt scan ----
base=0; why="scan mxfs_dir_bmbt_scan keyed on bb_owner (data and attr fork)"
ops_magic xfs_bmbt_buf_ops MXFS_BMAP_MAGIC || { base=1; why="$why; xfs_bmbt_buf_ops does not name MXFS_BMAP_MAGIC"; }
has "$BMBT_SCAN" '&xfs_bmbt_buf_ops' || { base=1; why="$why; the scan does not test xfs_bmbt_buf_ops"; }
has "$BMBT_SCAN" 'i_af.if_format == XFS_DINODE_FMT_BTREE' || { base=1; why="$why; the scan skips a btree attr fork"; }
stale_ok "$BMBT_SCAN" || { base=1; why="$why; the scan does not exclude XBF_STALE"; }
ok=$base; w="$why, mode REG: mxfs_dir_bmbt_scan(ip, true) in $BAST"
[ "$rel_bmbt_reg" = 0 ] || { ok=1; w="$w; no flush-mode release call"; }
has "$BMBT_GATE" 'S_ISREG(' || { ok=1; w="$w; the drain's gate does not admit S_ISREG"; }
has "$REL_GATE" 'S_ISREG(' || { ok=1; w="$w; the release block's gate does not admit S_ISREG"; }
row "bmbt [REG]" MXFS_BMAP_MAGIC xfs_bmbt_buf_ops "$ok" "$w"
ok=$base; w="$why, mode DIR: mxfs_dir_bmbt_scan(ip, true) in $DIRDATA"
[ "$rel_bmbt_dir" = 0 ] || { ok=1; w="$w; no flush-mode release call"; }
row "bmbt [DIR]" MXFS_BMAP_MAGIC xfs_bmbt_buf_ops "$ok" "$w"
# a symlink's data fork is local or a few extents, never a btree, but its attr fork can be
ok=$base; w="$why, mode LNK (attr fork)"
has "$BMBT_GATE" 'S_ISLNK(' || { ok=1; w="$w; the drain's gate does not admit S_ISLNK"; }
has "$REL_GATE" 'S_ISLNK(' || { ok=1; w="$w; the release block's gate does not admit S_ISLNK"; }
row "bmbt [LNK]" MXFS_BMAP_MAGIC xfs_bmbt_buf_ops "$ok" "$w"

# ---- a remote symlink's target block ----
# covered when some function in the scan or release code tests xfs_symlink_buf_ops and is called in the release
# path; the dead-slot recovery image classifier (mxfs_recov_image_class) is not a release drain and does not count
ok=1; why="no release-path function tests xfs_symlink_buf_ops"
ops_magic xfs_symlink_buf_ops MXFS_SYMLINK_MAGIC || why="$why; xfs_symlink_buf_ops does not name MXFS_SYMLINK_MAGIC"
for fn in $(grep -n '&xfs_symlink_buf_ops' "$SCAN" "$BAST" xfs/xfs_mxfs_*.c 2>/dev/null | cut -d: -f1,2 | sort -u | while IFS=: read -r file ln; do
        awk -v L="$ln" 'NR <= L && /^[A-Za-z].*\(/ && $0 !~ /;[[:space:]]*$/ { last = $0 } NR == L { print last; exit }' "$file" |
            sed -n 's/^\([A-Za-z_][A-Za-z0-9_ *]*[ *]\)\{0,1\}\([A-Za-z_][A-Za-z0-9_]*\)(.*/\2/p'
    done | sort -u); do
    [ "$fn" = mxfs_recov_image_class ] && continue
    if grep -q "$fn(" "$BAST" || grep -q "$fn(" "$DIRDATA"; then ok=0; why="$fn tests xfs_symlink_buf_ops and is called on the release path"; fi
done
row "symlink remote target [LNK]" MXFS_SYMLINK_MAGIC xfs_symlink_buf_ops "$ok" "$why"

# ---- not applicable: excluded from the module ----
na=0
grep -q '^# Excluded: quota' Kbuild && grep -q '^#undef CONFIG_XFS_QUOTA' xfs/xfs_platform.h || na=1
row "dquot (quota inodes)" MXFS_DQUOT_MAGIC xfs_dquot_buf_ops "$na" "N/A: quota is not built into mxfs.ko"
na=0
grep -q '^# Excluded: realtime' Kbuild && grep -q '^#undef CONFIG_XFS_RT' xfs/xfs_platform.h || na=1
row "rtbitmap/rtsummary (rt inodes)" MXFS_RTBITMAP_MAGIC xfs_rtbitmap_buf_ops "$na" "N/A: realtime is not built into mxfs.ko"

echo "SUMMARY rows=$rows gaps_with_open_records=$gaps covered_but_record_open=$pending fail=$fail"
[ "$fail" = 0 ]
