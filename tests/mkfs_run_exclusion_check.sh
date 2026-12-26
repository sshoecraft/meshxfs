#!/bin/bash
# tests/mkfs_run_exclusion_check.sh -- mkfs_mxfs's run exclusion, offline, on loop devices.
#
# WHY.  mkfs_mxfs -f overwrote every region of a volume after only a node-local O_EXCL open: it read neither the
# heartbeat table nor the PR keys nor the offline mark, so a node with the volume mounted, or an offline tool running
# on another node, was formatted under (D-MKFS-MXFS-F-FORMATS-A-VOLUME-WITH-NO-OFFLINE-RUN-EXCLUSION).  With
# MKFS_MXFS_RUN_EXCLUSION=1 it proves, before its first write, what the offline tools prove (tools/mxfs_offline.h) and
# takes their claim over a readable volume.  This check runs the real tool on loop devices (no SCSI PR here: the
# heartbeat window, the mark, the takeover and the damaged-envelope path are what it grades; PR keys and a mounted
# node are the rig laps').  A beating node is a heartbeat record written ACTIVE with an advancing stamp
# (tests/hb_slot_write.py --beat); another offline run is mxfs_admin holding its claim (MXFS_OFF_TEST_HOLD).
# Cases (each at the logical block size it names):
#   first-<lbs>     a blank device, exclusion on: rc 0, 'no MXFS volume', this format's primary superblock sector
#                   marked before the format, no mark left (sb_inprogress 0)
#   over-<lbs>      the same device again (an MXFS volume): rc 0, the proof and the claim taken, no mark left,
#                   chk_mxfs -n clean; the wall against the control's on the same device is printed (the cost)
#   live-<lbs>      a slot beating, exclusion on: rc 1, 'still beating', the head of the volume (envelope, journal
#                   start, primary superblock sector) byte for byte unchanged
#   livectl-512     the same with the exclusion off (the control): rc 0 -- it formats under the beating slot
#   held-512        mxfs_admin holding its mark: rc 1, refused for the mark, the head unchanged; after the admin run
#                   ends a format passes
#   takeover-512    a format stopped (SIGKILL) at its prerelease hold, the volume left marked by mkfs_mxfs: the next
#                   format takes the mark over (same host, owner gone) and passes, no mark left
#   nopr-512        the loop without MXFS_OFF_TEST_LOOP (no SCSI PR, not DRBD): rc 0 on the exclusive open alone,
#                   no 10 s window (under 5 s)
#   foreignmark-512 another host's stopped mxfs_admin mark: refused, also with -R; head unchanged
#   foreignmkfs-512 another host's stopped mkfs_mxfs mark: refused without -R, taken over with -R <that host>
#   wipedover-512   a format over a volume killed at its 'wiped' hold (no envelope left, the mark at this format's
#                   primary superblock sector): the rerun, exclusion by default, takes it over; rc 0, no mark,
#                   chk_mxfs -n clean
#   wipedblank-512  the same over a blank device (the stub mark of case (c))
#   foreignwiped-512 another host's mkfs_mxfs mark with no envelope: refused without -R (head unchanged), taken over
#                   with -R <that host>
#   loopshared-512  a second loop over the same image: the no-PR shortcut refuses naming it, head unchanged
#   otherlbs-4096   the 512 volume's image attached with 4096-byte blocks: case (b), the format passes, chk clean
#   damaged-4096    (on that 4096 view) the primary superblock zeroed (an envelope that cannot be used): rc 0 via the device proof
#                   ('cannot be used'), and with a slot beating rc 1
# Prints one 'CASE <name> PASS|FAIL <why>' line per case, 'RESULT: PASS|FAIL mkfs_run_exclusion_check'.
# Needs sudo -n (losetup, and the tools on the loop devices).
# BUDGET: every exclusion run over a volume costs the 10 s heartbeat window plus a format of a 2 GiB loop (~2 s
# measured on clyde); 16 such runs, 6 control or windowless runs, one mxfs_admin run (its own 10 s window plus a
# 40 s hold), two killed runs: ~4.5 min.
# Each tool run is bounded at 90 s (window 10 s + format, doubled and rounded up).
set -u
cd "$(dirname "$0")/.." || exit 2
REPO=$PWD
MKFS=${MKFS_BIN:-$REPO/tools/mkfs_mxfs}         # a frozen copy for a proof (scripts/freeze_tools.sh)
CHK=${CHK_BIN:-$REPO/tools/chk_mxfs}
W=$(mktemp -d "${MKRX_WORKDIR:-/mxfs}/mkrx.XXXXXX") || exit 2
: > "$W/loops"
cleanup() {
    local l
    # only a loop still backed by one of this run's images: a loop number this run no longer holds may be another
    # harness's device by now (measured 2026-11-27: tests/offline_writers_check.sh's exit detached this harness's loop
    # while its mxfs_admin held it, and every case after it found no device)
    while read -r l; do
        [ -n "$l" ] || continue
        case "$(losetup -n -O BACK-FILE "$l" 2>/dev/null)" in "$W"/*) timeout 20 sudo -n losetup -d "$l" 2>/dev/null ;; esac
    done < "$W/loops"
    rm -rf -- "$W"
}
trap cleanup EXIT
# the other offline run is the tree's mxfs_admin built here from source (the tools/ binary may predate the claim's
# test hold, and rebuilding it in place would change it under every other lane)
IFS=. read -r vma vmi vpa < VERSION
ADMIN=$W/mxfs_admin
cc -Wall -Wextra -O2 -I"$REPO/include" -DMXFS_VERSION_MAJOR="$vma" -DMXFS_VERSION_MINOR="$vmi" \
    -DMXFS_VERSION_PATCH="$vpa" -o "$ADMIN" tools/mxfs_admin.c 2> "$W/admin_build.txt" || {
    echo "RESULT: FAIL mkfs_run_exclusion_check: mxfs_admin did not build ($(tail -1 "$W/admin_build.txt"))"; exit 1; }
fails=0
case_line() { if [ "$2" = PASS ]; then echo "CASE $1 PASS $3"; else echo "CASE $1 FAIL $3"; fails=$((fails + 1)); fi; }
# every run's boot record (tools/mxfs_offline.h THIS MACHINE'S BOOTS: a marking run lists its boot, the takeover of a
# stopped one asks for it) is this harness's own file, never the host's /var/lib/mxfs one
BOOTREC=$W/boots
st() { timeout 90 sudo -n env MXFS_OFF_TEST_LOOP=1 MXFS_OFF_BOOT_RECORD="$BOOTREC" "$@"; }
newloop() {  # <lbs> <name>: a fresh 2 GiB loop, its device printed
    local img=$W/$2.img l
    truncate -s 2G "$img"
    l=$(timeout 20 sudo -n losetup -f --show --direct-io=on -b "$1" "$img") || return 1
    echo "$l" >> "$W/loops"
    echo "$l"
}
fmt() {  # <dev> <out> [env...]: mkfs_mxfs -f with the exclusion on unless the env says otherwise; rc printed
    local dev=$1 out=$2
    shift 2
    st "$@" "$MKFS" -f -n 2 "$dev" > "$out" 2>&1
    echo $?
}
sb_inprog() {  # <dev>: the primary superblock's sb_inprogress byte (envelope xfs_data_offset at byte 88)
    sudo -n python3 - "$1" <<'EOF'
import os, struct, sys, mmap
fd = os.open(sys.argv[1], os.O_RDONLY | os.O_DIRECT)
b = mmap.mmap(-1, 4096)
os.preadv(fd, [b], 0)
off = struct.unpack_from("<Q", b, 88)[0]
os.preadv(fd, [b], off)
print(b[126])
EOF
}
head_sum() {  # <dev>: the envelope + journal start (first 8 MiB) and the primary superblock sector, hashed
    sudo -n python3 - "$1" <<'EOF'
import os, struct, sys, mmap, hashlib
fd = os.open(sys.argv[1], os.O_RDONLY | os.O_DIRECT)
h = hashlib.sha256()
b = mmap.mmap(-1, 8 << 20)
os.preadv(fd, [b], 0)
h.update(b)
off = struct.unpack_from("<Q", b, 88)[0]
s = mmap.mmap(-1, 4096)
os.preadv(fd, [s], off)
h.update(s)
print(h.hexdigest()[:24])
EOF
}
beat() {  # <dev> <seconds>: a slot beating in the background, its pid in BP.  Called directly, never in $(...): a
          # writer started in a subshell is not this shell's child, and 'wait' would not wait for it (a beat left
          # running refused the next case's proof)
    sudo -n python3 tests/hb_slot_write.py "$1" 5 --beat "$2" > "$W/beat.out" 2>&1 &
    BP=$!
}

for lbs in 512 4096; do
    L=$(newloop "$lbs" "a$lbs") || { case_line "first-$lbs" FAIL "no loop device"; continue; }
    rc=$(fmt "$L" "$W/first$lbs.out" MKFS_MXFS_RUN_EXCLUSION=1)
    ip=$(sb_inprog "$L")
    if [ "$rc" = 0 ] && grep -q 'no MXFS volume' "$W/first$lbs.out" &&
       grep -q 'is marked in progress: no node can mount' "$W/first$lbs.out" && [ "$ip" = 0 ]; then
        case_line "first-$lbs" PASS "rc=0 device proof, the new primary sb sector marked first, sb_inprogress=0 after"
    else case_line "first-$lbs" FAIL "rc=$rc sb_inprogress=$ip ($(grep -m1 -iE 'refused|error' "$W/first$lbs.out"))"; fi

    t0=$(date +%s%N); rcc=$(fmt "$L" "$W/overctl$lbs.out" MKFS_MXFS_RUN_EXCLUSION=0); tc=$(( ($(date +%s%N) - t0) / 1000000 ))
    t0=$(date +%s%N); rc=$(fmt "$L" "$W/over$lbs.out" MKFS_MXFS_RUN_EXCLUSION=1); tx=$(( ($(date +%s%N) - t0) / 1000000 ))
    ip=$(sb_inprog "$L")
    st "$CHK" -n "$L" > "$W/overchk$lbs.out" 2>&1; crc=$?
    if [ "$rc" = 0 ] && [ "$rcc" = 0 ] && grep -q 'an MXFS volume; proving' "$W/over$lbs.out" &&
       grep -q 'no heartbeat advanced' "$W/over$lbs.out" && [ "$ip" = 0 ] && [ "$crc" = 0 ]; then
        case_line "over-$lbs" PASS "rc=0 claim taken and released, sb_inprogress=0, chk -n rc=0; wall ${tx} ms vs control ${tc} ms (+$((tx - tc)) ms)"
    else case_line "over-$lbs" FAIL "rc=$rc control_rc=$rcc sb_inprogress=$ip chk_rc=$crc ($(grep -m2 -iE 'refused|fail' "$W/over$lbs.out" | tr '\n' ' '))"; fi

    before=$(head_sum "$L")
    beat "$L" 15; sleep 1
    rc=$(fmt "$L" "$W/live$lbs.out" MKFS_MXFS_RUN_EXCLUSION=1)
    after=$(head_sum "$L")
    wait "$BP"
    if [ "$rc" = 1 ] && grep -q 'still beating' "$W/live$lbs.out" && [ "$before" = "$after" ]; then
        case_line "live-$lbs" PASS "rc=1 refused for the beating slot, head unchanged ($before)"
    else case_line "live-$lbs" FAIL "rc=$rc before=$before after=$after ($(grep -m1 -iE 'beating|refused' "$W/live$lbs.out"))"; fi
done

L=$(newloop 512 ctl)
fmt "$L" "$W/ctl0.out" MKFS_MXFS_RUN_EXCLUSION=0 > /dev/null
beat "$L" 5; sleep 1
rc=$(fmt "$L" "$W/livectl.out" MKFS_MXFS_RUN_EXCLUSION=0)
wait "$BP"
if [ "$rc" = 0 ]; then case_line livectl-512 PASS "rc=0: the control formats under a beating slot (the defect)"
else case_line livectl-512 FAIL "rc=$rc: the control did not format ($(tail -1 "$W/livectl.out"))"; fi

# held: mxfs_admin holds its claim for 40 s (its own 10 s window first)
fmt "$L" "$W/held0.out" MKFS_MXFS_RUN_EXCLUSION=1 > /dev/null
timeout 90 sudo -n env MXFS_OFF_TEST_LOOP=1 MXFS_OFF_BOOT_RECORD="$BOOTREC" MXFS_OFF_TEST_HOLD=claimed:40 "$ADMIN" -L heldlbl "$L" > "$W/admin.out" 2>&1 &
ap=$!
for i in $(seq 1 60); do grep -q 'TEST HOLD at claimed' "$W/admin.out" && break; sleep 0.5; done
before=$(head_sum "$L")
rc=$(fmt "$L" "$W/held.out" MKFS_MXFS_RUN_EXCLUSION=1)
after=$(head_sum "$L")
wait "$ap"; arc=$?
rc2=$(fmt "$L" "$W/heldafter.out" MKFS_MXFS_RUN_EXCLUSION=1)
if grep -q 'TEST HOLD at claimed' "$W/admin.out" && [ "$rc" = 1 ] && grep -q 'busy' "$W/held.out" &&
   [ "$before" = "$after" ] && [ "$rc2" = 0 ]; then
    case_line held-512 PASS "rc=1 refused while mxfs_admin held the device and its mark on this host (O_EXCL: busy), head unchanged; after it ended (rc=$arc) rc=0"
else case_line held-512 FAIL "admin_hold=$(grep -c 'TEST HOLD at claimed' "$W/admin.out") admin_rc=$arc admin=[$(tail -2 "$W/admin.out" | tr '\n' ' ')] rc=$rc before=$before after=$after after_rc=$rc2 ($(grep -m1 -iE 'refused|marked' "$W/held.out"))"; fi

# takeover: a format killed at its prerelease hold leaves mkfs_mxfs's mark
timeout 90 sudo -n sh -c 'echo $$ > "$1"; exec env MXFS_OFF_TEST_LOOP=1 MXFS_OFF_BOOT_RECORD="$4" MKFS_MXFS_RUN_EXCLUSION=1 MXFS_OFF_TEST_HOLD=prerelease:60 "$2" -f -n 2 "$3"' \
    _ "$W/mkfs.pid" "$MKFS" "$L" "$BOOTREC" > "$W/killed.out" 2>&1 &
kp=$!
for i in $(seq 1 120); do grep -q 'TEST HOLD at prerelease' "$W/killed.out" && break; sleep 0.5; done
held=$(grep -c 'TEST HOLD at prerelease' "$W/killed.out")
timeout 20 sudo -n kill -9 "$(cat "$W/mkfs.pid")" 2>/dev/null
wait "$kp" 2>/dev/null
ip_left=$(sb_inprog "$L")
rc=$(fmt "$L" "$W/takeover.out" MKFS_MXFS_RUN_EXCLUSION=1)
ip=$(sb_inprog "$L")
if [ "$held" = 1 ] && [ "$ip_left" != 0 ] && [ "$rc" = 0 ] && [ "$ip" = 0 ]; then
    case_line takeover-512 PASS "the killed format left the mark (sb_inprogress=$ip_left); the next format took it over: rc=0, sb_inprogress=0"
else case_line takeover-512 FAIL "held=$held left=$ip_left rc=$rc after=$ip ($(grep -m2 -iE 'refused|marked|fail' "$W/takeover.out" | tr '\n' ' '))"; fi

# nopr: the same loop without the harness's MXFS_OFF_TEST_LOOP -- a device that answers no SCSI PR and is not DRBD:
# no node can mount it but on this host, so the exclusive open is the whole proof and no window is waited
t0=$(date +%s%N)
timeout 90 sudo -n env MXFS_OFF_BOOT_RECORD="$BOOTREC" MKFS_MXFS_RUN_EXCLUSION=1 "$MKFS" -f -n 2 "$L" > "$W/nopr.out" 2>&1; rc=$?
tn=$(( ($(date +%s%N) - t0) / 1000000 ))
if [ "$rc" = 0 ] && grep -q 'answers no persistent reservation' "$W/nopr.out" && [ "$tn" -lt 5000 ]; then
    case_line nopr-512 PASS "rc=0 on the exclusive open alone, ${tn} ms (no window)"
else case_line nopr-512 FAIL "rc=$rc wall=${tn} ms ($(grep -m1 -iE 'refused|answers' "$W/nopr.out"))"; fi

# foreignmark: a stopped mxfs_admin run's mark from another host (tests/offline_mark_write.py): refused, head
# unchanged; -R that host does not let mkfs finish another tool's run (chk_mxfs -y -r does)
sudo -n python3 tests/offline_mark_write.py "$L" 3 otherhost-a > "$W/markw.out" 2>&1
before=$(head_sum "$L")
rc=$(fmt "$L" "$W/foreign.out" MKFS_MXFS_RUN_EXCLUSION=1)
st env MKFS_MXFS_RUN_EXCLUSION=1 "$MKFS" -f -n 2 -R otherhost-a "$L" > "$W/foreignR.out" 2>&1; rcR=$?
after=$(head_sum "$L")
if grep -q MARK_OK "$W/markw.out" && [ "$rc" = 1 ] && grep -q 'marked in progress by mxfs_admin (host otherhost-a' "$W/foreign.out" &&
   [ "$rcR" = 1 ] && [ "$before" = "$after" ]; then
    case_line foreignmark-512 PASS "rc=1 refused for another host's mxfs_admin mark, also with -R; head unchanged"
else case_line foreignmark-512 FAIL "mark=$(grep -c MARK_OK "$W/markw.out") rc=$rc rcR=$rcR before=$before after=$after ($(grep -m1 -iE 'marked|refused' "$W/foreign.out"))"; fi
# foreignmkfs: a stopped mkfs_mxfs run's mark from another host: refused without -R, taken over with -R that host
st env MKFS_MXFS_RUN_EXCLUSION=0 "$MKFS" -f -n 2 "$L" > /dev/null 2>&1
sudo -n python3 tests/offline_mark_write.py "$L" 4 otherhost-b > "$W/markw2.out" 2>&1
rc=$(fmt "$L" "$W/fmkfs.out" MKFS_MXFS_RUN_EXCLUSION=1)
st env MKFS_MXFS_RUN_EXCLUSION=1 "$MKFS" -f -n 2 -R otherhost-b "$L" > "$W/fmkfsR.out" 2>&1; rcR=$?
ip=$(sb_inprog "$L")
if grep -q MARK_OK "$W/markw2.out" && [ "$rc" = 1 ] && grep -q 'cannot be shown stopped from here' "$W/fmkfs.out" &&
   [ "$rcR" = 0 ] && [ "$ip" = 0 ]; then
    case_line foreignmkfs-512 PASS "rc=1 without -R (owner on another host); with -R otherhost-b taken over: rc=0, sb_inprogress=0"
else case_line foreignmkfs-512 FAIL "mark=$(grep -c MARK_OK "$W/markw2.out") rc=$rc rcR=$rcR sb_inprogress=$ip ($(grep -m1 -iE 'marked|refused|cannot' "$W/fmkfs.out"); R: $(grep -m1 -iE 'refused|fail' "$W/fmkfsR.out"))"; fi

# wiped: a format killed at its 'wiped' hold (the old envelope invalidated, nothing else of the format written): no
# envelope is left, only the mark at the sector this format's primary superblock goes to.  The rerun finds it there,
# proves its owner gone (this host, its pid gone) and takes it over (code review of the exclusion, second pass, B3:
# before, the rerun saw 'no MXFS volume' and, on a LUN, refused on the stopped run's own key).  Over an existing volume
# (a: the claim's own mark at an unchanged offset) and over a blank device (c: the stub mkfs_mark_new_sb wrote).
killed_at_wiped() {  # <dev> <out>: a format stopped at its wiped hold; prints its primary sb offset (from its geometry)
    timeout 90 sudo -n sh -c 'echo $$ > "$1"; exec env MXFS_OFF_TEST_LOOP=1 MXFS_OFF_BOOT_RECORD="$4" MXFS_OFF_TEST_HOLD=wiped:60 "$2" -f -n 2 "$3"' \
        _ "$W/wiped.pid" "$MKFS" "$1" "$BOOTREC" > "$2" 2>&1 &
    local kp=$! i
    for i in $(seq 1 120); do grep -q 'TEST HOLD at wiped' "$2" && break; sleep 0.5; done
    timeout 20 sudo -n kill -9 "$(cat "$W/wiped.pid")" 2>/dev/null
    wait "$kp" 2>/dev/null
    sed -n 's/^ *XFS data: *\([0-9]*\) - .*/\1/p' "$2" | head -1
}
inprog_at() {  # <dev> <byte offset>: sb_inprogress of the sector there, and whether the envelope is gone
    sudo -n python3 - "$1" "$2" <<'EOF'
import os, sys, mmap
fd = os.open(sys.argv[1], os.O_RDONLY | os.O_DIRECT)
b = mmap.mmap(-1, 4096)
os.preadv(fd, [b], 0)
env = "gone" if not any(bytes(b)) else "present"   # an mmap iterates as 1-byte bytes objects, each truthy
os.preadv(fd, [b], int(sys.argv[2]))
print("%d env=%s magic=%s" % (b[126], env, bytes(b[0:4]).decode("latin-1")))
EOF
}
for wc in over blank; do
    Lw=$(newloop 512 "w$wc")
    [ "$wc" = over ] && fmt "$Lw" "$W/w${wc}0.out" MKFS_MXFS_RUN_EXCLUSION=1 > /dev/null
    off=$(killed_at_wiped "$Lw" "$W/wkill$wc.out")
    left=$(inprog_at "$Lw" "${off:-0}")
    rc=$(fmt "$Lw" "$W/wrerun$wc.out")
    ip=$(sb_inprog "$Lw")
    st "$CHK" -n "$Lw" > "$W/wchk$wc.out" 2>&1; crc=$?
    if grep -q 'TEST HOLD at wiped' "$W/wkill$wc.out" && [ "$left" = "1 env=gone magic=MXSB" ] && [ "$rc" = 0 ] &&
       grep -q "a stopped mkfs_mxfs run's mark" "$W/wrerun$wc.out" && [ "$ip" = 0 ] && [ "$crc" = 0 ]; then
        case_line "wiped$wc-512" PASS "killed after the envelope wipe: left [$left] at byte $off; the rerun (no -R, exclusion by default) took it over: rc=0, sb_inprogress=0, chk -n rc=0"
    else case_line "wiped$wc-512" FAIL "off=$off left=[$left] rc=$rc sb_inprogress=$ip chk_rc=$crc ($(grep -m2 -iE 'refused|marked|cannot|fail' "$W/wrerun$wc.out" | tr '\n' ' '))"; fi
