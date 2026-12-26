#!/bin/bash
# tests/resize_offline_check.sh -- resize_mxfs against the four growth shapes, on loop devices on this host, no module,
# no node: what the tool writes and what chk_mxfs makes of it.
#
# WHY.  D-RESIZE-MXFS-LEAVES-OLD-LAST-AG-SHORT-SO-THE-GROWN-VOLUME-WONT-MOUNT: resize_mxfs added AGs after a short last
# AG without extending it, so the kernel refused the grown volume (xfs_validate_ag_length), and chk_mxfs called it
# clean.  The rig lap (tests/envelope_region_lap.sh MODE=resize) proves a mount; this proves the tool's arithmetic and
# the checker on every shape in seconds, before a rig run is spent.
#
# SHAPES (each formatted fresh, 10 GiB of image, then the image grown and the loop device's capacity refreshed):
#   a  the old last AG short, growth past several AGs (the measured case)
#   b  the old size an exact multiple of the AG size (mkfs -d caps the data area at k AGs)
#   c  growth smaller than what fills the old last AG
#   d  growth that leaves a remainder below the 64-block minimum AG after the whole AGs
# For each, at 512- and 4096-byte logical blocks: the tool under test (RESIZE, default tools/resize_mxfs) must exit 0
# and leave chk_mxfs -n exit 0 with the superblock's dblocks/agcount the shape predicts.  With RESIZE_CONTROL set (the
# old binary), the control runs the same shapes and its outcome is printed beside (not graded: it is the defect); and
# shape a's control image is then handed to the tool under test with no growth, which must repair it (chk 0).
#
# Then the old last AG's free-space trees crafted two levels deep (CRAFT lines), runs stopped at every stage and run
# again, the device grown again between the two, and (with RESIZE_CONTROL) stopped repair-only runs (RSTOP lines):
# see the sections below.
#
# Prints 'SHAPE <lbs> <shape> tool=<rc> chk=<rc> dblocks=<got>/<want> agcount=<got>/<want> ...' per case, then
# 'RESULT: PASS|FAIL resize_offline_check ...'.  Needs sudo -n (losetup, and the tools on the loop device).
# Images live in a fresh mktemp -d under /mxfs (sparse, a few MB each written), removed at the end.
# BOUND: 96 cases with RESIZE_CONTROL ran in 96 s (2026-11-21); each case is a mkfs and one to three resizes and
# chks of about a second each.  Every tool call carries its own timeout of 120 s.
set -u
cd "$(dirname "$0")/.." || exit 2
RESIZE=${RESIZE:-tools/resize_mxfs}
CONTROL=${RESIZE_CONTROL:-}
CHK=${CHK:-tools/chk_mxfs}
MKFS=${MKFS:-tools/mkfs_mxfs}
AGBT="python3 tests/agbt_tool.py"
# RSZ_WORKDIR: where the sparse images go (default /mxfs).  /mxfs is the rig's sda, which other lanes' laps load: a run
# there on 2026-11-22 under a loadavg of 38 took over 4 min for its first two cases, against 96 s for all of them idle.
W=$(mktemp -d "${RSZ_WORKDIR:-/mxfs}/rszchk.XXXXXX") || exit 2
fails=0
# every loop device this run attaches is listed in a file, not a shell array: mkcase runs inside $(...), and an array
# appended there never reached the trap (2026-11-20: three runs left 123 loops over deleted 10-20 GiB images and
# filled /mxfs, the rig's evidence disk).  Each case detaches its loop and removes its image when it ends; the trap
# detaches whatever is left.
: > "$W/loops"
cleanup() {
    local l
    # only a loop still backed by one of this run's images (a removed image reads "<path> (deleted)"): a loop number a
    # case detached long ago may be another harness's device by now, and detaching it there takes that harness's
    # volume away under its tool (measured 2026-11-27: this exit detached tests/offline_writers_check.sh's loop while
    # its stalled chk_mxfs held it; that run's next chk_mxfs -n then found no device)
    while read -r l; do
        [ -n "$l" ] || continue
        case "$(losetup -n -O BACK-FILE "$l" 2>/dev/null)" in "$W"/*) timeout 20 sudo -n losetup -d "$l" 2>/dev/null ;; esac
    done < "$W/loops"
    rm -rf -- "$W"
}
trap cleanup EXIT
drop_case() {  # <loop> <img>: the case's loop detached and its image removed
    timeout 20 sudo -n losetup -d "$1" 2>/dev/null
    rm -f -- "$2"
}
# RESIZE_MXFS_TEST_LOOP: resize_mxfs refuses a loop device (it could be an image on shared storage that a run on
# another host also loops), except for this harness's own loops
# (the boot record a marking run lists its boot in, and -r asks for, is this harness's own file, never the host's
# /var/lib/mxfs one: tools/mxfs_offline.h THIS MACHINE'S BOOTS)
st() { timeout 120 sudo -n env RESIZE_MXFS_TEST_LOOP=1 MXFS_OFF_BOOT_RECORD="$W/boots" "$@"; }
# geometry of a formatted device, from the tool's own dry run: off dblocks agblocks agcount
geom() {
    local out
    out=$(st "$RESIZE" -n -v "$1" 2>&1)
    echo "$(sed -n 's/.*xfs_data_offset=\([0-9]*\).*/\1/p' <<<"$out" | head -1) $(sed -n 's/.*dblocks=\([0-9]*\) agcount=\([0-9]*\) agblocks=\([0-9]*\).*/\1 \3 \2/p' <<<"$out" | head -1)"
}
# the superblock's dblocks and agcount after the run, read the same way (the dry run reads the platter)
sbnow() {
    local out
    out=$(st "$RESIZE" -n -v "$1" 2>&1)
    sed -n 's/.*dblocks=\([0-9]*\) agcount=\([0-9]*\) agblocks=.*/\1 \2/p' <<<"$out" | head -1
}
mkcase() {  # <lbs> <img> <mkfs args...>: prints the loop device
    local lbs=$1 img=$2 l
    shift 2
    truncate -s 10G "$img"
    l=$(st losetup -f --show --direct-io=on -b "$lbs" "$img") || return 1
    echo "$l" >> "$W/loops"
    st "$MKFS" -f "$@" "$l" > "$img.mkfs" 2>&1 || { echo "MKFSFAIL"; return 1; }
    echo "$l"
}
grow_to() {  # <img> <loop> <bytes>
    truncate -s "$2" "$1" 2>/dev/null
    truncate -s "$3" "$1"
    st losetup -c "$2"
}
run_shape() {  # <tool> <lbs> <shape> <tag>: prints the SHAPE line; returns 0 when graded clean
    local tool=$1 lbs=$2 shape=$3 tag=$4 img l g off db ag ac new wantdb wantac rc crc got lastlen cap
    img=$W/$tag.img
    cap=()
    if [ "$shape" = b ]; then
        # cap the data area at 3 whole AGs: mkfs picks agblocks from the capped size, so cap again with the agblocks
        # the capped format chose until its last AG is whole (a few rounds)
        local try=0 dbb acb
        l=$(mkcase "$lbs" "$img") || { echo "SHAPE $lbs $shape $tag setup failed"; return 1; }
        g=$(geom "$l"); ag=$(cut -d' ' -f3 <<<"$g")
        while [ "$try" -lt 6 ]; do
            st losetup -d "$l"; rm -f "$img"
            cap=(-d $(( 3 * ag * 4096 )))
            l=$(mkcase "$lbs" "$img" "${cap[@]}") || { echo "SHAPE $lbs $shape $tag setup failed"; return 1; }
            g=$(geom "$l"); dbb=$(cut -d' ' -f2 <<<"$g"); ag=$(cut -d' ' -f3 <<<"$g"); acb=$(cut -d' ' -f4 <<<"$g")
            [ $(( dbb - (acb - 1) * ag )) = "$ag" ] && break
            try=$((try + 1))
        done
        st losetup -d "$l"; rm -f "$img"
    fi
    l=$(mkcase "$lbs" "$img" "${cap[@]}") || { echo "SHAPE $lbs $shape $tag setup failed"; return 1; }
    LASTLOOP=$l; LASTIMG=$img
    g=$(geom "$l"); off=${g%% *}; g=${g#* }; db=${g%% *}; g=${g#* }; ag=${g%% *}; ac=${g#* }
    lastlen=$(( db - (ac - 1) * ag ))
    case $shape in
        a) new=$(( off + ((ac + 1) * ag + ag / 2) * 4096 )) ;;
        b) [ "$lastlen" = "$ag" ] || { echo "SHAPE $lbs $shape $tag VACUOUS: the capped format's last AG is $lastlen of $ag blocks"; return 1; }
           # past the image's size (the envelope records the whole device under -d) by two AGs and a half
           new=$(( $(stat -c %s "$img") + (2 * ag + ag / 2) * 4096 )) ;;
        # halfway to filling the last AG
        c) new=$(( off + (db + (ag - lastlen) / 2) * 4096 )) ;;
        d) new=$(( off + ((ac + 1) * ag + 10) * 4096 )) ;;
    esac
    # what the kernel's growfs makes of the same space (xfs_growfs_data_private): a remainder of at least
    # XFS_MIN_AG_BLOCKS (64) is a last AG, a smaller one is rounded off.
    mx=$(( (new - off) / 4096 ))
    if [ $(( mx % ag )) -ge 64 ]; then wantac=$(( mx / ag + 1 )); wantdb=$mx
    else wantac=$(( mx / ag )); wantdb=$(( mx / ag * ag )); fi
    grow_to "$img" "$l" "$new"
    st "$tool" -v "$l" > "$img.resize" 2>&1; rc=$?
    st "$CHK" -n "$l" > "$img.chk" 2>&1; crc=$?
    got=$(sbnow "$l")
    echo "SHAPE $lbs $shape $tag tool=$rc chk=$crc dblocks=${got% *}/$wantdb agcount=${got#* }/$wantac lastlen=$lastlen agblocks=$ag $(grep -m1 -o 'AG [0-9]*: AG[FI] length [^;]*' "$img.chk" | head -1)"
    LASTLOOP=$l; LASTIMG=$img
    [ "$rc" = 0 ] && [ "$crc" = 0 ] && [ "${got% *}" = "$wantdb" ] && [ "${got#* }" = "$wantac" ]
}

