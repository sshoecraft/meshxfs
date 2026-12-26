#!/bin/bash
# tests/chk_auto_wait_check.sh <label> -- a boot-time chk_mxfs -a that leaves the repair to another node's run waits
# for that run's mark to clear before it exits.  Loop devices on this host, no module, no node.
#
# WHY.  D-MOUNT-ON-OFFLINE-MARK-EFSCORRUPTED-NAMES-RESIZE: at boot every node runs fsck.mxfs (chk_mxfs -a) at once; one
# claims the volume and repairs, the others are refused by its mark and exit 0 "another offline writer holds", and the
# mount each then does lands in the winner's mark and fails.  chk_auto_wait_mark (tools/chk_mxfs.c) now reads the
# primary superblock from the platter every half second until the mark clears, bounded at 22 s (twice a whole offline
# run on a volume that needs no repair); CHK_MXFS_AUTO_WAIT_S=0 is the control (no wait, as before).
#
# HOW.  Two direct-I/O loop devices over one image stand in for two nodes.  Per arm, a fresh format whose lazy
# sb_fdblocks the first chk -y settles, then the primary's sb_fdblocks set off by 1000 (CRC refreshed) so both runs
# want to repair.  Run A, chk_mxfs -y on the first loop, is held right after its claim (CHK_MXFS_TEST_HOLD=claimed:HOLD)
# with its mark on the platter; run B, chk_mxfs -a on the second loop, starts inside the hold.  After B returns, the
# primary superblock's sb_inprogress is read from the platter: what a mount B's boot did next would meet.
#   fix       B exits 0 after printing that it waits and that the mark cleared; B's wall >= half the hold; the mark is
#             clear when B returns.
#   control   B exits 0 at once (no wait line); the mark still stands when B returns (A still held).
# Both arms: A then finishes (rc 1, repaired) and chk_mxfs -n is clean.
# Prints one AUTOWAIT line per arm and block size, then 'RESULT: PASS|FAIL chk_auto_wait_check ...'.  Exit 0 PASS,
# 1 FAIL, 2 INFRA.  Needs sudo -n (loop devices).
#   CHK   the binary under test (default tools/chk_mxfs)    MKFS  formats each volume (default tools/mkfs_mxfs)
# BOUND.  Each arm: a format, a settling chk, the patch and a hold of HOLD = 8 s, a few 1-2 s checks: ~13 s; four arms
# ~52 s, bounded at 2 x 52 = 104 s.  Every call carries CALL (5 s); A's call HOLD + CALL; B's call the 22 s wait + CALL.
set -u
LABEL=${1:?label}
cd "$(dirname "$0")/.." || exit 2
CHK=${CHK:-tools/chk_mxfs}
MKFS=${MKFS:-tools/mkfs_mxfs}
HOLD=8
CALL=5
WAITB=22
BOUND=104
STAMP=$(date -u +%Y%m%dT%H%M%SZ)
OUT=/mxfs/evidence/${STAMP}_autowait_$LABEL
[ -x "$CHK" ] && [ -x "$MKFS" ] || { echo "ABORT: name the tools (CHK, MKFS)"; exit 2; }
sudo -n true 2>/dev/null || { echo "ABORT: sudo -n is not available (the loop devices)"; exit 2; }
mkdir -p "$OUT" || exit 2
W=$(mktemp -d "${AUTOWAIT_WORKDIR:-/var/tmp}/autowait.XXXXXX") || exit 2
: > "$W/loops"
: > "$W/timeouts"
cleanup() {
    local l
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
st() {
    local t=$1 rc; shift
    timeout "$t" sudo -n env MXFS_OFF_TEST_LOOP=1 RESIZE_MXFS_TEST_LOOP=1 MXFS_OFF_BOOT_RECORD="$BOOTS" "$@"; rc=$?
    [ "$rc" = 124 ] && echo "$t s: $*" >> "$W/timeouts"
    return "$rc"
}
newloop() { local l; l=$(st "$CALL" losetup -f --show --direct-io=on -b "$1" "$2") || return 1; echo "$l" >> "$W/loops"; echo "$l"; }
# the primary superblock's byte offset (the envelope's xfs_data_offset), from resize_mxfs's dry run
sboff() { st "$CALL" tools/resize_mxfs -n -v "$1" 2>&1 | sed -n 's/.*xfs_data_offset=\([0-9]*\).*/\1/p' | head -1; }
inprog() {  # <loop> <off>: sb_inprogress as the platter holds it
    st "$CALL" python3 -c 'import mmap,os,sys; fd=os.open(sys.argv[1],os.O_RDONLY|os.O_DIRECT); m=mmap.mmap(-1,4096); os.preadv(fd,[m],int(sys.argv[2])); print(m[126])' "$1" "$2"
}

arm() {  # <tag> <lbs> [VAR=value ...]: one fresh volume, A held, B -a beside it
    local tag=$1 lbs=$2; shift 2
    local img=$W/$tag.img l1 l2 off pid t arc brc heldseen=0 b0 bwall ipb waitl clearl n
    truncate -s 10G "$img" || return 1
    l1=$(newloop "$lbs" "$img") || { echo "AUTOWAIT $tag INFRA no loop"; return 1; }
    st "$CALL" "$MKFS" -f "$l1" > "$OUT/$tag.mkfs" 2>&1 || { echo "AUTOWAIT $tag INFRA mkfs failed: $(tail -1 "$OUT/$tag.mkfs")"; return 1; }
    l2=$(newloop "$lbs" "$img") || { echo "AUTOWAIT $tag INFRA no second loop"; return 1; }
    off=$(sboff "$l1")
    [ -n "$off" ] || { echo "AUTOWAIT $tag INFRA no xfs_data_offset"; return 1; }
    st "$CALL" "$CHK" -y "$l1" > "$OUT/$tag.chk0" 2>&1          # settles a fresh format's lazy sb_fdblocks
    st "$CALL" python3 tools/xfs_block_patch.py "$l1" "$off" "$lbs" 224 144 8 -1000 > "$OUT/$tag.patch" 2>&1 ||
        { echo "AUTOWAIT $tag INFRA the superblock patch failed"; return 1; }
    st $((HOLD + CALL)) env CHK_MXFS_TEST_HOLD=claimed:$HOLD "$CHK" -y "$l1" > "$OUT/$tag.a" 2>&1 &
    pid=$!
    for t in $(seq 1 50); do
        grep -q 'TEST HOLD at claimed for' "$OUT/$tag.a" 2>/dev/null && { heldseen=1; break; }
        sleep 0.1
    done
    b0=$(date +%s%N)
    st $((WAITB + CALL)) env "$@" "$CHK" -a "$l2" > "$OUT/$tag.b" 2>&1; brc=$?
    bwall=$(( ($(date +%s%N) - b0) / 1000000 ))
    ipb=$(inprog "$l2" "$off")
    wait "$pid"; arc=$?
    st "$CALL" "$CHK" -n "$l2" > "$OUT/$tag.chk_n" 2>&1; n=$?
    waitl=$(grep -c 'waiting up to .* for its run to end' "$OUT/$tag.b")
    clearl=$(grep -c "the other run's mark cleared after" "$OUT/$tag.b")
    echo "AUTOWAIT $tag held=$heldseen a_rc=$arc b_rc=$brc b_wall_ms=$bwall b_wait_line=$waitl b_cleared_line=$clearl" \
         "b_left=$(grep -c 'another offline writer holds' "$OUT/$tag.b") mark_when_b_returned=$ipb chk_n=$n" \
         "owner=[$(sed -n 's/^chk_mxfs: \(.*\) holds the volume (host \([^)]*\)).*/\1 \2/p' "$OUT/$tag.b" | head -1)]"
    timeout 20 sudo -n losetup -d "$l1" "$l2" 2>/dev/null
}
want() {  # <arm line> <field=value> ...
    local line=$1 f; shift
    for f in "$@"; do
        case " $line " in *" $f "*) ;; *) echo "  FAIL ${line%% held=*}: wanted $f"; fails=$((fails+1)) ;; esac
    done
}
wall_at_least() {  # <arm line> <ms>
    local v; v=$(sed -n 's/.* b_wall_ms=\([0-9]*\) .*/\1/p' <<< "$1")
    [ -n "$v" ] && [ "$v" -ge "$2" ] || { echo "  FAIL ${1%% held=*}: b_wall_ms=$v, wanted >= $2"; fails=$((fails+1)); }
}
wall_under() {  # <arm line> <ms>
    local v; v=$(sed -n 's/.* b_wall_ms=\([0-9]*\) .*/\1/p' <<< "$1")
    [ -n "$v" ] && [ "$v" -lt "$2" ] || { echo "  FAIL ${1%% held=*}: b_wall_ms=$v, wanted < $2"; fails=$((fails+1)); }
}