done
# foreignwiped: another host's mkfs_mxfs run stopped after its wipe: refused without -R, taken over with -R that host
st env MKFS_MXFS_RUN_EXCLUSION=0 "$MKFS" -f -n 2 "$L" > /dev/null 2>&1
sudo -n python3 tests/offline_mark_write.py "$L" 4 otherhost-c wipe > "$W/markw3.out" 2>&1
before=$(head_sum "$L")
rc=$(fmt "$L" "$W/fwiped.out")
after=$(head_sum "$L")
st "$MKFS" -f -n 2 -R otherhost-c "$L" > "$W/fwipedR.out" 2>&1; rcR=$?
ip=$(sb_inprog "$L")
if grep -q MARK_OK "$W/markw3.out" && [ "$rc" = 1 ] && grep -q 'cannot be shown stopped' "$W/fwiped.out" &&
   [ "$before" = "$after" ] && [ "$rcR" = 0 ] && [ "$ip" = 0 ]; then
    case_line foreignwiped-512 PASS "no envelope, another host's mkfs mark: rc=1 without -R, head unchanged; with -R otherhost-c rc=0, sb_inprogress=0"
else case_line foreignwiped-512 FAIL "mark=$(grep -c MARK_OK "$W/markw3.out") rc=$rc before=$before after=$after rcR=$rcR sb_inprogress=$ip ($(grep -m1 -iE 'marked|refused|cannot' "$W/fwiped.out"); R: $(grep -m1 -iE 'refused|fail' "$W/fwipedR.out"))"; fi