for lbs in 512 4096; do
    for shape in a b c d; do
        LASTLOOP=""; LASTIMG=""
        if run_shape "$RESIZE" "$lbs" "$shape" "new_${lbs}_$shape"; then :; else
            fails=$((fails + 1)); echo "  FAIL new $lbs $shape: $(tail -3 "$W/new_${lbs}_$shape.img.resize" | tr '\n' ' ' | cut -c1-300) | chk: $(grep -m3 'ERROR' "$W/new_${lbs}_$shape.img.chk" | tr '\n' ' ' | cut -c1-300)"
        fi
        [ -n "$LASTLOOP" ] && drop_case "$LASTLOOP" "$LASTIMG"
        LASTLOOP=""; LASTIMG=""
        if [ -n "$CONTROL" ]; then
            run_shape "$CONTROL" "$lbs" "$shape" "ctl_${lbs}_$shape" > "$W/ctl.line"
            echo "  control: $(cat "$W/ctl.line") (the defect: not graded)"
            if [ "$shape" = a ]; then
                # the way back for a volume the old tool grew: the tool under test, no growth, must repair it
                st "$RESIZE" -v "$LASTLOOP" > "$LASTIMG.repair" 2>&1; rrc=$?
                st "$CHK" -n "$LASTLOOP" > "$LASTIMG.chk2" 2>&1; rcrc=$?
                echo "REPAIR $lbs a tool=$rrc chk=$rcrc $(grep -m1 -o 'Repairing AG [0-9]*: [0-9]* -> [0-9]*' "$LASTIMG.repair")"
                # a repair that repaired nothing is no proof of the way back (the code review of the run-exclusion
                # format found this step passing on an image the control had not grown)
                grep -q 'Repairing AG [0-9]*: [0-9]* -> [0-9]*' "$LASTIMG.repair" || rrc="$rrc(no-repair-line)"
                if [ "$rrc" != 0 ] || [ "$rcrc" != 0 ]; then
                    fails=$((fails + 1)); echo "  FAIL repair $lbs: $(tail -3 "$LASTIMG.repair" | tr '\n' ' ' | cut -c1-300) | chk: $(grep -m3 'ERROR' "$LASTIMG.chk2" | tr '\n' ' ' | cut -c1-300)"
                fi
            fi
            [ -n "$LASTLOOP" ] && drop_case "$LASTLOOP" "$LASTIMG"
        fi
    done
