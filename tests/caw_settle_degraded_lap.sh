#!/bin/bash
# caw_settle_degraded_lap.sh <arm> <label> — does a mount whose own-slot settle
# purge failed still get its departure certified clean?
#
# D-CAW-DEGRADED-SETTLE-LEAK-CAN-BE-CERTIFIED-CLEAN-AT-DEPARTURE: the settle
# (mxfs_v5_dlm_settle_own_slot) that fails takes the leak and the mount goes on;
# bits of the slot index may then lie outside the held list and the owed
# registry, which is all the CAW teardown's clean-departure census reads, so the
# departure is certified clean over them and the next fresh claim of the index
# inherits them.  caw_settle_degraded_unclean=1 makes that departure unclean.
#
# One lap on a prepared 2-node CAW pool (run it after
# `MXFS_FORCE_PREP=1 ./run.sh 2/disk/caw/direct --pool prep_cluster`, both mounted):
#   1  B unmounts; caw_inject_settle_degraded=1 and caw_settle_degraded_unclean=<arm>
#      are written on B; B mounts: its settle takes the degraded arm
#      (P226-INJECT-SETTLE-DEGRADED, P226-SETTLE-DEGRADED)
#   2  B unmounts again, timed
#   3  A's kernel log: arm 1 must show B recovered as for a death
#      (P163-RECOVERY-COMPLETE for B's slot inside 90 s) and B's log
#      P-DEPART-UNCLEAN-SETTLE-DEGRADED with no clean GOODBYE; arm 0 is the
#      control and shows the clean departure the record says is wrong
#   4  B mounts again (under 30 s), both unmount, chk_mxfs on A must be clean
# The injection skips the purge rather than leaving real bits behind, so this
# lap verifies the certificate, not a leak's clearance (ORPHAN=1 plants one
# real untracked bit of B's on its file's slot, and the successor's write
# shows whether it was taken untracked).
#
# INJ=1 (default) or 2 is the value written to caw_inject_settle_degraded.
# B is also armed with caw_settle_defer=0 (read back as settle_defer= on the ARMED line): the injection sits in
# the mount barrier's own-slot settle (dlm/v5_mount.c, Phase 1), and with the settle deferred to its thread (the
# default since lapq_adm2) that code is never reached, so B departs clean and nothing downstream is the path
# under test (lapq_bsd1 2026-11-18: 'ARMED inject=2', P226-SETTLE-DEFERRED, no P226-INJECT line, B's lone
# remount admitted, A's mount no bootstrap).  B's mounts from then on in the lap settle in the barrier too; A's
# mounts, the bootstrap among them, keep the module's default.
# With the fix on, the unmount retries the failed settle purge first:
#   INJ=1  the retry runs for real and completes (P-DEPART-SETTLE-RETRY-OK, no
#          unclean line, no recovery of B on A; with ORPHAN=1 it purges >= 1)
#   INJ=2  the retry fails too (P226-INJECT-DEPART-RETRY-FAIL): the departure
#          is unclean and A recovers B, as in step 3
#   INJ=3  the settle plants TWO orphans (ORPHAN=2, two files) and purges for
#          real with caw_inject_purge_fail_nth=2: the first orphan is cleared,
#          the second's rewrite fails, so the settle's purge ends PARTIAL
#          through its own error path (P226-INJECT-PURGE-WFAIL,
#          P231-PURGE-INCOMPLETE purged=1 wfail=1, P226-SETTLE-DEGRADED); the
#          unmount's retry must then purge the one left
# LAST=1: A unmounts BEFORE B's graded departure, so B departs as the last
# node and remounts alone (the case where an unclean departure would leave
# this host's remount refused); then A mounts again so both unmount at the end.
# LAST=1 with INJ=2 (the retry fails too, no peer mounted): B's departure is
# unclean with nobody to recover it, so B's same-boot remount must be REFUSED
# (P305-PR-SAME-BOOT-DIRTY-PREDECESSOR) without freeing the slot; A then mounts
# and recovers B's slot (P163-RECOVERY-COMPLETE inside 90 s), and B mounts.
#
# Arm D: the fix as the module's DEFAULT -- caw_settle_degraded_unclean is not
# written, only read back, and must read 1 (else ABORT: the lap would be the
# control under another name).
#
# Bound (derived): unmount 60 + parameter writes 20 + mount 100 + unmount 60 +
# A's recovery 90 + mount 100 + two unmounts 120 + chk 70 + logs 2 x 30 = 680 s.
# ORPHAN=1|2 adds the files (30 each) and the writes (90 each): 820 s for one,
# 940 s for two.  LAST=1 adds A's early unmount 70 and A's remount 110 (860 s);
# with INJ=2 instead B's refused remount 110, A's recovering mount 110 and the
# wait for its recovery 90 (1060 s).
# Exit: 0 PASS, 1 FAIL, 2 ABORT.
set -u
ARM=${1:?arm 0|1|D}
LABEL=${2:?label}
case "$ARM" in 0|1) ARMV=$ARM ;; D) ARMV=1 ;; *) echo "RESULT: ABORT arm must be 0, 1 or D"; exit 2 ;; esac
INJ=${INJ:-1}
LAST=${LAST:-0}
case "$INJ" in 1|2|3) ;; *) echo "RESULT: ABORT INJ must be 1, 2 or 3"; exit 2 ;; esac
[ "$INJ" = 3 ] && ORPHAN=2
# the arm whose departure must be unclean: the fix with its retry failing
UNCLEAN_EXPECTED=0; [ "$ARMV" = 1 ] && [ "$INJ" = 2 ] && UNCLEAN_EXPECTED=1
# BOOT=1: LAST=1 INJ=2 ORPHAN=1 -- B's unclean departure as the last node is recovered by A's mount through the
# whole-cluster bootstrap, which adopts B's slot and settles it WITHOUT a purge (P226-SETTLE-PASS1-NOPURGE), so the
# planted orphan rides into A's tenure; the question is A's own departure: NPR=1 (caw_settle_nopurge_retry) must
# purge it there (P-DEPART-SETTLE-RETRY-OK why=nopurge purged>=1, P141-DEAD-EXCLR for the orphan's inode), NPR=0
# is the control (no purge of it anywhere).  Nobody writes the orphan's file in this variant: a write would track
# the bit and release it at unmount, hiding exactly what is measured.
BOOT=0
if [ "$LAST" = 1 ] && [ "${ORPHAN:-0}" != 0 ]; then
    [ "$UNCLEAN_EXPECTED" = 1 ] && [ "${ORPHAN:-0}" = 1 ] || { echo "RESULT: ABORT LAST=1 combines with ORPHAN=1 only with the retry failing (INJ=2, arm 1|D)"; exit 2; }
    BOOT=1
