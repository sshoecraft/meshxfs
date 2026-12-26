#!/bin/bash
# tests/chk_record_tail_claim_check.sh <label> -- chk_mxfs's record-tail repair on a 4096-byte volume writes nothing it
# read before its claim.  Loop devices on this host, no module, no node.
#
# WHY.  D-CHK-RECORD-TAIL-REPAIR-WRITES-PRE-CLAIM-DISKLOCK-CHUNKS-4KN: scan_record_tails read a record region in 1 MiB
# chunks and, when a block of the chunk had a nonzero tail, wrote the WHOLE chunk back.  write_at takes the offline run
# claim at the run's first write, so that megabyte was read before the claim: a record another node wrote into it after
# the claim's second look (a mounting node's heartbeat slot claim) was put back as chk had read it.
#
# HOW.  Two direct-I/O loop devices with 4096-byte logical blocks over one image stand in for two nodes (neither sees
# the other's page cache).  On a fresh format a nonzero tail is planted in block 200 of the disklock region (the same
# megabyte as the 64 heartbeat slots).  chk_mxfs -y runs on the first loop and is held right after its claim
# (CHK_MXFS_TEST_HOLD=claimed); in the hold the second loop writes a record into heartbeat slot 9's block and another
# into block 200 itself (its tail left nonzero), as a node that had read the superblock before the mark would.  The
# writer is this harness, not a mount: what is graded is which image of those blocks chk's repair leaves, read back
# from the device after the run:
#   kept      the record is the one written in the hold
#   reverted  the record is what the block held before the run
# ARMS
#   control_old   the binary from before the fix (CHK_OLD)                       expect both records reverted
#   control_env   the binary under test with CHK_MXFS_TAIL_REREAD=0             expect both records reverted
#   fix           the binary under test                                          expect both kept, the tail zero,
#                                                                                "REPAIRED: disklock region: 1 block"
#   fix_plain     the binary under test, no hold and nothing written beside it  expect the tail zero, both records
#                                                                                unchanged, a following chk -n saying
#                                                                                "Record block tails ... OK"
# A held arm counts only when the hold was seen and both writes read back from the device before the hold ended
# (held=1 in_hold_writes=2): a record that never landed would read "reverted" in every arm.
# Prints one RECTAIL line per arm and 'RESULT: PASS|FAIL chk_record_tail_claim_check ...'.  Exit 0 PASS, 1 FAIL,
# 2 INFRA.  Needs sudo -n (loop devices; the tools format and check block devices).
#   CHK      the binary under test       (default tools/chk_mxfs)
#   CHK_OLD  the binary before the fix   (default /mxfs/evidence/tools/offw_1127c/chk_mxfs; when it is not there the
#            arm is SKIPPED and the run FAILS: a control that did not run proves nothing)
#   MKFS     formats every arm's volume  (default tools/mkfs_mxfs)
# Images in a fresh mktemp -d under RECTAIL_WORKDIR (default /var/tmp), removed at the end; the tools' output stays in
# /mxfs/evidence/<stamp>_rectail_<label>.
# BOUND.  Measured 2026-11-27 on this host with four lap queues running (label fk_1127a): a held arm 7-8 s (the hold
# is HOLD = 6 s of it; a format, three checks and eight block reads or writes are the rest), the plain arm 1 s, the
# run 23 s.  Every call carries CALL (5 s, no call took 1 s; the held check HOLD + CALL), and the run is bounded at
# 2 x 23 = 46 s.
set -u
LABEL=${1:?label}
cd "$(dirname "$0")/.." || exit 2
CHK=${CHK:-tools/chk_mxfs}
CHK_OLD=${CHK_OLD:-/mxfs/evidence/tools/offw_1127c/chk_mxfs}
MKFS=${MKFS:-tools/mkfs_mxfs}
HOLD=6
CALL=5
BOUND=46
LBS=4096
STAMP=$(date -u +%Y%m%dT%H%M%SZ)
OUT=/mxfs/evidence/${STAMP}_rectail_$LABEL
[ -x "$CHK" ] && [ -x "$MKFS" ] || { echo "ABORT: name the tools (CHK, MKFS)"; exit 2; }
sudo -n true 2>/dev/null || { echo "ABORT: sudo -n is not available (the loop devices)"; exit 2; }
mkdir -p "$OUT" || exit 2
W=$(mktemp -d "${RECTAIL_WORKDIR:-/var/tmp}/rectail.XXXXXX") || exit 2
: > "$W/loops"
: > "$W/timeouts"
cleanup() {
    local l
    # only a loop still backed by one of this run's images (a loop number detached earlier may be another harness's)
    while read -r l; do
        [ -n "$l" ] || continue
        case "$(losetup -n -O BACK-FILE "$l" 2>/dev/null)" in "$W"/*) timeout 20 sudo -n losetup -d "$l" 2>/dev/null ;; esac
    done < "$W/loops"
    rm -rf -- "$W"
}
trap cleanup EXIT
BOOTS=$W/boots
fails=0
T0=$(date +%s)
# every tool call: its own timeout, the harness's loop allowed, this run's own boot record.  A timeout is recorded in
# a file: the arms run in subshells
st() {
    local t=$1 rc; shift
    timeout "$t" sudo -n env MXFS_OFF_TEST_LOOP=1 MXFS_OFF_BOOT_RECORD="$BOOTS" "$@"; rc=$?
    [ "$rc" = 124 ] && echo "$t s: $*" >> "$W/timeouts"
    return "$rc"
}
newloop() { local l; l=$(st "$CALL" losetup -f --show --direct-io=on -b "$LBS" "$1") || return 1; echo "$l" >> "$W/loops"; echo "$l"; }
show() { st "$CALL" python3 tests/rec_block_io.py "$1" "$2" "$LBS" show; }
recof() { sed -n 's/^rec=\([0-9a-f]*\) .*/\1/p' <<< "$1"; }
tailof() { sed -n 's/.* tail=\([a-z]*\)$/\1/p' <<< "$1"; }
# what a record of 512 bytes of one value hashes to
pat() { head -c 512 /dev/zero | tr '\0' "$1" | sha256sum | cut -c1-16; }
PAT_HB=$(pat '\267')      # 0xB7: the record written into heartbeat slot 9 in the hold
PAT_TB=$(pat '\247')      # 0xA7: the record written into the block with the planted tail

arm() {  # <tag> <chk binary> <held: 1|0> [VAR=value ...]: one fresh volume, one repair
    local tag=$1 chk=$2 held=$3; shift 3
    local img=$W/$tag.img l1 l2 dl offh offt h0 t0 h1 t1 rc=0 hb tb t w0 pid claimed=0 heldseen=0 landed=0
    w0=$(date +%s)
    truncate -s 10G "$img" || return 1
    l1=$(newloop "$img") || { echo "RECTAIL $tag INFRA no loop"; return 1; }
    st "$CALL" "$MKFS" -f "$l1" > "$OUT/$tag.mkfs" 2>&1 || { echo "RECTAIL $tag INFRA mkfs failed: $(tail -1 "$OUT/$tag.mkfs")"; return 1; }
    l2=$(newloop "$img") || { echo "RECTAIL $tag INFRA no second loop"; return 1; }
    # the envelope's disklock_offset: the u64 at byte 64 of struct mxfs_ondisk_super
    dl=$(st "$CALL" python3 -c 'import os,struct,sys; fd=os.open(sys.argv[1],os.O_RDONLY); print(struct.unpack_from("<Q", os.pread(fd,4096,0), 64)[0])' "$l2") || return 1
    offh=$((dl + 9 * LBS)); offt=$((dl + 200 * LBS))
    st "$CALL" "$chk" -n "$l1" > "$OUT/$tag.chk_before" 2>&1
    grep -q '^Record block tails \.* OK' "$OUT/$tag.chk_before" || { echo "RECTAIL $tag INFRA the fresh format's tails are not OK"; return 1; }
    st "$CALL" python3 tests/rec_block_io.py "$l2" "$offt" "$LBS" tail 0x5a || { echo "RECTAIL $tag INFRA the tail was not planted"; return 1; }
    h0=$(recof "$(show "$l2" "$offh")"); t0=$(recof "$(show "$l2" "$offt")")
    if [ "$held" = 1 ]; then
        st $((HOLD + CALL)) env CHK_MXFS_TEST_HOLD=claimed:$HOLD "$@" "$chk" -y "$l1" > "$OUT/$tag.chk_y" 2>&1 &
        pid=$!
        # the hold is announced on stderr the moment the claim is taken; 5 s is the wait for a 1-2 s check to reach it
        for t in $(seq 1 50); do
            grep -q 'TEST HOLD at claimed for' "$OUT/$tag.chk_y" 2>/dev/null && { heldseen=1; break; }
            sleep 0.1
        done
        if [ "$heldseen" = 1 ]; then
            st "$CALL" python3 tests/rec_block_io.py "$l2" "$offh" "$LBS" record 0xb7
            st "$CALL" python3 tests/rec_block_io.py "$l2" "$offt" "$LBS" record 0xa7
            # both on the device, read back while chk is still held
            [ "$(recof "$(show "$l2" "$offh")")" = "$PAT_HB" ] && landed=$((landed+1))
            [ "$(recof "$(show "$l2" "$offt")")" = "$PAT_TB" ] && landed=$((landed+1))
            grep -q 'TEST HOLD at claimed over' "$OUT/$tag.chk_y" && landed=late
        fi
        wait "$pid"; rc=$?
    else
        st "$CALL" env "$@" "$chk" -y "$l1" > "$OUT/$tag.chk_y" 2>&1; rc=$?
    fi
    h1=$(show "$l2" "$offh"); t1=$(show "$l2" "$offt")
    echo "before: hb=$h0 tb=$t0  after: hb=[$h1] tb=[$t1]  written in the hold: hb=$PAT_HB tb=$PAT_TB" > "$OUT/$tag.blocks"
    hb=other; tb=other
    if [ "$held" = 1 ]; then
        [ "$(recof "$h1")" = "$PAT_HB" ] && hb=kept
        [ "$(recof "$h1")" = "$h0" ] && hb=reverted
        [ "$(recof "$t1")" = "$PAT_TB" ] && tb=kept
        [ "$(recof "$t1")" = "$t0" ] && tb=reverted
    else
        [ "$(recof "$h1")" = "$h0" ] && hb=unchanged
        [ "$(recof "$t1")" = "$t0" ] && tb=unchanged
    fi
    grep -q 'claimed .* for the repair' "$OUT/$tag.chk_y" && claimed=1
    st "$CALL" "$chk" -n "$l2" > "$OUT/$tag.chk_after" 2>&1
    echo "RECTAIL $tag chk_rc=$rc claimed=$claimed held=$heldseen in_hold_writes=$landed hb_slot_record=$hb tail_block_record=$tb tail=$(tailof "$t1")" \
         "repaired_lines=$(grep -c 'REPAIRED: disklock region: 1 block tail(s) zeroed' "$OUT/$tag.chk_y")" \
         "after_tails=$(sed -n 's/^Record block tails \.* \([A-Z]*\) .*/\1/p' "$OUT/$tag.chk_after")" \
         "wall=$(( $(date +%s) - w0 ))s"
    timeout 20 sudo -n losetup -d "$l1" "$l2" 2>/dev/null
}
want() {  # <arm line> <field=value> ...
    local line=$1 f; shift
    for f in "$@"; do
        case " $line " in *" $f "*) ;; *) echo "  FAIL ${line%% chk_rc*}: wanted $f"; fails=$((fails+1)) ;; esac
    done
}