done
# A primary superblock whose CRC does not match: one byte of sb_rootino (offset 56, a field no geometry check reads)
# flipped on a shape-a volume whose device has grown.  The tool rewrites the primary into every secondary with a fresh
# CRC, so it must refuse (rc 1) with nothing written -- the primary's 4 KiB block and the old last AG's AGF read back
# byte-identical -- or the bad value would be in every copy with a valid CRC.  The control (the old binary, which checks
# no CRC) runs the same case beside it, not graded.  Then the byte is put back and the tool under test must grow the
# volume clean: only the CRC refused it.
sbcrc_case() {  # <tool> <lbs> <tag>: prints the SBCRC line; returns 0 when the refusal and the restored grow are right
    local tool=$1 lbs=$2 tag=$3 img l g off db ag ac new rc chk h0 h1 a0 a1 rc2 chk2 got
    img=$W/$tag.img
    l=$(mkcase "$lbs" "$img") || { echo "SBCRC $lbs $tag setup failed"; return 1; }
    LASTLOOP=$l; LASTIMG=$img
    g=$(geom "$l"); off=${g%% *}; g=${g#* }; db=${g%% *}; g=${g#* }; ag=${g%% *}; ac=${g#* }
    new=$(( off + ((ac + 1) * ag + ag / 2) * 4096 ))
    grow_to "$img" "$l" "$new"
    # the byte flipped through the loop device itself, the way the tool will read it
    st python3 -c 'import os,sys; fd=os.open(sys.argv[1], os.O_RDWR); o=int(sys.argv[2]); b=os.pread(fd,1,o); os.pwrite(fd,bytes([b[0]^0xff]),o); os.fsync(fd)' "$l" $(( off + 63 ))
    h0=$(st dd if="$l" bs=4096 skip=$(( off / 4096 )) count=1 status=none | md5sum | cut -c1-12)
    # the old last AG's AGF is its second sector (the first is the AG's secondary superblock)
    a0=$(st dd if="$l" bs="$lbs" skip=$(( (off + (ac - 1) * ag * 4096) / lbs + 1 )) count=1 status=none | md5sum | cut -c1-12)
    st "$tool" -v "$l" > "$img.resize" 2>&1; rc=$?
    h1=$(st dd if="$l" bs=4096 skip=$(( off / 4096 )) count=1 status=none | md5sum | cut -c1-12)
    a1=$(st dd if="$l" bs="$lbs" skip=$(( (off + (ac - 1) * ag * 4096) / lbs + 1 )) count=1 status=none | md5sum | cut -c1-12)
    st "$CHK" -n "$l" > "$img.chk" 2>&1; chk=$?
    st python3 -c 'import os,sys; fd=os.open(sys.argv[1], os.O_RDWR); o=int(sys.argv[2]); b=os.pread(fd,1,o); os.pwrite(fd,bytes([b[0]^0xff]),o); os.fsync(fd)' "$l" $(( off + 63 ))
    st "$RESIZE" -v "$l" > "$img.resize2" 2>&1; rc2=$?
    st "$CHK" -n "$l" > "$img.chk2" 2>&1; chk2=$?
    got=$(sbnow "$l")
    echo "SBCRC $lbs $tag tool=$rc primary_unchanged=$([ "$h0" = "$h1" ] && echo 1 || echo 0) last_agf_unchanged=$([ "$a0" = "$a1" ] && echo 1 || echo 0) chk_of_flipped=$chk crc_refusal=$(grep -c "superblock's CRC does not match" "$img.resize") | restored: tool=$rc2 chk=$chk2 dblocks=${got% *} agcount=${got#* }"
    [ "$rc" = 1 ] && [ "$h0" = "$h1" ] && [ "$a0" = "$a1" ] && grep -q "superblock's CRC does not match" "$img.resize" &&
        [ "$rc2" = 0 ] && [ "$chk2" = 0 ] && [ "${got#* }" = $(( ac + 2 )) ]
}
for lbs in 512 4096; do
    LASTLOOP=""; LASTIMG=""
    sbcrc_case "$RESIZE" "$lbs" "sbcrc_${lbs}" || { fails=$((fails + 1)); echo "  FAIL sbcrc $lbs: $(tail -3 "$W/sbcrc_${lbs}.img.resize" | tr '\n' ' ' | cut -c1-300)"; }
    [ -n "$LASTLOOP" ] && drop_case "$LASTLOOP" "$LASTIMG"
    if [ -n "$CONTROL" ]; then
        LASTLOOP=""; LASTIMG=""
        sbcrc_case "$CONTROL" "$lbs" "sbcrc_ctl_${lbs}" > "$W/sbctl.line"
        echo "  control: $(cat "$W/sbctl.line") (not graded)"
        [ -n "$LASTLOOP" ] && drop_case "$LASTLOOP" "$LASTIMG"
    fi
done
# The run's exclusion, two "nodes" on one host: two loop devices over the same image (O_EXCL on one does not see the
# other; both direct, so each reads what the other wrote).
#   EXCL2 -- a found mark refuses: run A holds after its mark and second look (RESIZE_MXFS_TEST_HOLD=scanned); run B
#     on the second loop, starting after A's mark, must refuse on it ('run again with -r'), nothing written; A then
#     finishes, chk 0.  excl2ctl (RESIZE_MXFS_RUN_EXCLUSION=0 on both: the hold is then before A's mark) shows B
#     passing its look and marking (rc 3).  These are not a like-for-like pair: the window between a run's read and
#     its mark is closed by COMPARE AND WRITE, which loop devices do not have; that is graded on the rig
#     (tests/resize_grow_lap.sh EXCL=resize2, caw).
#   SLOTCHG: run A holds before its mark (premark); a heartbeat slot record is written meanwhile (a node that
#     mounted and left, as the plan would not see it); A must refuse after its mark, naming the changed slot.
agf_lsn() {  # <loop> <byte offset of an AGF>: its agf_lsn (byte 208, big-endian), read direct off the platter
    st python3 -c 'import os,struct,sys; fd=os.open(sys.argv[1],os.O_RDONLY|os.O_DIRECT); import mmap; m=mmap.mmap(-1,4096); o=int(sys.argv[2]); os.preadv(fd,[m],o-o%4096); print(struct.unpack_from(">Q",m,o%4096+208)[0])' "$1" "$2"
}
excl_case() {  # <lbs> <mode excl2|excl2ctl|slotchg|planrace|planracectl|downlive|downlivectl>
    local lbs=$1 mode=$2 img l l2 g off db ag ac new rx b brc arc dl line
    img=$W/excl_${lbs}_$mode.img
    l=$(mkcase "$lbs" "$img") || { echo "EXCL $lbs $mode setup failed"; return 1; }
    LASTLOOP=$l; LASTIMG=$img
    g=$(geom "$l"); off=${g%% *}; g=${g#* }; db=${g%% *}; g=${g#* }; ag=${g%% *}; ac=${g#* }
    new=$(( off + ((ac + 1) * ag + ag / 2) * 4096 ))
    grow_to "$img" "$l" "$new"
    l2=$(st losetup -f --show --direct-io=on -b "$lbs" "$img") || { echo "EXCL $lbs $mode second loop failed"; return 1; }
    echo "$l2" >> "$W/loops"
    rx=1; [ "$mode" = excl2ctl ] && rx=0
    case $mode in
    excl2|excl2ctl)
        ( st env RESIZE_MXFS_RUN_EXCLUSION=$rx RESIZE_MXFS_TEST_HOLD=scanned:6 "$RESIZE" -v "$l" > "$img.a" 2>&1; echo "RC=$?" >> "$img.a" ) &
        b=0; while [ "$b" -lt 30 ] && ! grep -q 'TEST HOLD at scanned for' "$img.a" 2>/dev/null; do sleep 0.2; b=$((b + 1)); done
        st env RESIZE_MXFS_RUN_EXCLUSION=$rx RESIZE_MXFS_TEST_STOP=mark "$RESIZE" -v "$l2" > "$img.b" 2>&1; brc=$?
        wait
        arc=$(sed -n 's/^RC=//p' "$img.a")
        st "$CHK" -n "$l" > "$img.chk" 2>&1; chk=$?
        echo "EXCL $lbs $mode a_rc=$arc b_rc=$brc b_refusal=$(grep -c 'run again with -r' "$img.b") chk=$chk"
        timeout 20 sudo -n losetup -d "$l2"
        if [ "$mode" = excl2ctl ]; then [ "$brc" = 3 ]; else
            [ "$arc" = 0 ] && [ "$brc" = 1 ] && grep -q 'run again with -r' "$img.b" && [ "$chk" = 0 ]; fi
        ;;
    slotchg)
        # the envelope's disklock_offset (struct mxfs_ondisk_super, byte 64, little-endian)
        dl=$(st python3 -c 'import os,struct,sys; fd=os.open(sys.argv[1],os.O_RDONLY); print(struct.unpack_from("<Q", os.pread(fd,4096,0), 64)[0])' "$l")
        ( st env RESIZE_MXFS_TEST_HOLD=premark:4 "$RESIZE" -v "$l" > "$img.a" 2>&1; echo "RC=$?" >> "$img.a" ) &
        b=0; while [ "$b" -lt 30 ] && ! grep -q 'TEST HOLD at premark for' "$img.a" 2>/dev/null; do sleep 0.2; b=$((b + 1)); done
        # slot 5's record: a released (flags 0) MXLK record with a timestamp, as a node that mounted and left writes it
        st python3 -c 'import os,struct,sys; fd=os.open(sys.argv[1],os.O_RDWR); o=int(sys.argv[2]); os.pwrite(fd, struct.pack("<IIIIQ",0x4D584C4B,0,7,1,123456789), o); os.fsync(fd)' "$l2" $(( ${dl:-0} + 5 * 512 * (lbs / 512) ))
        wait
        arc=$(sed -n 's/^RC=//p' "$img.a")
        line=$(grep -m1 'refused' "$img.a" | cut -c1-200)
        echo "EXCL $lbs $mode disklock_offset=${dl:-?} a_rc=$arc | $line"
        timeout 20 sudo -n losetup -d "$l2"
        [ -n "$dl" ] && [ "$arc" = 1 ] && grep -q 'heartbeat slot 5 changed' "$img.a"
        ;;
    planrace|planracectl)
        # THE PLAN'S READS, READ AGAIN UNDER THE RESERVATION (tools/resize_mxfs.c): run A holds before its mark
        # (premark), its extension of the last AG planned from that AG's headers; meanwhile a writer that takes no
        # claim changes the last AG's AGF in a field the resize never recomputes (agf_lsn, byte 208, CRC at 216
        # refreshed).  planrace: A must refuse after its mark, naming a byte that changed since it planned, and the
        # field keeps the writer's value.  planracectl (RESIZE_MXFS_PLAN_RECHECK=0): A extends the AG from its plan's
        # copy of the AGF, and the writer's value is gone (exposed).
        local agf pr=1 v0 v1 v2
        [ "$mode" = planracectl ] && pr=0
        agf=$(( off + (ac - 1) * ag * 4096 + lbs ))
        v0=$(agf_lsn "$l" "$agf")
        ( st env RESIZE_MXFS_PLAN_RECHECK=$pr RESIZE_MXFS_TEST_HOLD=premark:4 "$RESIZE" -v "$l" > "$img.a" 2>&1; echo "RC=$?" >> "$img.a" ) &
        b=0; while [ "$b" -lt 30 ] && ! grep -q 'TEST HOLD at premark for' "$img.a" 2>/dev/null; do sleep 0.2; b=$((b + 1)); done
        st python3 tools/xfs_block_patch.py "$l2" "$agf" "$lbs" 216 208 8 1 > /dev/null
        v1=$(agf_lsn "$l2" "$agf")
        wait
        arc=$(sed -n 's/^RC=//p' "$img.a")
        v2=$(agf_lsn "$l2" "$agf")
        line=$(grep -m1 'refused' "$img.a" | cut -c1-220)
        echo "EXCL $lbs $mode a_held=$b agf=$agf agf_lsn=$v0->$v1 (the writer)->$v2 (after the resize) a_rc=$arc | $line"
        timeout 20 sudo -n losetup -d "$l2"
        if [ "$mode" = planracectl ]; then
            [ "$arc" = 0 ] && [ "$v1" != "$v0" ] && [ "$v2" = "$v0" ]
        else
            [ "$arc" = 1 ] && [ "$v1" != "$v0" ] && [ "$v2" = "$v1" ] && grep -q 'changed since this run planned from it' "$img.a"
        fi
        ;;
    downlive|downlivectl)
        # D-RESIZE-R-D-TAKES-OVER-A-RUN-OF-THIS-HOST-ON-THE-HOSTNAME-ALONE: run A holds after its mark (so the owner
        # record names this host, this boot and A's live pid); run B, through the second loop, is told -r -D <this
        # host>.  A host that is running this command is not down: B must refuse, naming a run of THIS machine in THIS
        # boot, before writing anything (the mark still A's, A then finishes, chk 0).  downlivectl
        # (MXFS_OFF_DOWN_THIS_BOOT=0) shows B taking A's live run over on the hostname alone; B stops right after its
        # takeover's mark (RESIZE_MXFS_TEST_STOP=mark) so the two writers overlap as little as the control allows.
        local dctl=1 hn
        [ "$mode" = downlivectl ] && dctl=0
        hn=$(hostname)
        ( st env RESIZE_MXFS_TEST_HOLD=scanned:8 "$RESIZE" -v "$l" > "$img.a" 2>&1; echo "RC=$?" >> "$img.a" ) &
        b=0; while [ "$b" -lt 30 ] && ! grep -q 'TEST HOLD at scanned for' "$img.a" 2>/dev/null; do sleep 0.2; b=$((b + 1)); done
        st env MXFS_OFF_DOWN_THIS_BOOT=$dctl RESIZE_MXFS_TEST_STOP=mark "$RESIZE" -v -r -D "$hn" "$l2" > "$img.b" 2>&1; brc=$?
        wait
        arc=$(sed -n 's/^RC=//p' "$img.a")
        st "$CHK" -n "$l" > "$img.chk" 2>&1; chk=$?
        echo "EXCL $lbs $mode a_held=$b a_rc=$arc b_rc=$brc b_refusal=$(grep -c 'a run of THIS machine in THIS boot' "$img.b") b_takeover=$(grep -c 'taken over on -D' "$img.b") chk=$chk"
        timeout 20 sudo -n losetup -d "$l2"
        if [ "$mode" = downlivectl ]; then grep -q 'taken over on -D' "$img.b"; else
            [ "$arc" = 0 ] && [ "$brc" = 1 ] && grep -q 'a run of THIS machine in THIS boot' "$img.b" &&
                ! grep -q 'taken over on -D' "$img.b" && [ "$chk" = 0 ]; fi
        ;;
    esac
}
# LOOPREF: without RESIZE_MXFS_TEST_LOOP the tool refuses a loop device (an image on shared storage could be looped
# by a run on another host, and nothing here would keep it out), writing nothing
loopref_case() {  # <lbs>
    local lbs=$1 img l out rc
    img=$W/loopref_$lbs.img
    l=$(mkcase "$lbs" "$img") || { echo "LOOPREF $lbs setup failed"; return 1; }
    LASTLOOP=$l; LASTIMG=$img
    grow_to "$img" "$l" $(( 12 * 1024 * 1024 * 1024 ))
    out=$(timeout 120 sudo -n "$RESIZE" -v "$l" 2>&1); rc=$?
    echo "LOOPREF $lbs rc=$rc refusal=$(grep -c 'answers no SCSI passthrough' <<<"$out")"
    [ "$rc" = 1 ] && grep -q 'answers no SCSI passthrough' <<<"$out" && ! grep -q '^INPROGRESS 1' <(st $AGBT inprogress "$l")
}
for lbs in 512 4096; do
    LASTLOOP=""; LASTIMG=""
    loopref_case "$lbs" || { fails=$((fails + 1)); echo "  FAIL loopref $lbs"; }
    [ -n "$LASTLOOP" ] && drop_case "$LASTLOOP" "$LASTIMG"
