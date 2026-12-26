#!/bin/bash
# tests/offline_reserve_first_lap.sh <label>
#
# D-OFFLINE-RUN-PRE-RESERVATION-WINDOWS-UNSEEN-OUTSIDE-SB-AND-ENVELOPE, window 1: a fresh offline run marked the primary
# superblock (COMPARE AND WRITE) and only then took its reservation, so an unregistered writer (a released offline tool
# on another host) could write between the two, anywhere outside the superblock and the envelope that the run's second
# look re-reads, unseen.  tools/mxfs_offline.h THE RESERVATION BEFORE THE MARK takes the reservation first
# (MXFS_OFF_RESERVE_FIRST=0 is the control).  Its new crash state -- a run stopped between its RESERVE and its mark
# leaves its MXOR key holding Write Exclusive - Registrants Only over an unmarked superblock -- is removed by a later
# run (MXFS_OFF_UNMARKED_WAIT_MS, 0 = control) and by a mount (module tool_resv_unmarked_ms, 0 = control).
#
# STEPS.  Power up the two pool nodes; prep with the frozen tool set (format, module, mount); unmount both.  The tool
#   set is copied to A's and B's own disks and md5-checked.  A settling chk_mxfs -y on A.  Then:
#   W-fix / W-ctl  A runs chk_mxfs -y held at the 'marked' stage (MXFS_OFF_TEST_HOLD=marked:20; W-ctl with
#                  MXFS_OFF_RESERVE_FIRST=0).  Inside the hold B, which holds no key, reads one 4 KiB block from the
#                  middle of the LUN and writes the same bytes back (O_DIRECT): the write of an unregistered writer
#                  inside window 1, harmless whichever way it goes.  Then A's run is let finish.
#   C1  A runs chk_mxfs -y held at 'reserved' (its reservation held, nothing marked) and is killed (SIGKILL, by the
#       pid it wrote).  The LUN's keys and reservation and the superblock's mark are read from B.  Then a mount on B
#       with tool_resv_unmarked_ms=0 (control), then one with the default 2000 on the same state; B unmounts.
#   C2  The same crash again.  Then chk_mxfs -y on B with MXFS_OFF_UNMARKED_WAIT_MS=0 (control), then with the
#       default on the same state.
#   C3  The same crash again; then on A itself, whose own initiator holds the key: chk_mxfs -y (no -r), then
#       chk_mxfs -y -r.
#   A cold chk_mxfs -n on A.
#   RZ-ctl / RZ-fix  A formats its LUN short of its size (mkfs_mxfs -d RZ_DATA, default 12G) and runs resize_mxfs -v
#       held at 'marked' (RESIZE_MXFS_TEST_HOLD=marked:20; RZ-ctl with MXFS_OFF_RESERVE_FIRST=0); inside the hold B
#       writes the W block back unchanged; the resize finishes; chk_mxfs -n.
#   Last, the keys and reservation from B.
# READ (each a check line; RESULT PASS needs every one).
#   W-ctl DEMONSTRATED: B's write-back rc 0 (the unregistered write landed inside the window); A's run ends 0 or 1.
#   W-fix PASS: B's write-back failed (nonzero); A's run ends 0 or 1; A's run printed that it held the reservation.
#   C1 state: one MXOR key registered, the reservation 'Write Exclusive, registrants only', the superblock unmarked.
#   C1 control: the mount refused (rc nonzero) with P-PRLEDGER-TOOL-RESV in B's kernel log.
#   C1 fix: the mount rc 0 with P-PRLEDGER-TOOL-RESV-UNMARKED-PREEMPTED; after B's unmount no MXOR key is left.
#   C2 state: as C1's.  C2 control: chk_mxfs -y printed its claim's refusal on the registered run key and preempted
#     nothing (its exit code is not the verdict: a refused claim leaves a read-only check, rc 0 when nothing needed
#     writing).  C2 fix: chk_mxfs -y ends 0 or 1 and
#     printed 'preempted'; no MXOR key and no reservation left after it.
#   C3 state: as C1's.  C3 without -r: it printed that the key is registered on this host's own initiator, and the
#     key is still there after it.  C3 -r: chk_mxfs -y -r ends 0 or 1 and printed that the key moved off this host's
#     initiator; no MXOR key and no reservation after it.
#   Cold chk_mxfs -n rc 0.
#   RZ-ctl DEMONSTRATED: B's write-back rc 0; the resize ends 0; chk_mxfs -n 0.  RZ-fix PASS: B's write-back refused;
#     the resize's 'holding the LUN's reservation' line comes before its 'TEST HOLD at marked' line; it ends 0;
#     chk_mxfs -n 0.
#   At the end no key and no reservation.
#   ABORT: an instrument failed (a capture, the tool copy, the prep, a hold never reached).
# Env: TOOLSET (required: /mxfs/evidence/tools/<label>), MXFS_CONFIG (default 2/disk/caw/direct), MXFS_NODE_LIST /
#   MXFS_POOL_NODES (two nodes).  The module is the prep's (the queue's #@module).
# Bound (derived): power-up, prep and a few probes 234 s (twice lapq_cgo1's 117 s); tool copies 2 x 22; the settle 22;
#   each W arm: the 20 s hold + the run 22 (twice lapq_rx6's 11 s) + B's read and write 5 + polls 10 = 57, x2 = 114;
#   each C crash: the hold reached 15 + the kill 5 + three reads 15 = 35, x2 = 70; C1's two mounts 2 x (30 + the 2 s
#   wait) + an unmount 10 = 74; C2's two runs 2 x (22 + 2) = 48; the cold check 22 and two key reads 10.
#   Sum 234 + 44 + 22 + 114 + 70 + 74 + 48 + 32 = 638 s.  C3: the crash 35 + two runs on A 2 x (22 + 2) + two key reads
#   10 = 93.  Each RZ arm: mkfs 40 + the 20 s hold + the resize 30 + B's read and write 5 + polls 10 + chk -n 22 + a key
#   read 5 = 132, x2 = 264.  Total 995 s; line bound 1020.
set -u
LABEL=${1:?label}
HERE="$(cd "$(dirname "$0")/.." && pwd)"
cd "$HERE" || exit 2
TREE=$(basename "$PWD")
export MXFS_NODE_LIST=${MXFS_NODE_LIST:-${MXFS_POOL_NODES:-}}
A=${MXFS_NODE_LIST%%,*}
B=$(echo "$MXFS_NODE_LIST" | cut -d, -f2)
[ -n "$A" ] && [ -n "$B" ] && [ "$A" != "$B" ] || { echo "RESULT: ABORT label=$LABEL stage=nodes two pool nodes needed (got '$MXFS_NODE_LIST')"; exit 2; }
export MXFS_CONFIG=${MXFS_CONFIG:-2/disk/caw/direct}
TOOLSET=${TOOLSET:?TOOLSET: the frozen tool set (/mxfs/evidence/tools/<label>)}
BINS="chk_mxfs resize_mxfs mkfs_mxfs mxfs_admin"
MNT=/mnt/shared
NT=/var/tmp/rfirst_tools_$LABEL
OUT=/mxfs/evidence/$(date -u +%Y%m%dT%H%M%SZ)_rfirst_$LABEL
mkdir -p "$OUT"
fails=0
. "$HERE/tests/lib/rig.sh"
. "$HERE/tests/lib/lap_wait_bound.sh"
s0=$(date +%s); el() { echo $(( $(date +%s) - s0 )); }
field() { grep -aoE "(^| )$2=[^ ]*" "$1" | head -1 | cut -d= -f2; }
abort() { echo "ABORT: $2"; echo "RESULT: ABORT label=$LABEL stage=$1 evidence=$OUT"; exit 2; }
READER="python3 /src/$TREE/tests/lib/offline_sector_read.py"
P=/sys/module/mxfs/parameters
echo "=== offline_reserve_first_lap label=$LABEL config=$MXFS_CONFIG A=$A B=$B toolset=$TOOLSET module=$(modinfo -F srcversion "${MXFS_KO:-./mxfs.ko}" 2>/dev/null) $(date -u +%FT%TZ) ==="
( cd "$TOOLSET" && md5sum $BINS ) > "$OUT/tools.md5" 2>&1 || abort tools "no frozen tool set at $TOOLSET"