fi
# NPR=default: write nothing and grade the loaded default as the fix (NPR=1), after reading it back as 1 on both
# nodes -- the verification of the default flip's own build (lapq_csd6).
NPR=${NPR:-}
case "$NPR" in ''|0|1|default) ;; *) echo "RESULT: ABORT NPR must be 0, 1 or default"; exit 2 ;; esac
[ "$BOOT" = 1 ] && [ -z "$NPR" ] && { echo "RESULT: ABORT the bootstrap variant needs NPR=0|1|default"; exit 2; }
NPRV=$NPR; [ "$NPR" = default ] && NPRV=1
# BWRITE=1 (the BOOT WRITE variant, switch_review_1113b Q5): as BOOT, plus A WRITES the orphan's file after its
# recovering mount.  A's settle skipped its purge, so its adopt window is closed and that write takes the inherited
# bit UNTRACKED (P226-UNTRACKED-HOLD-TAKEN) and leaves a tenure on it: the unmount's purge then meets it as live
# (P226-SETTLE-LIVE-SKIP), which before the B1 fix let a "completed" purge certify a clean departure over it.  A then
# departs FIRST with B mounted (the graded departure: with NPR=1 it must be unclean and B must recover it), and A
# remounts as a fresh claim, whose settle names any bit a tenant left (P226-SETTLE-FRESH-LEFTOVER).
BWRITE=${BWRITE:-0}
case "$BWRITE" in 0|1) ;; *) echo "RESULT: ABORT BWRITE must be 0 or 1"; exit 2 ;; esac
[ "$BWRITE" = 1 ] && [ "$BOOT" != 1 ] && { echo "RESULT: ABORT BWRITE=1 is a variant of the bootstrap lap (LAST=1 INJ=2 ORPHAN=1 NPR=0|1)"; exit 2; }
# BSR=0|1 (D-BOOTSTRAP-MOUNT-HAS-A-25S-SCAN-FLOOR-AND-RAN-35-41S-WHEN-SHARED-STORAGE-SLOWED): with LAST=1 INJ=2 (arm
# 1|D, no ORPHAN) A's recovering mount is a whole-cluster bootstrap.  BSR writes boot_seal_rescan_bounded and
# prledger_bulk_read on both nodes (read back, else ABORT): 1 = the seal confirms from one post-claim read against
# the entry scan's baseline and ledger walks read the region in one command, 0 = the second full survivor scan and
# per-entry ledger reads (the control).  A's mount is graded < 30 s on the fix arm; on the control it is recorded
# (the floor reproduces when it is > 25 s).  VALID: A logs P-BOOT-CLAIMED; the fix logs exactly one P-BOOT-SCAN-END
# and one P-BOOT-SEAL-RESCAN, the control two P-BOOT-SCAN-END and no rescan.  The live-member arm rides in every
# lap: B's mounts with A mounted must each end the scan on a moved record (P-BOOT-SCAN-VERDICT moved>=1, >= 2 on B)
# and B never claims the bootstrap.
# SHAPE_MS=<ms> (with BSR): tools/storage_shape.sh adds <ms> to every reply of the lane's iSCSI target on this
# host's taps (rate 10000 mbit, so latency only) for A's recovering mount alone, removed and verified right after
# it; nothing on clyde's own disks is touched.  The host's /proc/pressure/io is recorded around that mount.
BSR=${BSR:-}
SHAPE_MS=${SHAPE_MS:-0}
case "$BSR" in ''|0|1) ;; *) echo "RESULT: ABORT BSR must be 0 or 1"; exit 2 ;; esac
case "$SHAPE_MS" in ''|*[!0-9]*) echo "RESULT: ABORT SHAPE_MS must be a whole number of ms"; exit 2 ;; esac
if [ -n "$BSR" ]; then
    [ "$LAST" = 1 ] && [ "$UNCLEAN_EXPECTED" = 1 ] && [ "$BOOT" = 0 ] || { echo "RESULT: ABORT BSR needs LAST=1 INJ=2 arm 1|D without ORPHAN (A's mount is then the bootstrap)"; exit 2; }
fi
[ "$SHAPE_MS" != 0 ] && [ -z "$BSR" ] && { echo "RESULT: ABORT SHAPE_MS is a variant of the BSR lap"; exit 2; }
[ -n "${MXFS_POOL_NODES:-}" ] || { echo "RESULT: ABORT label=$LABEL no pool nodes: run it from a lap queue with '#@pool 2'"; exit 2; }
cd "$(dirname "$0")/.." || exit 2
OUT=/mxfs/evidence/$(date -u +%Y%m%dT%H%M%SZ)_settledeg_$LABEL
mkdir -p "$OUT" || exit 2
. tests/lib/rig.sh
MNT=/mnt/shared
IFS=, read -r -a NODES <<<"$MXFS_POOL_NODES"
[ "${#NODES[@]}" -ge 2 ] || { echo "RESULT: ABORT label=$LABEL needs two pool nodes ($MXFS_POOL_NODES)"; exit 2; }
A=${NODES[0]}; B=${NODES[1]}
MARK="SETTLEDEG-$LABEL-$$"
KF=/root/settledeg.$LABEL.$$.kmsg
P=/sys/module/mxfs/parameters
failed=""
echo "SETTLEDEG start $(date -u +%FT%TZ) label=$LABEL arm=$ARM inj=$INJ last=$LAST orphan=${ORPHAN:-0} A=$A B=$B out=$OUT"
for n in "$A" "$B"; do kmsg_follow_start "$n" "$MARK" "$KF"; done
measure "$B" 20 "$OUT/dev.txt" '^DEV=/dev/' "the device on $B" \
    "awk '\$2==\"$MNT\" && \$3==\"mxfs\" {print \"DEV=\" \$1}' /proc/mounts"
