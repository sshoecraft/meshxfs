#!/bin/bash
# tests/early_take_envcrc_probe.sh <workdir> [lbs] [byte]
#
# One case of tests/offline_writers_check.sh (ENVCRC) run alone, in both arms of chk_mxfs's early take
# (MXFS_OFF_EARLY_TAKE=0: the claim at the first write; 1: the claim right after the snapshot), printing the lines
# of each run's output that say what happened to the claim and to the envelope.  ENVCRC breaks one envelope byte
# (default 12, the stored CRC) and expects chk_mxfs -y to recompute the envelope's CRC (rc 1) with its own mark noted
# and cleared.  Byte 4000 (a reserved byte, the case's old choice) is refused by the envelope proof in both arms:
# rc 4, 'reserved bytes ... not all zero', nothing written (measured 2026-11-28).
#
# Images go in <workdir> (a directory the caller made; this script removes nothing in it), each a sparse 10 GiB
# file on a direct-I/O loop, detached at the end.  CHK and MKFS name the binaries (default tools/).  Needs sudo -n.
# BOUND: per arm one format, three tool runs and a patch, a few seconds each: 30 s measured for both arms.
set -u
cd "$(dirname "$0")/.." || exit 2
W=${1:?workdir}
LBS=${2:-512}
OFF=${3:-12}
CHK=${CHK:-tools/chk_mxfs}
MKFS=${MKFS:-tools/mkfs_mxfs}
st() { timeout 60 sudo -n env MXFS_OFF_TEST_LOOP=1 RESIZE_MXFS_TEST_LOOP=1 MXFS_OFF_BOOT_RECORD="$W/boots" "$@"; }
for et in 0 1; do
    img=$W/envcrc_e$et.img
    truncate -s 10G "$img"
    l=$(st losetup -f --show --direct-io=on -b "$LBS" "$img") || { echo "loop failed"; exit 2; }
    st "$MKFS" -f "$l" > "$W/mkfs_e$et.txt" 2>&1 || { echo "mkfs failed (arm $et)"; st losetup -d "$l"; exit 2; }
    st "$CHK" -y "$l" > "$W/chk0_e$et.txt" 2>&1     # the fresh format's lazy counter, first
    st python3 -c 'import os,sys; fd=os.open(sys.argv[1],os.O_RDWR); o=int(sys.argv[2]); b=bytearray(os.pread(fd,1,o)); b[0]^=0x5a; os.pwrite(fd,bytes(b),o); os.fsync(fd)' "$l" "$OFF"
    st env MXFS_OFF_EARLY_TAKE=$et "$CHK" -y "$l" > "$W/chk_e$et.txt" 2>&1; rc=$?
    st "$CHK" -n "$l" > "$W/chkn_e$et.txt" 2>&1; rn=$?
    echo "== early_take=$et chk_y_rc=$rc chk_n_rc=$rn (full output $W/chk_e$et.txt)"
    grep -n -E "claimed|MXFS super|REPAIRED|DAMAGED|envelope|refused|no write|sb_inprogress|own claim|not what|second source|changed" "$W/chk_e$et.txt" | head -16 | cut -c1-240
    st losetup -d "$l"
done