lap_wait_bounded 102 $((102 + 240)) "$OUT/power.waits" scripts/lab_power.sh up "$A" "$B" < /dev/null > "$OUT/power.log" 2>&1 || abort power "power-up of $A,$B"
ensure_src_or_abort "$A"
ensure_src_or_abort "$B"
MXFS_TOOLS_DIR="$TOOLSET" MXFS_FORCE_PREP=1 ./run.sh "$MXFS_CONFIG" --pool prep_cluster < /dev/null > "$OUT/prep.log" 2>&1 || abort prep "prep_cluster failed"
lun_of() { rs 15 "$1" "awk '\$2 == \"$MNT\" && \$3 == \"mxfs\" {print \$1}' /proc/mounts | head -1" | tr -d '\r\n'; }
LA=$(lun_of "$A"); LB=$(lun_of "$B")
[ -n "$LA" ] && [ -n "$LB" ] || abort device "no mxfs mount after the prep (A '$LA', B '$LB')"
[ "$(rs 15 "$B" "[ -e $P/tool_resv_unmarked_ms ] && echo Y" | tr -d '\r\n')" = Y ] || abort module "B's module has no tool_resv_unmarked_ms"
for n in "$A" "$B"; do
    value_now_into urc "$n" 110 "$OUT/umount_$n.txt" '^UMOUNT_RC=[0-9]+$' "the unmount on $n" "timeout 90 umount $MNT; echo UMOUNT_RC=\$?"
    [ "${urc#UMOUNT_RC=}" = 0 ] || abort umount "the unmount on $n failed"
    measure "$n" 40 "$OUT/tools_$n.txt" '^PUSHED=' "the tool set's copy onto $n" \
        "mkdir -p $NT && cd $TOOLSET && cp -f $BINS $NT/ && cd $NT && md5sum $BINS | sed 's/^/  /'; echo PUSHED=\$?"
    diff <(awk '{print $1, $2}' "$OUT/tools.md5") <(grep -a '^  ' "$OUT/tools_$n.txt" | awk '{print $1, $2}') > /dev/null || abort tools "$n does not hold the frozen tool set ($NT)"