done
for lbs in 512 4096; do
    for mode in excl2 excl2ctl slotchg planrace planracectl downlive downlivectl; do
        LASTLOOP=""; LASTIMG=""
        excl_case "$lbs" "$mode" || { fails=$((fails + 1)); echo "  FAIL excl $lbs $mode: $(tail -3 "$W/excl_${lbs}_$mode.img.a" 2>/dev/null | tr '\n' ' ' | cut -c1-300)"; }
        [ -n "$LASTLOOP" ] && drop_case "$LASTLOOP" "$LASTIMG"
    done
done
# A repair-only run (a volume the old tool grew, the device not grown since) stopped at each stage after its first
# edit -- between the AGI and the AGF ('agi'), after the AGF ('extended'), after the secondaries, after the envelope --
# then run again: the rerun must finish it (a repair-only rerun finds no short AG and no growth, and must still commit
# the mark away), leaving chk 0, the mark clear and the repaired AG's trees whole.  Needs RESIZE_CONTROL.
repair_stop_case() {  # <lbs> <stop>
    local lbs=$1 stop=$2 tag=rstop_$1_$2 src ip cks rc chk agno line nrr
    LASTLOOP=""; LASTIMG=""
    run_shape "$CONTROL" "$lbs" a "$tag" > "$W/$tag.ctl" || :
    [ -n "$LASTLOOP" ] || { echo "RSTOP $lbs $stop setup failed: $(cat "$W/$tag.ctl")"; return 1; }
    st env RESIZE_MXFS_TEST_STOP="$stop" "$RESIZE" -v "$LASTLOOP" > "$LASTIMG.stopped" 2>&1; src=$?
    agno=$(grep -m1 -o 'Repairing AG [0-9]*' "$LASTIMG.stopped" | sed 's/Repairing AG //')
    ip=$(st $AGBT inprogress "$LASTLOOP" | sed -n 's/^INPROGRESS //p')
    st "$CHK" -n "$LASTLOOP" > "$LASTIMG.chkstop" 2>&1; cks=$?
    grep -q 'sb_inprogress=1' "$LASTIMG.chkstop" || cks="$cks(no-sb_inprogress-line)"
    # without -r a found mark refuses with nothing written (it may be a run in progress on another node)
    st "$RESIZE" -v "$LASTLOOP" > "$LASTIMG.norr" 2>&1; nrr=$?
    grep -q 'run again with -r' "$LASTIMG.norr" || nrr="$nrr(no-refusal-line)"
    grep -q '^INPROGRESS 1' <(st $AGBT inprogress "$LASTLOOP") || nrr="$nrr(mark-moved)"
    st "$RESIZE" -r -v "$LASTLOOP" > "$LASTIMG.resize" 2>&1; rc=$?
    st "$CHK" -n "$LASTLOOP" > "$LASTIMG.chk" 2>&1; chk=$?
    line=$( [ -n "$agno" ] && st $AGBT check "$LASTLOOP" "$agno" 2>&1)
    echo "RSTOP $lbs $stop repaired_ag=${agno:-none} stopped_rc=$src inprogress_after_stop=$ip chk_after_stop=$cks rerun_without_r=$nrr tool=$rc chk=$chk inprogress=$(st $AGBT inprogress "$LASTLOOP" | sed -n 's/^INPROGRESS //p') | $line"
    [ -n "$agno" ] && [ "$src" = 3 ] && [ "$ip" = 1 ] && [ "$cks" != 0 ] && [ "${cks#*(}" = "$cks" ] && [ "$nrr" = 1 ] &&
        [ "$rc" = 0 ] && [ "$chk" = 0 ] && grep -q '^AGBT OK ' <<<"$line" &&
        grep -q '^INPROGRESS 0' <(st $AGBT inprogress "$LASTLOOP")
}
if [ -n "$CONTROL" ]; then
    for stop in agi extended secondaries envelope; do
        for lbs in 512 4096; do
            repair_stop_case "$lbs" "$stop" || { fails=$((fails + 1)); echo "  FAIL repair stop $lbs $stop: $(tail -3 "$LASTIMG.resize" 2>/dev/null | tr '\n' ' ' | cut -c1-300)"; }
            [ -n "$LASTLOOP" ] && drop_case "$LASTLOOP" "$LASTIMG"
        done
    done