# loopshared: a second loop device over the same image (the exclusive open covers one device node only): the
# no-PR shortcut refuses naming the other loop, nothing written (third review, F3)
L2=$(timeout 20 sudo -n losetup -f --show --direct-io=on -b 512 "$W/ctl.img") && echo "$L2" >> "$W/loops"
before=$(head_sum "$L")
timeout 90 sudo -n env MXFS_OFF_BOOT_RECORD="$BOOTREC" "$MKFS" -f -n 2 "$L" > "$W/loopshared.out" 2>&1; rc=$?
after=$(head_sum "$L")
if [ -n "$L2" ] && [ "$rc" = 1 ] && grep -q "maps the same backing file" "$W/loopshared.out" && [ "$before" = "$after" ]; then
    case_line loopshared-512 PASS "rc=1 refused: $(basename "$L2") maps the same image; head unchanged"
else case_line loopshared-512 FAIL "L2=$L2 rc=$rc before=$before after=$after ($(grep -m1 -iE 'refused|answers' "$W/loopshared.out"))"; fi
[ -n "$L2" ] && timeout 20 sudo -n losetup -d "$L2"

# otherlbs: a 512-byte volume's image attached with 4096-byte blocks (a LUN re-exported at another block size): no
# module mounts it there, so it is case (b) -- its window, keys and mark -- and the format passes, chk clean (third
# review, F1: it used to be taken as usable and the claim, reading at the envelope's block size, refused it)
L4=$(timeout 20 sudo -n losetup -f --show --direct-io=on -b 4096 "$W/ctl.img") && echo "$L4" >> "$W/loops"
timeout 20 sudo -n losetup -d "$L" && L=""
rc=$(fmt "$L4" "$W/otherlbs.out")
st "$CHK" -n "$L4" > "$W/otherlbschk.out" 2>&1; crc=$?
if [ "$rc" = 0 ] && grep -q 'cannot be used' "$W/otherlbs.out" && [ "$crc" = 0 ]; then
    case_line otherlbs-4096 PASS "a 512 volume on a 4096 view: case (b), rc=0, chk -n rc=0"