done

# resize_mxfs -n exits 1 by design on a volume with nothing to grow: its exit code is printed, not returned
measure "$A" 40 "$OUT/geom.txt" 'xfs_data_offset=' "the dry run's geometry on A" "timeout 30 $NT/resize_mxfs -n -v $LA 2>&1; echo GEOM_RC=\$?"
OFF=$(sed -n 's/.*xfs_data_offset=\([0-9]*\).*/\1/p' "$OUT/geom.txt" | head -1)
LBSN=$(rs 15 "$A" "blockdev --getss $LA" | tr -dc '0-9')
SZ=$(rs 15 "$B" "blockdev --getsize64 $LB" | tr -dc '0-9')
[ -n "$OFF" ] && [ -n "$LBSN" ] && [ -n "$SZ" ] || abort geom "no xfs_data_offset, sector size or LUN size"
SK=$(( SZ / 4096 / 2 ))      # a 4 KiB block in the middle of the LUN, read and written back unchanged
value_now_into src "$A" 130 "$OUT/settle.txt" '^SETTLE_RC=[0-9]+$' "the settling chk_mxfs -y on A" "timeout 120 $NT/chk_mxfs -y $LA > /dev/null 2>&1; echo SETTLE_RC=\$?"
case "${src#SETTLE_RC=}" in 0|1) ;; *) abort settle "the settling chk_mxfs -y on $A ended ${src#SETTLE_RC=}" ;; esac