fi
# ---- two-level free-space trees (tests/agbt_tool.py craft) and interrupted runs.  The rig's laps only ever met a
# single-leaf tree whose last free extent ran to the AG's end (the merge path); here the old last AG's trees are made
# two levels deep, with its last block allocated (append: the extension is a new record in the rightmost leaf) or not
# (merge), and checked whole after the resize by tests/agbt_tool.py check (node keys, order across leaves, siblings,
# both trees' extents, the AGF counters) besides chk_mxfs.  The interrupted runs stop the tool at each stage
# (RESIZE_MXFS_TEST_STOP), check the primary superblock says in progress (the kernel then refuses to mount it), and
# run the tool again, which must finish the volume to the same checks.
#
# A stopped run must leave a volume chk_mxfs calls unclean (the kernel refuses to mount it), naming sb_inprogress.
# 'front' and 'cross' craft the old last AG's last extent as the first record of a middle cntbt leaf, so the merge
# edits a cntbt node key (cross: and moves the record to the next leaf): the 'leaves' stop leaves every leaf written
# and that node not (resize_mxfs writes leaves before nodes; the rerun must refresh the key -- agbt_tool.py check
# compares every node key with its child's first key), 'write2' the bnobt leaf and the first cntbt leaf.  REGROW: the
# stopped run grows the old last AG only halfway to a full AG, the device is then grown again to the full shape, and
# the rerun must finish from wherever the first run's trees and headers got to the new target.
craft_case() {  # <lbs> <append|merge|front|cross> <tag> [stop stage] [regrow]
    local lbs=$1 mode=$2 tag=$3 stop=${4:-} regrow=${5:-} img l g off db ag ac last new mx wantac wantdb rc ip src chk got line ext
    local cks=none nrr
    img=$W/$tag.img
    l=$(mkcase "$lbs" "$img") || { echo "CRAFT $lbs $mode $tag setup failed"; return 1; }
    CASELOOP=$l; CASEIMG=$img
    g=$(geom "$l"); off=${g%% *}; g=${g#* }; db=${g%% *}; g=${g#* }; ag=${g%% *}; ac=${g#* }
    last=$(( ac - 1 ))
    ext=""; case $mode in front|cross) ext="--extents 400" ;; esac
    st $AGBT craft "$l" "$last" "$mode" $ext > "$img.craft" 2>&1 || { echo "CRAFT $lbs $mode $tag craft failed: $(tail -1 "$img.craft")"; return 1; }
    new=$(( off + ((ac + 1) * ag + ag / 2) * 4096 ))
    mx=$(( (new - off) / 4096 ))
    if [ $(( mx % ag )) -ge 64 ]; then wantac=$(( mx / ag + 1 )); wantdb=$mx; else wantac=$(( mx / ag )); wantdb=$(( mx / ag * ag )); fi
    if [ -n "$regrow" ]; then
        # the first run's target: half of what fills the old last AG
        grow_to "$img" "$l" $(( off + (db + (ag - (db - last * ag)) / 2) * 4096 ))
    else
        grow_to "$img" "$l" "$new"
    fi
    src=none; ip=0
    if [ -n "$stop" ]; then
        st env RESIZE_MXFS_TEST_STOP="$stop" "$RESIZE" -v "$l" > "$img.stopped" 2>&1; src=$?
        ip=$(st $AGBT inprogress "$l" | sed -n 's/^INPROGRESS //p')
        st "$CHK" -n "$l" > "$img.chkstop" 2>&1; cks=$?
        grep -q 'sb_inprogress=1' "$img.chkstop" || cks="$cks(no-sb_inprogress-line)"
    fi
    [ -n "$regrow" ] && grow_to "$img" "$l" "$new"
    # a stopped run's mark: without -r the rerun refuses, nothing written; -r finishes it
    nrr=none
    if [ -n "$stop" ]; then
        st "$RESIZE" -v "$l" > "$img.norr" 2>&1; nrr=$?
        grep -q 'run again with -r' "$img.norr" || nrr="$nrr(no-refusal-line)"
    fi
    st "$RESIZE" ${stop:+-r} -v "$l" > "$img.resize" 2>&1; rc=$?
    st $AGBT check "$l" "$last" > "$img.agbt" 2>&1
    st "$CHK" -n "$l" > "$img.chk" 2>&1; chk=$?
    got=$(sbnow "$l")
    line=$(cat "$img.agbt")
    echo "CRAFT $lbs $mode $tag stop=${stop:-none} regrow=${regrow:-no} stopped_rc=$src inprogress_after_stop=$ip chk_after_stop=$cks rerun_without_r=$nrr tool=$rc chk=$chk dblocks=${got% *}/$wantdb agcount=${got#* }/$wantac inprogress=$(st $AGBT inprogress "$l" | sed -n 's/^INPROGRESS //p') | $line"
    [ "$rc" = 0 ] && [ "$chk" = 0 ] && [ "${got% *}" = "$wantdb" ] && [ "${got#* }" = "$wantac" ] || return 1
    grep -q '^AGBT OK .* bno_level=2 cnt_level=2 ' <<<"$line" || return 1
    grep -q " length=$ag\$" <<<"$line" || return 1
    # append: the extension is the AG's last record on its own; merge/front/cross: the last extent now runs to the AG's end
    case $mode in
        append) grep -q "last=\[$(( db - last * ag )),$ag)" <<<"$line" || return 1 ;;
        merge|front|cross) grep -q "last=\[[0-9]*,$ag)" <<<"$line" && ! grep -q "last=\[$(( db - last * ag )),$ag)" <<<"$line" || return 1 ;;
    esac
    # a stopped run: exit 3 at the stop, the mark set, and chk_mxfs exiting non-zero on it with the sb_inprogress line
    # and a rerun without -r refusing
    if [ -n "$stop" ]; then [ "$src" = 3 ] && [ "$ip" = 1 ] && [ "$cks" != 0 ] && [ "${cks#*(}" = "$cks" ] && [ "$nrr" = 1 ] || return 1; fi
    grep -q '^INPROGRESS 0' <(st $AGBT inprogress "$l") || return 1
    return 0
}
cfail() {  # <tag> <what>: count a failed craft case and print its tail
    fails=$((fails + 1))
    echo "  FAIL $2: $(tail -3 "$W/$1.img.resize" 2>/dev/null | tr '\n' ' ' | cut -c1-300) | chk: $(grep -m3 'ERROR' "$W/$1.img.chk" 2>/dev/null | tr '\n' ' ' | cut -c1-300)"
}
for lbs in 512 4096; do
    for mode in append merge front cross; do
        CASELOOP=""; CASEIMG=""
        craft_case "$lbs" "$mode" "craft_${lbs}_$mode" || cfail "craft_${lbs}_$mode" "craft $lbs $mode"
        [ -n "$CASELOOP" ] && drop_case "$CASELOOP" "$CASEIMG"
    done