DEV=$(grep -a '^DEV=' "$OUT/dev.txt" | head -1); DEV=${DEV#DEV=}

timed() { # <node> <bound> <file> <what> <cmd>
    measure "$1" "$2" "$3" '^RC=[0-9]+ MS=[0-9]+$' "$4" \
        "s=\$(date +%s%N); $5; rc=\$?; echo RC=\$rc MS=\$(( (\$(date +%s%N) - s) / 1000000 ))"
}
rcms() { grep -a '^RC=' "$1" | tail -1; }

# 0  (ORPHAN=1|2) the files whose lock slots will carry the real leftovers
OINO=0; OINO2=0
OF=$MNT/csd_orphan.$LABEL
OF2=$MNT/csd_orphan2.$LABEL
OFILES=""
if [ "${ORPHAN:-0}" != 0 ]; then
    measure "$B" 30 "$OUT/orphan_file.txt" '^OINO=[0-9]+$' "the orphan's file on $B" \
        "echo x > $OF && sync && echo OINO=\$(stat -c %i $OF)"
    OINO=$(grep -a '^OINO=' "$OUT/orphan_file.txt" | tail -1); OINO=${OINO#OINO=}
    echo "  ORPHAN: $OF ino=$OINO"
    OFILES=$OF
fi
if [ "${ORPHAN:-0}" = 2 ]; then
    measure "$B" 30 "$OUT/orphan_file2.txt" '^OINO=[0-9]+$' "the second orphan's file on $B" \
        "echo x > $OF2 && sync && echo OINO=\$(stat -c %i $OF2)"
    OINO2=$(grep -a '^OINO=' "$OUT/orphan_file2.txt" | tail -1); OINO2=${OINO2#OINO=}
    echo "  ORPHAN2: $OF2 ino=$OINO2"
    OFILES="$OF $OF2"
fi
NTH=0; [ "$INJ" = 3 ] && NTH=2

# 1  B unmounts, is armed, mounts with the degraded settle
timed "$B" 70 "$OUT/umount1.txt" "the first unmount on $B" "timeout 60 umount $MNT"
echo "  $B umount1: $(rcms "$OUT/umount1.txt")"
SETSW="echo $ARM > $P/caw_settle_degraded_unclean && "
[ "$ARM" = D ] && SETSW=""
measure "$B" 20 "$OUT/arm.txt" '^ARMED ' "the parameters on $B" \
    "echo $OINO > $P/caw_inject_orphan_ino && echo $OINO2 > $P/caw_inject_orphan_ino2 && echo $NTH > /sys/module/mxfs/parameters/caw_inject_purge_fail_nth && echo $INJ > $P/caw_inject_settle_degraded && echo 0 > $P/caw_settle_defer && ${SETSW}echo ARMED inject=\$(cat $P/caw_inject_settle_degraded) orphan_ino=\$(cat $P/caw_inject_orphan_ino) orphan_ino2=\$(cat $P/caw_inject_orphan_ino2) fail_nth=\$(cat $P/caw_inject_purge_fail_nth) unclean=\$(cat $P/caw_settle_degraded_unclean) settle_defer=\$(cat $P/caw_settle_defer) srcversion=\$(cat /sys/module/mxfs/srcversion)"
echo "  $B $(grep -a '^ARMED ' "$OUT/arm.txt")"
if [ "$ARM" = D ]; then
    grep -aq '^ARMED .* unclean=1 ' "$OUT/arm.txt" || { echo "RESULT: ABORT label=$LABEL arm D: caw_settle_degraded_unclean does not read 1 with nothing written (the default is not the fix) evidence=$OUT"; exit 2; }
fi
if [ "$NPR" = default ]; then
    for n in "$A" "$B"; do
        measure "$n" 20 "$OUT/npr_$n.txt" '^NPR=[01]$' "caw_settle_nopurge_retry on $n (read only)" \
            "echo NPR=\$(cat $P/caw_settle_nopurge_retry)"
        grep -aq '^NPR=1$' "$OUT/npr_$n.txt" || { echo "RESULT: ABORT label=$LABEL caw_settle_nopurge_retry does not read 1 on $n with nothing written (the default is not the fix) evidence=$OUT"; exit 2; }
    done
    echo "  caw_settle_nopurge_retry=1 on $A and $B (the default; nothing written)"
elif [ -n "$NPR" ]; then
    for n in "$A" "$B"; do
        measure "$n" 20 "$OUT/npr_$n.txt" '^NPR=[01]$' "caw_settle_nopurge_retry on $n" \
            "echo $NPR > $P/caw_settle_nopurge_retry && echo NPR=\$(cat $P/caw_settle_nopurge_retry)"
        grep -aq "^NPR=$NPR\$" "$OUT/npr_$n.txt" || { echo "RESULT: ABORT label=$LABEL caw_settle_nopurge_retry did not read $NPR on $n evidence=$OUT"; exit 2; }
    done
    echo "  caw_settle_nopurge_retry=$NPR on $A and $B"
fi
if [ -n "$BSR" ]; then
    for n in "$A" "$B"; do
        measure "$n" 20 "$OUT/bsr_$n.txt" '^BSR=[01] BULK=[01] ' "boot_seal_rescan_bounded and prledger_bulk_read on $n" \
            "echo $BSR > $P/boot_seal_rescan_bounded && echo $BSR > $P/prledger_bulk_read && echo BSR=\$(cat $P/boot_seal_rescan_bounded) BULK=\$(cat $P/prledger_bulk_read) srcversion=\$(cat /sys/module/mxfs/srcversion)"
        grep -aq "^BSR=$BSR BULK=$BSR " "$OUT/bsr_$n.txt" || { echo "RESULT: ABORT label=$LABEL boot_seal_rescan_bounded/prledger_bulk_read did not read $BSR on $n evidence=$OUT"; exit 2; }
    done
    echo "  boot_seal_rescan_bounded=$BSR prledger_bulk_read=$BSR on $A and $B ($(grep -a '^BSR=' "$OUT/bsr_$A.txt" | sed 's/.*srcversion=//'))"
fi
timed "$B" 110 "$OUT/mount1.txt" "the degraded mount on $B" "timeout 100 mount -t mxfs $DEV $MNT"
echo "  $B mount1: $(rcms "$OUT/mount1.txt")"
grep -aq '^RC=0 ' "$OUT/mount1.txt" || { echo "RESULT: ABORT label=$LABEL $B did not mount with the injection evidence=$OUT"; exit 2; }

# 2  B departs (LAST=1: after A, as the last node mounted)
if [ "$LAST" = 1 ]; then
    timed "$A" 70 "$OUT/umount_A_first.txt" "A's unmount ahead of B's departure" "timeout 60 umount $MNT"
    echo "  $A unmount first (LAST): $(rcms "$OUT/umount_A_first.txt")"
    grep -aq '^RC=0 ' "$OUT/umount_A_first.txt" || { echo "RESULT: ABORT label=$LABEL $A did not unmount ahead of B evidence=$OUT"; exit 2; }
fi
timed "$B" 70 "$OUT/umount2.txt" "the departure of $B" "timeout 60 umount $MNT"
echo "  $B umount2 (the departure graded): $(rcms "$OUT/umount2.txt")"
grep -aq '^RC=0 ' "$OUT/umount2.txt" || failed="$failed $B's unmount after the degraded settle: $(rcms "$OUT/umount2.txt");"

# 3  A's view: recovery for B (an unclean departure) within 90 s; LAST=1 has no A mounted
t0=$(date +%s); rec=none
while [ "$LAST" != 1 ] && [ $(( $(date +%s) - t0 )) -lt 90 ]; do
    # from this lap's mark on: the follower starts by dumping the whole ring (tests/lib/rig.sh
    # kmsg_follow_start), so a whole-file count met lapq_csd1 f1's recovery line in f2, ended this wait
    # at 0 s and remounted B ahead of A's recovery (refused by P305)
    c=$(rs 15 "$A" "sed -n '/$MARK/,\$p' $KF | grep -ac 'P163-RECOVERY-COMPLETE'" | tr -dc '0-9')
    [ "${c:-0}" -ge 1 ] 2>/dev/null && { rec=$(( $(date +%s) - t0 )); break; }
    [ "$UNCLEAN_EXPECTED" = 0 ] && [ $(( $(date +%s) - t0 )) -ge 20 ] && break
    sleep 2
done
echo "  $A recovery of $B: ${rec}"

# 3b LAST=1 with an unclean departure: nobody is mounted to recover B.  B's
#    same-boot remount must be refused; A's mount then recovers B's slot.
refused=none; reclast=none
if [ "$LAST" = 1 ] && [ "$UNCLEAN_EXPECTED" = 1 ]; then
    timed "$B" 110 "$OUT/mount_refused.txt" "B's same-boot remount with nobody to recover it" "timeout 100 mount -t mxfs $DEV $MNT"
    refused=$(rcms "$OUT/mount_refused.txt")
    echo "  $B remount with no peer (must be refused): $refused"
    case "$refused" in RC=0\ *) failed="$failed $B remounted over its own unrecovered unclean departure;" ;; esac
    if [ "$SHAPE_MS" != 0 ]; then
        timeout 120 tools/storage_shape.sh apply "$SHAPE_MS" 10000 > "$OUT/shape_apply.txt" 2>&1 ||
            { cat "$OUT/shape_apply.txt"; timeout 60 tools/storage_shape.sh remove > "$OUT/shape_remove.txt" 2>&1
              echo "RESULT: ABORT label=$LABEL tools/storage_shape.sh apply $SHAPE_MS failed evidence=$OUT"; exit 2; }
        trap 'timeout 60 tools/storage_shape.sh remove >> "$OUT/shape_remove.txt" 2>&1' EXIT
        grep -a '^STORAGE_SHAPE' "$OUT/shape_apply.txt" | sed 's/^/  /'
    fi
    psi0=$(tr '\n' ' ' < /proc/pressure/io)
    timed "$A" 110 "$OUT/mount_A_recover.txt" "A's mount that must recover B" "timeout 100 mount -t mxfs $DEV $MNT"
    psi1=$(tr '\n' ' ' < /proc/pressure/io)
    if [ "$SHAPE_MS" != 0 ]; then
        timeout 60 tools/storage_shape.sh remove > "$OUT/shape_remove.txt" 2>&1 || failed="$failed the storage shape was not removed and verified (shape_remove.txt);"
        trap - EXIT
        grep -a '^STORAGE_SHAPE' "$OUT/shape_remove.txt" | sed 's/^/  /'
    fi
    am=$(rcms "$OUT/mount_A_recover.txt"); amms=${am##*MS=}
    echo "  $A mount (recovers $B): $am"
    [ -n "$BSR" ] && echo "  host /proc/pressure/io around A's mount: before [$psi0] after [$psi1]"
    if [ "$BSR" = 0 ]; then
        case "$am" in RC=0\ *) echo "  CONTROL (bootstrap scan): A's mount ${amms} ms (the floor reproduces when > 25000)" ;; *) failed="$failed $A's mount: $am;" ;; esac
    else
        case "$am" in RC=0\ *) [ "$amms" -lt 30000 ] || failed="$failed $A's mount took ${amms} ms;" ;; *) failed="$failed $A's mount: $am;" ;; esac
    fi
    t0=$(date +%s)
    while [ $(( $(date +%s) - t0 )) -lt 90 ]; do
        # with no live member, A's mount recovers B through the whole-cluster bootstrap (adopts B's slot, replays
        # its slice as A's own log): P-BOOT-RECOVERY-COMPLETE, not P163 (lapq_csd4b, A kmsg 971.17)
        c=$(rs 15 "$A" "sed -n '/$MARK/,\$p' $KF | grep -ac 'P163-RECOVERY-COMPLETE\|P-BOOT-RECOVERY-COMPLETE'" | tr -dc '0-9')
        [ "${c:-0}" -ge 1 ] 2>/dev/null && { reclast=$(( $(date +%s) - t0 )); break; }
        sleep 2
    done
    echo "  $A recovery of $B after its mount: ${reclast}"
    [ "$reclast" != none ] || failed="$failed $A never recovered $B after mounting;"