sb() { measure "$B" 30 "$OUT/sb_$1.txt" '^SB ip=[0-9]+ ' "the superblock sector ($1) from B" "timeout 20 $READER sb $LB $OFF $LBSN"; }
keys() { measure "$B" 30 "$OUT/keys_$1.txt" '^RESV ' "the LUN's keys and reservation ($1) from B" "echo KEYS \$(sg_persist --in -k $LB 2>&1 | tail -n +3 | tr '\n' ' '); echo RESV \$(sg_persist --in -r $LB 2>&1 | tail -n +3 | tr '\n' ' ')"; }
mxor_n() { grep -a '^KEYS ' "$OUT/keys_$1.txt" | grep -aoic '0x4d584f52'; }
wero_n() { grep -a '^RESV ' "$OUT/keys_$1.txt" | grep -aic 'registrants only'; }
noresv_n() { grep -ac 'NO reservation held' "$OUT/keys_$1.txt"; }
# wait_text <node> <file> <text> <bound s>: 1 once the node's file carries the text inside the bound, else 0
wait_text() {
    local t0=$(date +%s)
    while [ $(( $(date +%s) - t0 )) -lt "$4" ]; do
        [ "$(rs 15 "$1" "grep -qF -- '$3' $2 && echo Y" | tr -d '\r\n')" = Y ] && { echo 1; return; }
        sleep 1
    done
    echo 0
}
# finish_run <node> <tag>: wait for the background run's own end (60 s) and keep its output; prints its rc or 'none'
finish_run() {
    local t0=$(date +%s) rc=""
    while [ $(( $(date +%s) - t0 )) -lt 60 ]; do
        rc=$(rs 15 "$1" "cat /proc/\$(cat $NT/$2.pid)/stat >/dev/null 2>&1 && echo RUN || echo DONE" | tr -d '\r\n')
        [ "$rc" = DONE ] && break
        sleep 1
    done
    measure "$1" 20 "$OUT/run_$2.txt" '^RUN_END$' "chk_mxfs ($2)'s output" "cat $NT/$2.out; echo RUN_END"
    [ "$rc" = DONE ] || echo none
}

# ---- W: an unregistered writer inside window 1 ----
w_arm() {
    local arm=$1 env=$2 h wb
    start_run "$A" "$LA" "w_$arm" "MXFS_OFF_TEST_HOLD=marked:20 $env"
    h=$(wait_text "$A" "$NT/w_$arm.out" 'TEST HOLD at marked for' 30)
    [ "$h" = 1 ] || abort hold "W-$arm: A's run never reached the marked hold"
    measure "$B" 30 "$OUT/wb_$arm.txt" '^WB_RC=' "B's write-back ($arm)" \
        "echo 'rfirst-wb-$arm-$LABEL' > /dev/kmsg; dd if=$LB of=/tmp/rfirst_blk bs=4096 skip=$SK count=1 iflag=direct 2>/dev/null; echo RD_RC=\$?; dd if=/tmp/rfirst_blk of=$LB bs=4096 seek=$SK count=1 oflag=direct conv=notrunc 2>/tmp/rfirst_wb.err; echo WB_RC=\$?; tail -1 /tmp/rfirst_wb.err; echo CONFLICT_LINES=\$(dmesg | sed -n '/rfirst-wb-$arm-$LABEL/,\$p' | grep -ci 'reservation conflict')"
    [ "$(field "$OUT/wb_$arm.txt" RD_RC)" = 0 ] || abort read "W-$arm: B could not read the block it writes back"
    finish_run "$A" "w_$arm" > /dev/null
    wb=$(field "$OUT/wb_$arm.txt" WB_RC)
    eval "WB_$arm=\$wb"
    eval "WRC_$arm=\$(grep -ao 'CHK_RC=[0-9]*' \"\$OUT/run_w_$arm.txt\" | tail -1 | cut -d= -f2)"
    keys "w_$arm"
}
# start_run <node> <dev> <tag> <env>: chk_mxfs -y in the background on the node, its shell's pid in $NT/<tag>.pid, its
# output in $NT/<tag>.out ending CHK_RC=<rc> when it returns by itself
start_run() {
    local st
    st=$(rs 15 "$1" "rm -f $NT/$3.pid $NT/$3.out; nohup sh -c 'echo \$\$ > $NT/$3.pid; env $4 $NT/chk_mxfs -y $2; echo CHK_RC=\$?' > $NT/$3.out 2>&1 < /dev/null & echo STARTED" | tr -d '\r' | tail -1)
    [ "$st" = STARTED ] || abort start "chk_mxfs ($3) could not be started on $1"
}
w_arm ctl "MXFS_OFF_RESERVE_FIRST=0"
w_arm fix ""
held_fix=$(grep -ac 'holding the LUN.s reservation' "$OUT/run_w_fix.txt")