done
for stop in mark btree1 leaves btrees agi extended newags secondaries envelope; do
    for lbs in 512 4096; do
        CASELOOP=""; CASEIMG=""
        craft_case "$lbs" merge "stop_${lbs}_$stop" "$stop" || cfail "stop_${lbs}_$stop" "stop $lbs $stop"
        [ -n "$CASELOOP" ] && drop_case "$CASELOOP" "$CASEIMG"
    done
done
# the cntbt node edit, stopped after the bnobt leaf, after the first cntbt leaf, between the leaves and the node
for mode in front cross; do
    for stop in btree1 write2 leaves; do
        for lbs in 512 4096; do
            CASELOOP=""; CASEIMG=""
            craft_case "$lbs" "$mode" "${mode}_${lbs}_$stop" "$stop" || cfail "${mode}_${lbs}_$stop" "$mode $lbs $stop"
            [ -n "$CASELOOP" ] && drop_case "$CASELOOP" "$CASEIMG"
        done
    done
done
# the device grown again after a stopped run: one cntbt leaf written (write2), the trees (leaves, btrees), the AGF too
# (extended), the envelope
for mode in merge append front cross; do
    for stop in write2 leaves btrees extended envelope; do
        for lbs in 512 4096; do
            CASELOOP=""; CASEIMG=""
            craft_case "$lbs" "$mode" "regrow_${lbs}_${mode}_$stop" "$stop" regrow || cfail "regrow_${lbs}_${mode}_$stop" "regrow $lbs $mode $stop"
            [ -n "$CASELOOP" ] && drop_case "$CASELOOP" "$CASEIMG"
        done
    done
done

if [ "$fails" = 0 ]; then echo "RESULT: PASS resize_offline_check tool=$RESIZE control=${CONTROL:-none}"; exit 0; fi
echo "RESULT: FAIL resize_offline_check: $fails case(s) failed tool=$RESIZE control=${CONTROL:-none}"
exit 1