if [ -x "$CHK_OLD" ]; then
    L=$(arm control_old "$CHK_OLD" 1); echo "$L"
    want "$L" claimed=1 held=1 in_hold_writes=2 hb_slot_record=reverted tail_block_record=reverted tail=zero
else
    echo "RECTAIL control_old SKIPPED: $CHK_OLD is not there"; fails=$((fails+1))
fi
L=$(arm control_env "$CHK" 1 CHK_MXFS_TAIL_REREAD=0); echo "$L"
want "$L" claimed=1 held=1 in_hold_writes=2 hb_slot_record=reverted tail_block_record=reverted tail=zero
L=$(arm fix "$CHK" 1); echo "$L"
want "$L" claimed=1 held=1 in_hold_writes=2 hb_slot_record=kept tail_block_record=kept tail=zero repaired_lines=1
L=$(arm fix_plain "$CHK" 0); echo "$L"
want "$L" claimed=1 hb_slot_record=unchanged tail_block_record=unchanged tail=zero repaired_lines=1 after_tails=OK
WALL=$(( $(date +%s) - T0 ))
NT=$(grep -c '' "$W/timeouts")
[ "$NT" = 0 ] || { echo "  FAIL $NT call(s) timed out: $(tr '\n' ';' < "$W/timeouts" | cut -c1-300)"; fails=$((fails+1)); }
[ "$WALL" -le "$BOUND" ] || { echo "  FAIL the run took $WALL s, over its $BOUND s bound"; fails=$((fails+1)); }
if [ "$fails" = 0 ]; then
    echo "RESULT: PASS chk_record_tail_claim_check label=$LABEL chk=$CHK chk_old=$CHK_OLD wall=${WALL}s evidence=$OUT"
    exit 0
fi
echo "RESULT: FAIL chk_record_tail_claim_check label=$LABEL fails=$fails chk=$CHK chk_old=$CHK_OLD wall=${WALL}s evidence=$OUT"
exit 1