fi

# 3c (BWRITE=1) A writes the orphan's file, after its recovering mount completed (boot_finished), through the
#    closed adopt window: the untracked take under test.  Bounded: the bit is A's own, so no peer can make it wait.
if [ "$BWRITE" = 1 ]; then
    timed "$A" 40 "$OUT/a_write.txt" "A's write of the orphan's file" "timeout 30 sh -c 'echo w >> $OF && sync'"
    aw=$(rcms "$OUT/a_write.txt"); awms=${aw##*MS=}
    echo "  $A write of the orphan's file (BWRITE): $aw"
    case "$aw" in RC=0\ *) [ "$awms" -lt 30000 ] || failed="$failed $A's write of the orphan's file took ${awms} ms;" ;; *) failed="$failed $A's write of the orphan's file: $aw;" ;; esac
fi

# 4  B mounts again (the SUCCESSOR of its own slot index); with ORPHAN its own
#    settle fails too (the same in both arms), so only the departure's verdict
#    decides whether the leftover is still there when the successor runs
if [ "${ORPHAN:-0}" != 0 ] && [ "$BOOT" = 0 ]; then
    measure "$B" 20 "$OUT/arm2.txt" '^ARMED ' "the successor's parameters on $B" \
        "echo 1 > $P/caw_inject_settle_degraded && echo 0 > $P/caw_settle_defer && echo ARMED inject=\$(cat $P/caw_inject_settle_degraded) orphan_ino=\$(cat $P/caw_inject_orphan_ino) settle_defer=\$(cat $P/caw_settle_defer)"
