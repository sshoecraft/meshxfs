#!/bin/bash
# tests/resize_sb_keep_check.sh -- which superblock bytes resize_mxfs keeps across a grow, on loop devices on this
# host, no module, no node.
#
# WHY.  D-RESIZE-MXFS-COMMIT-ZEROES-QUOTA-INODES-STRIPE-GEOMETRY-AND-META-UUID: resize_mxfs built every superblock it
# writes (the primary at its commit, every secondary) from the handful of fields it parses, so every other byte of the
# sector was written as a constant.  The rig lap (tests/resize_grow_lap.sh SBKEEP=1) proves the mount, the data and
# chk_mxfs on a real LUN; this proves, in seconds, every byte of the primary and of the secondaries on both sector
# sizes and both grow shapes, for the tool before the fix, the same build with the fix switched off, and the fix.
#
# CASES.  For lbs 512 and 4096, shape c (growth inside the old last AG: no AG added) and d (AGs added), two variants:
#   natural  the label set offline with mxfs_admin -L (the one non-default value an MXFS tool writes into the
#            superblock; the kernel refuses every runtime superblock mutation in cluster mode,
#            mxfs_sb_mutation_refuse): graded on the bytes, the label, the tool's rc and chk_mxfs -n.
#   inject   (TEST ONLY) the label, and the primary's sb_lsn (which the kernel stamps on every logged superblock write,
#            xfs/libxfs/xfs_sb.c xfs_sb_write_verify), the quota inodes and flags, the stripe unit and width and
#            sb_meta_uuid written into the primary with tests/sb_field_diff.py set: graded on the bytes only (a
#            volume whose quota inodes name no inode is not one chk_mxfs passes, before the grow or after).
# ARMS, each on a fresh format: today (RESIZE_TODAY, the tool as it stood), ctl (RESIZE with RESIZE_MXFS_SB_FROM_IMAGE=0,
#   the same build with the fix off), fix (RESIZE as it runs by default).  SB_CTL_ENV and SB_FIX_ENV override the two
#   arms' environment ('-' for none; a build from before the fix was the default ran SB_CTL_ENV=- and
#   SB_FIX_ENV=RESIZE_MXFS_SB_FROM_IMAGE=1).  Each case's lines:
#   SBKEEP <lbs> <shape> <variant> <arm> tool=<rc> chk=<rc> dblocks=<got>/<want> agcount=<got>/<want>
#          P=<ok|LOST:fields> S1=<ok|BAD:fields> SN=<ok|BAD:fields|-> label=[<text>] lsn=<pre>-><post>
#   P   the primary before and after: only dblocks, agcount, fdblocks, crc and the MXFS run generation may change.
#   S1  AG 1's secondary after the grow against the primary after it: only what a secondary carries instead
#       (rootino, rbmino, rsumino, icount, ifree, inprogress, crc, the owner record and run generation) may differ.
#   SN  the same for the last new AG's secondary (shape d only), and fdblocks: a new AG's headers, its secondary
#       among them, are written before step 8b recounts sb_fdblocks from the AGFs, in every arm (a secondary's
#       counters are never read back: the kernel and chk_mxfs take the primary's, recounted from the AGFs).
# GRADE: every fix line ok on P, S1, SN and label, tool 0, geometry as the kernel's growfs would make it, and chk 0 on
#   natural; every today and ctl line LOST on P (the control reproduced; a control that keeps every byte makes the run
#   VACUOUS).  RESULT: PASS | FAIL | VACUOUS.
# Needs sudo -n (losetup, the tools on the loop device).  Images in a fresh mktemp -d under RSZ_WORKDIR (default /mxfs),
# sparse, removed at the end; the per-case sectors and outputs are kept in OUT (printed).
# BOUND: 24 cases, each a mkfs, a label, a resize and a chk of about a second each (resize_offline_check.sh: 96 such
# cases in 96 s idle) plus five sector reads: ~120 s idle; every tool call carries its own timeout of 120 s.
set -u
cd "$(dirname "$0")/.." || exit 2
RESIZE=${RESIZE:?RESIZE (the tool under test, with the fix)}
RESIZE_TODAY=${RESIZE_TODAY:?RESIZE_TODAY (the tool before the fix)}
CHK=${CHK:-tools/chk_mxfs}
MKFS=${MKFS:-tools/mkfs_mxfs}
ADMIN=${ADMIN:-tools/mxfs_admin}
SFD="python3 tests/sb_field_diff.py"
LBL=rszkeep
W=$(mktemp -d "${RSZ_WORKDIR:-/mxfs}/rszkeep.XXXXXX") || exit 2
OUT=${OUT:-/mxfs/evidence/$(date -u +%Y%m%dT%H%M%SZ)_rszkeep}
mkdir -p "$OUT" || exit 2
echo "=== resize_sb_keep_check resize=$RESIZE ($(md5sum "$RESIZE" | cut -c1-12)) today=$RESIZE_TODAY ($(md5sum "$RESIZE_TODAY" | cut -c1-12)) chk=$CHK mkfs=$MKFS admin=$ADMIN out=$OUT $(date -u +%FT%TZ) ==="
: > "$W/loops"
cleanup() {
    local l
    while read -r l; do [ -n "$l" ] && timeout 20 sudo -n losetup -d "$l" 2>/dev/null; done < "$W/loops"
    rm -rf -- "$W"
}
trap cleanup EXIT
# RESIZE_MXFS_TEST_LOOP / MXFS_OFF_TEST_LOOP: the offline tools refuse a loop device (it could be an image on shared
# storage another host also loops), except for a harness's own loops
st() { timeout 120 sudo -n env RESIZE_MXFS_TEST_LOOP=1 MXFS_OFF_TEST_LOOP=1 "$@"; }
geom() {  # <dev> -> off dblocks agblocks agcount (the tool's own dry run reads the platter)
    local out
    out=$(st "$RESIZE" -n -v "$1" 2>&1)
    echo "$(sed -n 's/.*xfs_data_offset=\([0-9]*\).*/\1/p' <<<"$out" | head -1) $(sed -n 's/.*dblocks=\([0-9]*\) agcount=\([0-9]*\) agblocks=\([0-9]*\).*/\1 \3 \2/p' <<<"$out" | head -1)"
}
rdsec() {  # <dev> <byte offset> <lbs> <file>
    st dd if="$1" of="$4" bs="$3" count=1 skip="$2" iflag=direct,skip_bytes status=none
    st chown "$(id -u)" "$4"
}
fails=0; ctl_kept=0; ncase=0
one() {  # <lbs> <shape> <variant> <arm>
    local lbs=$1 shape=$2 var=$3 arm=$4 tag="$1_$2_$3_$4" img l g off db ag ac lastlen new mx wantdb wantac
    local rc crc g2 db2 ac2 p s1 sn lab lsn0 lsn1 tool env=()
    img=$W/$tag.img; d=$OUT/$tag; mkdir -p "$d"
    ncase=$((ncase + 1))
    truncate -s 10G "$img"
    l=$(st losetup -f --show --direct-io=on -b "$lbs" "$img") || { echo "SBKEEP $lbs $shape $var $arm SETUP losetup"; fails=$((fails + 1)); return; }
    echo "$l" >> "$W/loops"
    st "$MKFS" -f "$l" > "$d/mkfs.txt" 2>&1 || { echo "SBKEEP $lbs $shape $var $arm SETUP mkfs"; fails=$((fails + 1)); return; }
    st "$ADMIN" -L "$LBL" "$l" > "$d/admin.txt" 2>&1 || { echo "SBKEEP $lbs $shape $var $arm SETUP mxfs_admin -L rc=$?: $(tail -1 "$d/admin.txt")"; fails=$((fails + 1)); return; }
    g=$(geom "$l"); off=${g%% *}; g=${g#* }; db=${g%% *}; g=${g#* }; ag=${g%% *}; ac=${g#* }
    lastlen=$(( db - (ac - 1) * ag ))
    if [ "$var" = inject ]; then
        st $SFD set "$l" "$off" "$lbs" lsn=0000000500001234 uquotino=0000000000000083 gquotino=0000000000000084 \
            pquotino=0000000000000085 qflags=0005 unit=00000010 width=00000040 \
            meta_uuid=0102030405060708090a0b0c0d0e0f10 > "$d/inject.txt" 2>&1 ||
            { echo "SBKEEP $lbs $shape $var $arm SETUP inject: $(tail -1 "$d/inject.txt")"; fails=$((fails + 1)); return; }
    fi
    case $shape in
        c) [ "$lastlen" -lt "$ag" ] || { echo "SBKEEP $lbs $shape $var $arm VACUOUS-SHAPE last AG whole ($lastlen of $ag)"; fails=$((fails + 1)); return; }
           new=$(( off + (db + (ag - lastlen) / 2) * 4096 )) ;;
        d) new=$(( off + ((ac + 1) * ag + 10) * 4096 )) ;;
    esac
    mx=$(( (new - off) / 4096 ))
    if [ $(( mx % ag )) -ge 64 ]; then wantac=$(( mx / ag + 1 )); wantdb=$mx
    else wantac=$(( mx / ag )); wantdb=$(( mx / ag * ag )); fi
    rdsec "$l" "$off" "$lbs" "$d/p_pre.bin"
    rdsec "$l" $(( off + ag * 4096 )) "$lbs" "$d/s1_pre.bin"
    truncate -s "$new" "$img"
    st losetup -c "$l"
    case $arm in
        today) tool=$RESIZE_TODAY ;;
        ctl)   tool=$RESIZE; [ "${SB_CTL_ENV:-RESIZE_MXFS_SB_FROM_IMAGE=0}" != - ] && env=(env "${SB_CTL_ENV:-RESIZE_MXFS_SB_FROM_IMAGE=0}") ;;
        fix)   tool=$RESIZE; [ "${SB_FIX_ENV:--}" != - ] && env=(env "$SB_FIX_ENV") ;;
    esac
    st "${env[@]}" "$tool" -v "$l" > "$d/resize.txt" 2>&1; rc=$?
    st "$CHK" -n "$l" > "$d/chk.txt" 2>&1; crc=$?
    g2=$(geom "$l"); g2=${g2#* }; db2=${g2%% *}; g2=${g2#* }; g2=${g2#* }; ac2=$g2
    rdsec "$l" "$off" "$lbs" "$d/p_post.bin"
    rdsec "$l" $(( off + ag * 4096 )) "$lbs" "$d/s1_post.bin"
    $SFD diff "$d/p_pre.bin" "$d/p_post.bin" --allow dblocks,agcount,fdblocks,crc,mxfs_gen > "$d/diff_p.txt" && p=ok ||
        p="LOST:$(sed -n 's/^SBDIFF .*outside_allowed=\([^ ]*\).*/\1/p' "$d/diff_p.txt")"
    $SFD diff "$d/p_post.bin" "$d/s1_post.bin" --allow rootino,rbmino,rsumino,icount,ifree,inprogress,crc,mxfs_owner,mxfs_gen > "$d/diff_s1.txt" && s1=ok ||
        s1="BAD:$(sed -n 's/^SBDIFF .*outside_allowed=\([^ ]*\).*/\1/p' "$d/diff_s1.txt")"
    sn=-
    if [ "${ac2:-0}" -gt "$ac" ]; then
        rdsec "$l" $(( off + (ac2 - 1) * ag * 4096 )) "$lbs" "$d/sn_post.bin"
        $SFD diff "$d/p_post.bin" "$d/sn_post.bin" --allow rootino,rbmino,rsumino,icount,ifree,inprogress,crc,mxfs_owner,mxfs_gen,fdblocks > "$d/diff_sn.txt" && sn=ok ||
            sn="BAD:$(sed -n 's/^SBDIFF .*outside_allowed=\([^ ]*\).*/\1/p' "$d/diff_sn.txt")"
    fi
    lab=$($SFD show "$d/p_post.bin" fname | sed -n 's/.*text=//p')
    lsn0=$($SFD show "$d/p_pre.bin" lsn | sed -n 's/.*lsn=//p'); lsn1=$($SFD show "$d/p_post.bin" lsn | sed -n 's/.*lsn=//p')
    echo "SBKEEP $lbs $shape $var $arm tool=$rc chk=$crc dblocks=${db2:-?}/$wantdb agcount=${ac2:-?}/$wantac P=$p S1=$s1 SN=$sn label=[$lab] lsn=$lsn0->$lsn1"
    if [ "$arm" = fix ]; then
        if [ "$rc" != 0 ] || [ "$p" != ok ] || [ "$s1" != ok ] || { [ "$shape" = d ] && [ "$sn" != ok ]; } ||
           [ "$lab" != "$LBL" ] || [ "$db2" != "$wantdb" ] || [ "$ac2" != "$wantac" ] ||
           { [ "$var" = natural ] && [ "$crc" != 0 ]; }; then
            fails=$((fails + 1)); echo "  FAIL fix $tag: $(tail -2 "$d/resize.txt" | tr '\n' ' ' | cut -c1-200) | chk: $(grep -m2 -a 'ERROR' "$d/chk.txt" | tr '\n' ' ' | cut -c1-200)"
        fi
    elif [ "$p" = ok ]; then
        ctl_kept=$((ctl_kept + 1)); echo "  control $tag kept every byte of the primary"
    fi
    timeout 20 sudo -n losetup -d "$l" 2>/dev/null
    rm -f -- "$img"
}
for lbs in 512 4096; do
    for shape in c d; do
        for var in natural inject; do
            for arm in today ctl fix; do
                one "$lbs" "$shape" "$var" "$arm"
            done
        done
    done
done
if [ "$fails" != 0 ]; then v=FAIL; elif [ "$ctl_kept" != 0 ]; then v=VACUOUS; else v=PASS; fi
echo "RESULT: $v resize_sb_keep_check cases=$ncase fails=$fails controls_keeping_every_byte=$ctl_kept out=$OUT"
[ "$v" = PASS ]