# ---- C: a run killed between its reservation and its mark ----
# crash <tag>: A's chk_mxfs -y held at 'reserved', killed by its pid (the chk_mxfs process itself: exec, no shell left)
crash() {
    local st h
    st=$(rs 15 "$A" "rm -f $NT/$1.pid $NT/$1.out; nohup sh -c 'echo \$\$ > $NT/$1.pid; exec env MXFS_OFF_TEST_HOLD=reserved:120 $NT/chk_mxfs -y $LA' > $NT/$1.out 2>&1 < /dev/null & echo STARTED" | tr -d '\r' | tail -1)
    [ "$st" = STARTED ] || abort start "the crash run ($1) could not be started on $A"
    h=$(wait_text "$A" "$NT/$1.out" 'TEST HOLD at reserved for' 30)
    [ "$h" = 1 ] || abort hold "$1: A's run never reached the reserved hold"
    measure "$A" 20 "$OUT/kill_$1.txt" '^KILLED=' "the kill of A's run ($1)" "kill -9 \$(cat $NT/$1.pid); sleep 1; cat $NT/$1.out; echo KILLED=\$?"
    keys "$1_state"; sb "$1_state"
}
crash c1
c1_mxor=$(mxor_n c1_state); c1_wero=$(wero_n c1_state); c1_ip=$(field "$OUT/sb_c1_state.txt" ip)
# a mount on B, the module's parameter set first; prints MOUNT_RC=
mount_b() {
    measure "$B" 60 "$OUT/mount_$1.txt" '^MOUNT_RC=' "the mount on B ($1)" \
        "echo $2 > $P/tool_resv_unmarked_ms; echo 'rfirst-mount-$1-$LABEL' > /dev/kmsg; timeout 45 mount -t mxfs $LB $MNT; echo MOUNT_RC=\$?; dmesg | sed -n '/rfirst-mount-$1-$LABEL/,\$p' | grep -a 'P-PRLEDGER-TOOL-RESV' | cut -c1-300"
}
mount_b c1ctl 0
mount_b c1fix 2000
c1_ctl_rc=$(field "$OUT/mount_c1ctl.txt" MOUNT_RC); c1_ctl_ref=$(grep -ac 'P-PRLEDGER-TOOL-RESV path=' "$OUT/mount_c1ctl.txt")
c1_fix_rc=$(field "$OUT/mount_c1fix.txt" MOUNT_RC); c1_fix_pre=$(grep -ac 'P-PRLEDGER-TOOL-RESV-UNMARKED-PREEMPTED' "$OUT/mount_c1fix.txt")
value_now_into urc "$B" 110 "$OUT/umount_c1.txt" '^UMOUNT_RC=[0-9]+$' "B's unmount after C1" "timeout 90 umount $MNT; echo UMOUNT_RC=\$?; echo 2000 > $P/tool_resv_unmarked_ms"
keys c1_after; c1_after_mxor=$(mxor_n c1_after)