fi
timed "$B" 110 "$OUT/mount2.txt" "the remount on $B" "timeout 100 mount -t mxfs $DEV $MNT"
echo "  $B mount2: $(rcms "$OUT/mount2.txt")"
m2=$(rcms "$OUT/mount2.txt"); m2ms=${m2##*MS=}
case "$m2" in RC=0\ *) [ "$m2ms" -lt 30000 ] || failed="$failed $B's remount took ${m2ms} ms;" ;; *) failed="$failed $B's remount: $m2;" ;; esac
if [ "$LAST" = 1 ] && [ "$UNCLEAN_EXPECTED" = 0 ]; then
    timed "$A" 110 "$OUT/mount_A_again.txt" "A's mount after B's lone remount" "timeout 100 mount -t mxfs $DEV $MNT"
    echo "  $A mount again (LAST): $(rcms "$OUT/mount_A_again.txt")"
    grep -aq '^RC=0 ' "$OUT/mount_A_again.txt" || failed="$failed $A's mount after B's lone remount: $(rcms "$OUT/mount_A_again.txt");"
fi
k=0
[ "$BOOT" = 1 ] && OFILES=""
for f in $OFILES; do
    k=$((k+1))
    # the successor writes the orphan's file (an EX acquire of that inode),
    # then the peer does (bounded: an orphan bit can make it wait)
    timed "$B" 40 "$OUT/succ_write$k.txt" "the successor's write $k on $B" "timeout 30 sh -c 'echo y >> $f && sync'"
    echo "  successor $B write $k: $(rcms "$OUT/succ_write$k.txt")"
    timed "$A" 50 "$OUT/peer_write$k.txt" "the peer's write $k on $A" "timeout 40 sh -c 'echo z >> $f && sync'"
    echo "  peer $A write $k: $(rcms "$OUT/peer_write$k.txt")"
    for w in succ peer; do
        pw=$(rcms "$OUT/${w}_write$k.txt"); pwms=${pw##*MS=}
        case "$pw" in RC=0\ *) [ "$pwms" -lt 30000 ] || failed="$failed the $w write $k took ${pwms} ms;" ;; *) failed="$failed the $w write $k: $pw;" ;; esac
    done
done
# 4b (BWRITE=1) A's departure, graded, with B mounted to recover it; then A's fresh remount
brecA=none
if [ "$BWRITE" = 1 ]; then
    AMARK="SETTLEDEG-ADEPART-$LABEL-$$"
    rs 10 "$B" "echo $AMARK > /dev/kmsg" > /dev/null
    timed "$A" 70 "$OUT/umount_A_graded.txt" "A's departure (graded)" "timeout 60 umount $MNT"
    echo "  $A departure (BWRITE, graded): $(rcms "$OUT/umount_A_graded.txt")"
    grep -aq '^RC=0 ' "$OUT/umount_A_graded.txt" || failed="$failed $A's graded unmount: $(rcms "$OUT/umount_A_graded.txt");"
    # an unclean departure is recovered by B (a live peer: P163); a clean one needs none.  Wait for it only
    # when A says it departed unclean, so the remount below does not meet its own unrecovered record
    t0=$(date +%s)
    while [ $(( $(date +%s) - t0 )) -lt 90 ]; do
        u=$(rs 15 "$A" "sed -n '/$MARK/,\$p' $KF | grep -ac 'P-DEPART-UNCLEAN-SETTLE-NOPURGE'" | tr -dc '0-9')
        [ "${u:-0}" -ge 1 ] 2>/dev/null || break
        c=$(rs 15 "$B" "sed -n '/$AMARK/,\$p' $KF | grep -ac 'P163-RECOVERY-COMPLETE'" | tr -dc '0-9')
        [ "${c:-0}" -ge 1 ] 2>/dev/null && { brecA=$(( $(date +%s) - t0 )); break; }
        sleep 2
    done
    echo "  $B recovery of $A after A's departure: ${brecA}"
    timed "$A" 110 "$OUT/mount_A_fresh.txt" "A's remount after its departure" "timeout 100 mount -t mxfs $DEV $MNT"
    af=$(rcms "$OUT/mount_A_fresh.txt"); afms=${af##*MS=}
    echo "  $A remount (fresh claim, BWRITE): $af"
    case "$af" in RC=0\ *) [ "$afms" -lt 30000 ] || failed="$failed $A's remount took ${afms} ms;" ;; *) failed="$failed $A's remount: $af;" ;; esac