else case_line otherlbs-4096 FAIL "rc=$rc chk_rc=$crc ($(grep -m2 -iE 'refused|could not|cannot' "$W/otherlbs.out" | tr '\n' ' '))"; fi
L=$L4

# damaged: the primary superblock sector zeroed
sudo -n python3 - "$L" <<'EOF'
import os, struct, sys, mmap
fd = os.open(sys.argv[1], os.O_RDWR | os.O_DIRECT)
b = mmap.mmap(-1, 4096)
os.preadv(fd, [b], 0)
off = struct.unpack_from("<Q", b, 88)[0]
z = mmap.mmap(-1, 4096)
os.pwritev(fd, [z], off)
os.fsync(fd)
EOF
rc=$(fmt "$L" "$W/damaged.out" MKFS_MXFS_RUN_EXCLUSION=1)
ok1=0; [ "$rc" = 0 ] && grep -q 'cannot be used' "$W/damaged.out" && ok1=1
sudo -n python3 - "$L" <<'EOF'
import os, struct, sys, mmap
fd = os.open(sys.argv[1], os.O_RDWR | os.O_DIRECT)
b = mmap.mmap(-1, 4096)
os.preadv(fd, [b], 0)
off = struct.unpack_from("<Q", b, 88)[0]
z = mmap.mmap(-1, 4096)
os.pwritev(fd, [z], off)
os.fsync(fd)
EOF
beat "$L" 15; sleep 1
rc2=$(fmt "$L" "$W/damagedlive.out" MKFS_MXFS_RUN_EXCLUSION=1)
wait "$BP"
if [ "$ok1" = 1 ] && [ "$rc2" = 1 ] && grep -q 'heartbeating into it' "$W/damagedlive.out"; then
    case_line damaged-4096 PASS "rc=0 through the device proof; with a slot beating rc=1"
else case_line damaged-4096 FAIL "quiet_rc=$rc ok=$ok1 live_rc=$rc2 ($(grep -m1 -iE 'refused|cannot' "$W/damagedlive.out"))"; fi

echo "outputs: $W (removed at exit)"
if [ "$fails" = 0 ]; then echo "RESULT: PASS mkfs_run_exclusion_check"; exit 0; fi
echo "RESULT: FAIL mkfs_run_exclusion_check fails=$fails"; exit 1