for lbs in 512 4096; do
    L=$(arm "control_$lbs" "$lbs" CHK_MXFS_AUTO_WAIT_S=0); echo "$L"
    want "$L" held=1 a_rc=1 b_rc=0 b_wait_line=0 b_cleared_line=0 b_left=1 mark_when_b_returned=1 chk_n=0
    wall_under "$L" $((HOLD * 1000 / 2))
    L=$(arm "fix_$lbs" "$lbs"); echo "$L"
    want "$L" held=1 a_rc=1 b_rc=0 b_wait_line=1 b_cleared_line=1 b_left=1 mark_when_b_returned=0 chk_n=0
    wall_at_least "$L" $((HOLD * 1000 / 2))
done
WALL=$(( $(date +%s) - T0 ))
NT=$(grep -c '' "$W/timeouts")
[ "$NT" = 0 ] || { echo "  FAIL $NT call(s) timed out: $(tr '\n' ';' < "$W/timeouts" | cut -c1-300)"; fails=$((fails+1)); }
[ "$WALL" -le "$BOUND" ] || { echo "  FAIL the run took $WALL s, over its $BOUND s bound"; fails=$((fails+1)); }
if [ "$fails" = 0 ]; then
    echo "RESULT: PASS chk_auto_wait_check label=$LABEL chk=$CHK wall=${WALL}s evidence=$OUT"
    exit 0
fi
echo "RESULT: FAIL chk_auto_wait_check label=$LABEL fails=$fails chk=$CHK wall=${WALL}s evidence=$OUT"
exit 1