fi
for n in "$B" "$A"; do
    timed "$n" 70 "$OUT/umount_end_$n.txt" "the final unmount on $n" "grep -q ' $MNT mxfs ' /proc/mounts && timeout 60 umount $MNT; true"
done
measure "$A" 70 "$OUT/chk.txt" '^CHK_RC=[0-9]+$' "chk_mxfs on $A" "timeout 60 /src/mxfs/tools/chk_mxfs -v $DEV 2>&1; echo CHK_RC=\$?"
echo "  chk: $(grep -a '^CHK_RC=\|^chk_mxfs: ' "$OUT/chk.txt" | tr '\n' ' ')"
grep -aq '^chk_mxfs: filesystem clean$' "$OUT/chk.txt" && grep -aq '^CHK_RC=0$' "$OUT/chk.txt" || failed="$failed chk_mxfs not clean;"

for n in "$A" "$B"; do
    window_into "$OUT/kmsg_$n.txt" "$n" 30 "$MARK" "$KF"
    rs 20 "$n" "kill \$(cat $KF.pid) 2>/dev/null; rm -f $KF $KF.pid" > /dev/null
done
if [ "$INJ" = 3 ]; then
    count_file_into inj "$OUT/kmsg_$B.txt" 'P226-INJECT-SETTLE-REAL'
else
    count_file_into inj "$OUT/kmsg_$B.txt" 'P226-INJECT-SETTLE-DEGRADED'
fi
count_file_into pwf "$OUT/kmsg_$B.txt" 'P226-INJECT-PURGE-WFAIL'
count_file_into partial "$OUT/kmsg_$B.txt" 'P231-PURGE-INCOMPLETE .* purged=1 unread=0 wfail=1 '
count_file_into p305 "$OUT/kmsg_$B.txt" 'P305-PR-SAME-BOOT-DIRTY-PREDECESSOR'
count_file_into deg "$OUT/kmsg_$B.txt" 'P226-SETTLE-DEGRADED'
count_file_into unc "$OUT/kmsg_$B.txt" 'P-DEPART-UNCLEAN-SETTLE-DEGRADED'
count_file_into gb "$OUT/kmsg_$B.txt" 'P-GOODBYE-SENT\|GOODBYE.*clean departure'
count_file_into reca "$OUT/kmsg_$A.txt" 'P163-RECOVERY-COMPLETE\|P-BOOT-RECOVERY-COMPLETE'
count_file_into anp "$OUT/kmsg_$A.txt" 'P226-SETTLE-PASS1-NOPURGE'
count_file_into arok "$OUT/kmsg_$A.txt" 'P-DEPART-SETTLE-RETRY-OK .* why=nopurge'
count_file_into arfail "$OUT/kmsg_$A.txt" 'P-DEPART-SETTLE-RETRY-FAILED .* why=nopurge'
count_file_into aunc "$OUT/kmsg_$A.txt" 'P-DEPART-UNCLEAN-SETTLE-NOPURGE'
if [ "$OINO" != 0 ]; then
    count_file_into aorp "$OUT/kmsg_$A.txt" "P141-DEAD-EXCLR .* ino=$OINO "
else
    aorp=0
fi
apurged=$(grep -a 'P-DEPART-SETTLE-RETRY-OK .* why=nopurge' "$OUT/kmsg_$A.txt" | tail -1 | sed -n 's/.* purged=\([0-9-]*\).*/\1/p')
count_file_into cdep "$OUT/kmsg_$A.txt" 'P163-CLEAN-DEPART'
count_file_into fault "$OUT/kmsg_$A.txt" 'BUG:\|Oops\|hutting down filesystem\|MX-DOUBLEGRANT'
count_file_into bfault "$OUT/kmsg_$B.txt" 'BUG:\|Oops\|hutting down filesystem\|MX-DOUBLEGRANT'
if [ "$BWRITE" = 1 ]; then
    count_file_into ataken "$OUT/kmsg_$A.txt" "P226-UNTRACKED-HOLD-TAKEN type=[0-9]* ino=$OINO "
    count_file_into alive "$OUT/kmsg_$A.txt" "P226-SETTLE-LIVE-SKIP .* ino=$OINO "
    count_file_into aunpr "$OUT/kmsg_$A.txt" 'P226-PURGE-LIVE-UNPROVEN'
    count_file_into ap248 "$OUT/kmsg_$A.txt" "P248-LREQ-LEAK-ENT type=. id=$OINO "
    count_file_into afresh "$OUT/kmsg_$A.txt" 'P226-SETTLE-FRESH-LEFTOVER'
    afreshp=$(grep -a 'P226-SETTLE-FRESH-LEFTOVER' "$OUT/kmsg_$A.txt" | sed -n 's/.* purged=\([0-9]*\).*/\1/p' | sort -n | tail -1)
    count_file_into brec "$OUT/kmsg_$B.txt" 'P163-RECOVERY-COMPLETE'