crash c2
c2_mxor=$(mxor_n c2_state); c2_wero=$(wero_n c2_state); c2_ip=$(field "$OUT/sb_c2_state.txt" ip)
value_now_into r "$B" 60 "$OUT/run_c2ctl.txt" '^CHK_RC=[0-9]+$' "chk_mxfs -y on B (C2 control)" "MXFS_OFF_UNMARKED_WAIT_MS=0 timeout 50 $NT/chk_mxfs -y $LB 2>&1; echo CHK_RC=\$?"
c2_ctl_rc=${r#CHK_RC=}
# chk_mxfs -y whose claim is refused goes on as a read-only check and exits 0 when it had nothing to write (lapq_rf1
# lap 1): the refusal is its printed line, not its exit code
c2_ctl_ref=$(grep -ac 'refused: [0-9]* registered PR key' "$OUT/run_c2ctl.txt"); c2_ctl_pre=$(grep -ac 'preempted' "$OUT/run_c2ctl.txt")
value_now_into r "$B" 60 "$OUT/run_c2fix.txt" '^CHK_RC=[0-9]+$' "chk_mxfs -y on B (C2 fix)" "timeout 50 $NT/chk_mxfs -y $LB 2>&1; echo CHK_RC=\$?"
c2_fix_rc=${r#CHK_RC=}; c2_fix_pre=$(grep -ac 'held the LUN through the wait: preempted' "$OUT/run_c2fix.txt")
keys c2_after; c2_after_mxor=$(mxor_n c2_after); c2_after_nores=$(noresv_n c2_after)

# ---- C3: the same crash, then the runs on the SAME host (A), whose own initiator holds the key ----
crash c3
c3_mxor=$(mxor_n c3_state); c3_wero=$(wero_n c3_state); c3_ip=$(field "$OUT/sb_c3_state.txt" ip)
value_now_into r "$A" 60 "$OUT/run_c3nor.txt" '^CHK_RC=[0-9]+$' "chk_mxfs -y on A without -r (C3)" "timeout 50 $NT/chk_mxfs -y $LA 2>&1; echo CHK_RC=\$?"
c3_nor_ref=$(grep -ac "registered on this host's own initiator" "$OUT/run_c3nor.txt")
keys c3_mid; c3_mid_mxor=$(mxor_n c3_mid)
value_now_into r "$A" 60 "$OUT/run_c3r.txt" '^CHK_RC=[0-9]+$' "chk_mxfs -y -r on A (C3)" "timeout 50 $NT/chk_mxfs -y -r $LA 2>&1; echo CHK_RC=\$?"
c3_r_rc=${r#CHK_RC=}; c3_r_moved=$(grep -ac "this host's initiator held the unmarked run key" "$OUT/run_c3r.txt")
keys c3_after; c3_after_mxor=$(mxor_n c3_after); c3_after_nores=$(noresv_n c3_after)

value_now_into r "$A" 60 "$OUT/chk_n.txt" '^CHK_RC=[0-9]+$' "the cold chk_mxfs -n on A" "timeout 50 $NT/chk_mxfs -n $LA > /dev/null 2>&1; echo CHK_RC=\$?"
CN=${r#CHK_RC=}

# ---- RZ: resize_mxfs's own window 1 (an unregistered writer between its mark and its reservation) ----
# Each arm formats A's LUN short of its size (mkfs_mxfs -d RZ_DATA) so resize_mxfs has a grow to make, then runs
# resize_mxfs -v held at 'marked' (RESIZE_MXFS_TEST_HOLD=marked:20; ctl with MXFS_OFF_RESERVE_FIRST=0); inside the hold B
# writes the W block back unchanged, the same bytes it read, while the resize writes nothing (it is held): harmless
# whichever way it goes.
RZ_DATA=${RZ_DATA:-12G}
rz_arm() {
    local arm=$1 env=$2 h st
    value_now_into r "$A" 120 "$OUT/rz_mkfs_$arm.txt" '^MKFS_RC=[0-9]+$' "mkfs_mxfs -d $RZ_DATA on A ($arm)" "timeout 110 $NT/mkfs_mxfs -f -n 32 -d $RZ_DATA $LA > /dev/null 2>&1; echo MKFS_RC=\$?"
    [ "${r#MKFS_RC=}" = 0 ] || abort rzmkfs "RZ-$arm: mkfs_mxfs -d $RZ_DATA on A ended ${r#MKFS_RC=}"
    st=$(rs 15 "$A" "rm -f $NT/rz_$arm.pid $NT/rz_$arm.out; nohup sh -c 'echo \$\$ > $NT/rz_$arm.pid; env RESIZE_MXFS_TEST_HOLD=marked:20 $env $NT/resize_mxfs -v $LA; echo RSZ_RC=\$?' > $NT/rz_$arm.out 2>&1 < /dev/null & echo STARTED" | tr -d '\r' | tail -1)
    [ "$st" = STARTED ] || abort start "resize_mxfs (RZ-$arm) could not be started on $A"
    h=$(wait_text "$A" "$NT/rz_$arm.out" 'TEST HOLD at marked' 60)
    [ "$h" = 1 ] || abort hold "RZ-$arm: A's resize never reached the marked hold"
    measure "$B" 30 "$OUT/rzwb_$arm.txt" '^WB_RC=' "B's write-back (RZ-$arm)" \
        "dd if=$LB of=/tmp/rfirst_rzblk bs=4096 skip=$SK count=1 iflag=direct 2>/dev/null; echo RD_RC=\$?; dd if=/tmp/rfirst_rzblk of=$LB bs=4096 seek=$SK count=1 oflag=direct conv=notrunc 2>/tmp/rfirst_rzwb.err; echo WB_RC=\$?; tail -1 /tmp/rfirst_rzwb.err"
    [ "$(field "$OUT/rzwb_$arm.txt" RD_RC)" = 0 ] || abort read "RZ-$arm: B could not read the block it writes back"
    local t0=$(date +%s)
    while [ $(( $(date +%s) - t0 )) -lt 90 ]; do
        [ "$(rs 15 "$A" "grep -q '^RSZ_RC=' $NT/rz_$arm.out && echo Y" | tr -d '\r\n')" = Y ] && break
        sleep 2
    done
    measure "$A" 20 "$OUT/rz_run_$arm.txt" '^RUN_END$' "resize_mxfs (RZ-$arm)'s output" "cat $NT/rz_$arm.out; echo RUN_END"
    eval "RZWB_$arm=\$(field \"\$OUT/rzwb_\$arm.txt\" WB_RC)"
    eval "RZRC_$arm=\$(grep -ao 'RSZ_RC=[0-9]*' \"\$OUT/rz_run_\$arm.txt\" | tail -1 | cut -d= -f2)"
    value_now_into r "$A" 60 "$OUT/rz_chk_n_$arm.txt" '^CHK_RC=[0-9]+$' "chk_mxfs -n after RZ-$arm" "timeout 50 $NT/chk_mxfs -n $LA > /dev/null 2>&1; echo CHK_RC=\$?"
    eval "RZCN_$arm=\${r#CHK_RC=}"
    keys "rz_$arm"
}
rz_arm ctl "MXFS_OFF_RESERVE_FIRST=0"
rz_arm fix ""
rz_held_fix=$(grep -ac 'holding the LUN.s reservation' "$OUT/rz_run_fix.txt")
rz_resv_line=$(grep -anF "holding the LUN's reservation" "$OUT/rz_run_fix.txt" | head -1 | cut -d: -f1); rz_hold_line=$(grep -anF 'TEST HOLD at marked' "$OUT/rz_run_fix.txt" | head -1 | cut -d: -f1)
keys end; end_nores=$(noresv_n end); end_keys=$(grep -a '^KEYS ' "$OUT/keys_end.txt" | grep -aoic '0x[0-9a-f]\{16\}')

ok01() { case "$1" in 0|1) echo 1 ;; *) echo 0 ;; esac; }
ck "W-ctl: B's unregistered write-back landed inside the window (control demonstrates window 1)" "$WB_ctl" 0
ck "W-ctl: A's run ended 0 or 1" "$(ok01 "$WRC_ctl")" 1
ck "W-fix: B's unregistered write-back was refused" "$( [ -n "$WB_fix" ] && [ "$WB_fix" != 0 ] && echo 1 || echo 0)" 1
ck "W-fix: A's run ended 0 or 1" "$(ok01 "$WRC_fix")" 1
ck "W-fix: A's run held the reservation" "$( [ "$held_fix" -ge 1 ] && echo 1 || echo 0)" 1
ck "C1 state: one MXOR key registered" "$( [ "$c1_mxor" -ge 1 ] && echo 1 || echo 0)" 1
ck "C1 state: Write Exclusive, registrants only" "$( [ "$c1_wero" -ge 1 ] && echo 1 || echo 0)" 1
ck "C1 state: the superblock unmarked" "$c1_ip" 0
ck "C1 control: the mount refused" "$( [ -n "$c1_ctl_rc" ] && [ "$c1_ctl_rc" != 0 ] && echo 1 || echo 0)" 1
ck "C1 control: P-PRLEDGER-TOOL-RESV" "$( [ "$c1_ctl_ref" -ge 1 ] && echo 1 || echo 0)" 1
ck "C1 fix: the mount rc 0" "$c1_fix_rc" 0
ck "C1 fix: P-PRLEDGER-TOOL-RESV-UNMARKED-PREEMPTED" "$( [ "$c1_fix_pre" -ge 1 ] && echo 1 || echo 0)" 1
ck "C1 fix: no MXOR key after B's unmount" "$c1_after_mxor" 0
ck "C2 state: one MXOR key, registrants only, unmarked" "$( [ "$c2_mxor" -ge 1 ] && [ "$c2_wero" -ge 1 ] && echo 1 || echo 0)$c2_ip" 10
ck "C2 control: chk_mxfs -y's claim refused on the run key, nothing preempted" "$( [ "$c2_ctl_ref" -ge 1 ] && echo 1 || echo 0)$c2_ctl_pre" 10
ck "C2 fix: chk_mxfs -y ended 0 or 1" "$(ok01 "$c2_fix_rc")" 1
ck "C2 fix: it preempted the unmarked key" "$( [ "$c2_fix_pre" -ge 1 ] && echo 1 || echo 0)" 1
ck "C2 fix: no MXOR key and no reservation after it" "$c2_after_mxor$( [ "$c2_after_nores" -ge 1 ] && echo 1 || echo 0)" 01
ck "C3 state: one MXOR key, registrants only, unmarked" "$( [ "$c3_mxor" -ge 1 ] && [ "$c3_wero" -ge 1 ] && echo 1 || echo 0)$c3_ip" 10
ck "C3 without -r: refused naming this host's own initiator, the key left" "$( [ "$c3_nor_ref" -ge 1 ] && echo 1 || echo 0)$( [ "$c3_mid_mxor" -ge 1 ] && echo 1 || echo 0)" 11
ck "C3 -r: chk_mxfs -y -r ended 0 or 1" "$(ok01 "$c3_r_rc")" 1
ck "C3 -r: the key moved off this host's initiator" "$( [ "$c3_r_moved" -ge 1 ] && echo 1 || echo 0)" 1
ck "C3 -r: no MXOR key and no reservation after it" "$c3_after_mxor$( [ "$c3_after_nores" -ge 1 ] && echo 1 || echo 0)" 01
ck "cold chk_mxfs -n" "$CN" 0
ck "RZ-ctl: B's unregistered write-back landed inside resize's window 1 (control)" "$RZWB_ctl" 0
ck "RZ-ctl: the resize ended 0" "$RZRC_ctl" 0
ck "RZ-ctl: chk_mxfs -n after it" "$RZCN_ctl" 0
ck "RZ-fix: B's unregistered write-back was refused" "$( [ -n "$RZWB_fix" ] && [ "$RZWB_fix" != 0 ] && echo 1 || echo 0)" 1
ck "RZ-fix: the reservation held before the marked hold" "$( [ -n "$rz_resv_line" ] && [ -n "$rz_hold_line" ] && [ "$rz_resv_line" -lt "$rz_hold_line" ] && echo 1 || echo 0)" 1
ck "RZ-fix: the resize ended 0" "$RZRC_fix" 0
ck "RZ-fix: chk_mxfs -n after it" "$RZCN_fix" 0
ck "at the end: no key and no reservation" "$end_keys$( [ "$end_nores" -ge 1 ] && echo 1 || echo 0)" 01
echo "RESULT: $( [ $fails = 0 ] && echo PASS || echo FAIL ) label=$LABEL fails=$fails wb=$WB_ctl/$WB_fix wrc=$WRC_ctl/$WRC_fix c1=mxor$c1_mxor,wero$c1_wero,ip$c1_ip mount=$c1_ctl_rc/$c1_fix_rc preempted=$c1_fix_pre c2=mxor$c2_mxor,wero$c2_wero,ip$c2_ip chk=$c2_ctl_rc/$c2_fix_rc preempted=$c2_fix_pre c3=ref$c3_nor_ref,moved$c3_r_moved,rc$c3_r_rc,after_mxor$c3_after_mxor rz=wb$RZWB_ctl/$RZWB_fix,rc$RZRC_ctl/$RZRC_fix,chk$RZCN_ctl/$RZCN_fix chk_n=$CN wall=$(el)s evidence=$OUT"
[ $fails = 0 ]