fi
count_file_into orph "$OUT/kmsg_$B.txt" 'P226-INJECT-ORPHAN .* rc=0 '
count_file_into taken "$OUT/kmsg_$B.txt" 'P226-UNTRACKED-HOLD-TAKEN'
count_file_into adopted "$OUT/kmsg_$B.txt" 'P225-ADOPT-RETAINED'
count_file_into rok "$OUT/kmsg_$B.txt" 'P-DEPART-SETTLE-RETRY-OK'
count_file_into rfail "$OUT/kmsg_$B.txt" 'P-DEPART-SETTLE-RETRY-FAILED'
# the graded departure's retry is the FIRST one in B's window (an ORPHAN successor retries again)
rpurged=$(grep -a 'P-DEPART-SETTLE-RETRY-OK' "$OUT/kmsg_$B.txt" | head -1 | sed -n 's/.* purged=\([0-9-]*\).*/\1/p')
echo "SETTLEDEG counts arm=$ARM inj=$INJ last=$LAST orphan=${ORPHAN:-0} inject=$inj degraded=$deg unclean_line=$unc goodbye_lines=$gb retry_ok=$rok retry_failed=$rfail first_retry_purged=${rpurged:-none} A_recovery_complete=$reca A_clean_depart=$cdep A_fault=$fault orphan_planted=$orph untracked_taken=$taken adopt_retained=$adopted purge_wfail_injected=$pwf partial_purge=$partial same_boot_refusal=$p305 refused_mount=[$refused] recovery_after_A_mount=$reclast"
if [ "$INJ" = 3 ]; then
    # VALID: the settle's purge really ran and ended partial through its own error path
    [ "$pwf" -ge 1 ] && [ "$partial" -ge 1 ] || { echo "RESULT: ABORT label=$LABEL the settle's purge did not end partial (P226-INJECT-PURGE-WFAIL=$pwf, P231-PURGE-INCOMPLETE purged=1 wfail=1: $partial) evidence=$OUT"; exit 2; }
fi
echo "SETTLEDEG A-side npr=${NPR:-unset} boot=$BOOT A_settle_nopurge=$anp A_retry_ok_nopurge=$arok A_retry_purged=${apurged:-none} A_retry_failed_nopurge=$arfail A_unclean_nopurge=$aunc A_orphan_cleared=$aorp"
if [ "$LAST" = 1 ] && [ "$UNCLEAN_EXPECTED" = 1 ]; then
    [ "$p305" -ge 1 ] || failed="$failed no P305-PR-SAME-BOOT-DIRTY-PREDECESSOR on $B's refused remount;"
fi
if [ "$BOOT" = 1 ]; then
    # VALID: A's recovering mount took the path under test
    [ "$anp" -ge 1 ] || { echo "RESULT: ABORT label=$LABEL A's settle did not skip its purge (no P226-SETTLE-PASS1-NOPURGE): the bootstrap path was not taken evidence=$OUT"; exit 2; }
    if [ "$BWRITE" = 1 ]; then
        echo "SETTLEDEG bwrite npr=$NPR A_untracked_taken_oino=$ataken A_live_skip_oino=$alive A_purge_live_unproven=$aunpr A_p248_oino=$ap248 A_retry_ok_nopurge=$arok A_retry_failed_nopurge=$arfail A_unclean_nopurge=$aunc B_recovered_A=$brec(${brecA}s) A_fresh_leftover_lines=$afresh A_fresh_leftover_purged=${afreshp:-0} B_fault=$bfault"
        # VALID: A's write took the inherited bit untracked through the closed window (the B1 path)
        [ "$ataken" -ge 1 ] || { echo "RESULT: ABORT label=$LABEL A's write did not take the orphan's bit untracked (no P226-UNTRACKED-HOLD-TAKEN for ino $OINO on $A): the path under test was not exercised evidence=$OUT"; exit 2; }
        if [ "$NPRV" = 1 ]; then
            # FALSIFIED (switch_review_1113b Q5): a completed retry certifying a clean departure over a live-skipped
            # or leaked inherited bit, or a fresh claim that still finds it
            if [ "$arok" -ge 1 ] && [ "$aunc" = 0 ] && { [ "$alive" -ge 1 ] || [ "$ap248" -ge 1 ]; }; then
                failed="$failed $A logged P-DEPART-SETTLE-RETRY-OK why=nopurge and departed clean over a live-skipped inherited bit (LIVE-SKIP=$alive P248=$ap248);"
            fi
            [ "${afreshp:-0}" = 0 ] || failed="$failed $A's fresh remount found ${afreshp} leftover bit(s) (P226-SETTLE-FRESH-LEFTOVER);"
            [ "$alive" -ge 1 ] || failed="$failed no P226-SETTLE-LIVE-SKIP for the orphan's inode on $A's departure purge;"
            [ "$aunpr" -ge 1 ] || failed="$failed no P226-PURGE-LIVE-UNPROVEN on $A;"
            [ "$arfail" -ge 1 ] || failed="$failed no P-DEPART-SETTLE-RETRY-FAILED why=nopurge on $A;"
            [ "$aunc" -ge 1 ] || failed="$failed no P-DEPART-UNCLEAN-SETTLE-NOPURGE on $A;"
            [ "$brec" -ge 1 ] || failed="$failed $B never recovered $A's unclean departure;"
        else
            echo "  CONTROL (boot write): $A's departure over the untracked inherited bit: retry_ok=$arok unclean=$aunc; fresh claim found ${afreshp:-0} leftover bit(s) (>= 1 = the bit outlived A's clean departure)"
        fi
    elif [ "$NPRV" = 1 ]; then
        [ "$arok" -ge 1 ] || failed="$failed no P-DEPART-SETTLE-RETRY-OK why=nopurge on $A;"
        [ "${apurged:-0}" -ge 1 ] 2>/dev/null || failed="$failed $A's departure purge cleared ${apurged:-none} bits, not the inherited orphan;"
        [ "$aorp" -ge 1 ] || failed="$failed no P141-DEAD-EXCLR for the orphan's inode $OINO on $A;"
        [ "$aunc" = 0 ] || failed="$failed $A departed unclean although its purge completed;"
    else
        echo "  CONTROL (bootstrap): $A's departure after a settle that skipped its purge: retry_ok=$arok orphan_cleared_on_A=$aorp (0 = the inherited orphan survived A's clean departure)"
    fi
fi
if [ -n "$BSR" ]; then
    count_file_into aclaimed "$OUT/kmsg_$A.txt" 'P-BOOT-CLAIMED '
    count_file_into ascanend "$OUT/kmsg_$A.txt" 'P-BOOT-SCAN-END '
    count_file_into arescan "$OUT/kmsg_$A.txt" 'P-BOOT-SEAL-RESCAN '
    count_file_into arefuse "$OUT/kmsg_$A.txt" 'P-BOOT-RESCAN-CHANGED\|P-BOOT-RESCAN-MOVED\|P-BOOT-RESCAN-TERM-MOVED\|P-BOOT-RESCAN-GAP-SHORT\|P-BOOT-ABORTED-BEFORE-SEAL'
    count_file_into blive "$OUT/kmsg_$B.txt" 'P-BOOT-SCAN-VERDICT .* moved=[1-9]'
    count_file_into bclaim "$OUT/kmsg_$B.txt" 'P-BOOT-CLAIM '
    rline=$(grep -a 'P-BOOT-SEAL-RESCAN ' "$OUT/kmsg_$A.txt" | tail -1 | sed -n 's/.*\(gap_ms=[0-9]* window_ms=[0-9]* moved=[0-9]* unread=[0-9]* victims=[0-9]*\).* ms=\([0-9]*\) rc=\([-0-9]*\).*/\1 ms=\2 rc=\3/p')
    scans=$(grep -a 'P-BOOT-SCAN-END ' "$OUT/kmsg_$A.txt" | sed -n 's/.*elapsed_ms=\([0-9]*\).*/\1/p' | tr '\n' ',')
    walks=$(grep -a 'P-PRKEY-LEDGER-WALK ' "$OUT/kmsg_$A.txt" | sed -n 's/.*who=\([a-z-]*\) bulk=\([01]\).* entry_reads=\([0-9]*\) ms=\([0-9]*\).*/\1:bulk=\2,reads=\3,ms=\4/p' | tr '\n' ' ')
    echo "SETTLEDEG bootscan bsr=$BSR shape_ms=$SHAPE_MS A_mount_ms=${amms:-none} A_claimed=$aclaimed A_scan_end=$ascanend scan_elapsed_ms=[${scans}] A_seal_rescan=$arescan rescan=[${rline}] A_rescan_refusals=$arefuse B_live_verdicts=$blive B_claims=$bclaim A_ledger_walks=[${walks}]"
    # VALID: A's recovering mount was the bootstrap, and the arm under test is the one that ran
    [ "$aclaimed" -ge 1 ] || { echo "RESULT: ABORT label=$LABEL A's mount did not claim the bootstrap (no P-BOOT-CLAIMED): the path under test was not taken evidence=$OUT"; exit 2; }
    if [ "$BSR" = 1 ]; then
        [ "$arescan" = 1 ] && [ "$ascanend" = 1 ] || { echo "RESULT: ABORT label=$LABEL fix arm: P-BOOT-SEAL-RESCAN=$arescan P-BOOT-SCAN-END=$ascanend on A (want 1 and 1): the bounded seal did not run evidence=$OUT"; exit 2; }
        [ "$arefuse" = 0 ] || failed="$failed $arefuse rescan refusal/fallback line(s) on A over a frozen outage;"
    else
        [ "$arescan" = 0 ] && [ "$ascanend" = 2 ] || { echo "RESULT: ABORT label=$LABEL control arm: P-BOOT-SEAL-RESCAN=$arescan P-BOOT-SCAN-END=$ascanend on A (want 0 and 2): this is not the old scan evidence=$OUT"; exit 2; }
    fi
    [ "$blive" -ge 2 ] || failed="$failed survivor detection: only $blive of B's mounts with A live ended the scan on a moved record;"
    [ "$bclaim" = 0 ] || failed="$failed $B claimed the bootstrap ($bclaim P-BOOT-CLAIM) with A live;"
fi
if [ "${ORPHAN:-0}" != 0 ]; then
    [ "$orph" -ge "$ORPHAN" ] || { echo "RESULT: ABORT label=$LABEL the orphan bits were not planted ($orph of $ORPHAN P226-INJECT-ORPHAN rc=0) evidence=$OUT"; exit 2; }
    if [ "$ARMV" = 1 ]; then
        [ "$taken" = 0 ] || failed="$failed the successor took the inherited bit untracked ($taken P226-UNTRACKED-HOLD-TAKEN) although the fix was on;"
    else
        echo "  CONTROL: the successor took the inherited bit untracked: $taken line(s) (adopted by CAS instead: $adopted)"
    fi
fi
[ "$inj" -ge 1 ] && [ "$deg" -ge 1 ] || { echo "RESULT: ABORT label=$LABEL the injection did not reach the settle (inject=$inj degraded=$deg) evidence=$OUT"; exit 2; }
[ "$fault" = 0 ] || failed="$failed fault line on $A;"
[ "$bfault" = 0 ] || failed="$failed fault line on $B;"
if [ "$UNCLEAN_EXPECTED" = 1 ]; then
    [ "$rfail" -ge 1 ] || failed="$failed no P-DEPART-SETTLE-RETRY-FAILED on $B;"
    [ "$unc" -ge 1 ] || failed="$failed no P-DEPART-UNCLEAN-SETTLE-DEGRADED on $B;"
    [ "$reca" -ge 1 ] || failed="$failed $A never completed a recovery of $B;"
elif [ "$ARMV" = 1 ]; then
    # the retry completed: the index purged before the census, the departure clean
    [ "$rok" -ge 1 ] || failed="$failed no P-DEPART-SETTLE-RETRY-OK on $B;"
    [ "$unc" = 0 ] || failed="$failed $unc P-DEPART-UNCLEAN-SETTLE-DEGRADED on $B although the retry ran;"
    [ "$rfail" = 0 ] || failed="$failed $rfail P-DEPART-SETTLE-RETRY-FAILED on $B;"
    [ "$reca" = 0 ] || failed="$failed $A recovered $B after a departure the retry made clean;"
    if [ "${ORPHAN:-0}" != 0 ]; then
        [ "${rpurged:-0}" -ge 1 ] 2>/dev/null || failed="$failed the retry purged ${rpurged:-none} bits, not the planted orphan;"
    fi
else
    echo "  CONTROL: the departure after a degraded settle: unclean_line=$unc A_clean_depart=$cdep A_recovery=$reca (the record's defect is a clean certificate here)"
fi
if [ -n "$failed" ]; then echo "RESULT: FAIL label=$LABEL arm=$ARM:$failed evidence=$OUT"; exit 1; fi
echo "RESULT: PASS label=$LABEL arm=$ARM evidence=$OUT"
exit 0
