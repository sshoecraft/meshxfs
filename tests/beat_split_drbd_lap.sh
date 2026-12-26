#!/bin/bash
# beat_split_drbd_lap.sh <arm 0|1> <label> — the beat split on DRBD: clean
# departure, crash-cut retirement, death and recovery takeover, one arm per lap.
#
# D-BEAT-WAITS-ON-CTX-LOCK-ACROSS-DEAD-PATH-LIVE-NODE-SHUTS-DOWN (CHANGELOG 0.90.138
# 'BEAT-SPLIT-3', part 4).  lapq_bwc2 runs no DRBD configuration, where the lease is
# 60 s, nothing at the target refuses a closed node's write, and the retiring slot of
# a clean release is settled EMPTY by the DRBD clean-release arm from the monitor.
# This lap runs scripts/drbd_rig.sh's own tests on its pair (MXFS_GROUP, default g2;
# `scripts/drbd_rig.sh up` must have run) with dl_hb_beat_thread=<arm> on every module
# load (DRBD_ARM_MODARGS, which drbd_rig.sh exports to tests/setup/prep_node.sh as
# MXFS_ARM_MODARGS):
#   mxfs + remount-test          clean unmount/remount, a crash-cut retirement, a
#                                whole-cluster restart
#   mxfs + peersettle            the second node departs with its self-retire refused
#                                (dbg_cas_nocaw_ops=32) and stays down until the first
#                                node's MONITOR settles its slot EMPTY
#                                (P304-RETIRE-COMPLETED-BY-PEER, split=<arm>), then
#                                returns; remount-test's own crash-cut remounts at once,
#                                so its admission settle always wins (lapq_bwc3d)
#   mxfs + death-test           a node destroyed with MXFS mounted: fenced, certified,
#                                replayed, rejoined
#   mxfs + takeover-test self    a pair outage whose recovery owner fails, taken over
# After each `mxfs` the lap checks both nodes loaded the arm; after each test it keeps
# both nodes' kernel logs (the next `mxfs` clears them).
# GRADED: a drbd_rig test's own nonzero exit is a FAIL (its verdict, its evidence);
#   faults (BUG:/Oops/general protection/blocked for more than) on either node: FAIL;
#   arm 1: P-HB-MONPASS-OVER renewed_past_bound=1 is a FAIL;
#   LOST-CAW signals (P236-RELEASE-RACE, P99-GUARD-LOST, P99-UNGUARD-RACED,
#   P130-CLAIM-RACE, P305-RETIRE-OWN-CAS-LOST, P304-RETIRE-EXPIRE-WRITEFAIL,
#   P304-RETIRE-COMPLETE-WRITEFAIL, P236-RELINQ-FAIL, P236-HB-CAS-RESYNC,
#   P236-RESTAMP-REFUSED, P303-RESTAMP-REFUSED): in arm 1 INTEGRITY CANDIDATES
#   (RESULT: EXAMINE, exit 1), in arm 0 counted;
#   counted per test: P290-AUTH-CLOSED, P290-AUTH-SUSPENDED, P-HB-MON-STUCK,
#   P-HB-RETIRE-AUTH-STOP, P304-RETIRE-COMPLETED-BY-PEER, P-DL-NOLOCK-READ-LONG.
# Never run beside a board on the same rig group (drbd_rig.sh's own rule).
#
# Bound (derived, twice each step's measured wall in drbd_release_verify_0.90.13x:
# mxfs 24 s, remount-test 80 s, death-test 64 s, takeover-test self 201 s):
# 3 x mxfs 60 + remount 170 + death 140 + takeover 420 + param checks 3 x 2 x 20 +
# per test and node the boot id and follower start 2 x 20, the boot id and arm
# after 20 and the follower's stop 20 (3 x 2 x 80) + log captures 3 x 2 x 30 =
# 1690 s.  (1210 before the followers, switch_review_1113p.)  peersettle adds mxfs 60 +
# param checks 2 x 20 + boot id/follower 2 x 20 + where 20 + departure 50 + monitor wait
# 40 + return 120 + boot id/arm after and follower stop 2 x 40 + log captures 2 x 30 =
# 510 s: 2200 s.
# Exit: 0 PASS, 1 FAIL or EXAMINE, 2 ABORT.
set -u
ARM=${1:?arm 0|1}
LABEL=${2:?label}
case "$ARM" in 0|1) ;; *) echo "RESULT: ABORT arm must be 0 or 1"; exit 2 ;; esac
cd "$(dirname "$0")/.." || exit 2
OUT=/mxfs/evidence/$(date -u +%Y%m%dT%H%M%SZ)_bsdrbd_$LABEL
mkdir -p "$OUT" || exit 2
. tests/lib/rig.sh
read -r -a PAIR <<<"$(tools/mxfs_lab.sh group "${MXFS_GROUP:-g2}")"
[ "${#PAIR[@]}" = 2 ] || { echo "RESULT: ABORT label=$LABEL group ${MXFS_GROUP:-g2} is not a pair"; exit 2; }
P=/sys/module/mxfs/parameters
export DRBD_ARM_MODARGS="dl_hb_beat_thread=$ARM"
SV=$(modinfo -F srcversion "${MXFS_KO:-./mxfs.ko}")
s0=$(date +%s); el() { echo $(( $(date +%s) - s0 )); }
echo "BSDRBD start $(date -u +%FT%TZ) label=$LABEL arm=$ARM pair=${PAIR[*]} sv=$SV out=$OUT"
failed=""
# A lost complete-self or restamp compare-and-write of this node's own record
# prints only rc=-11 (-EAGAIN) on its result line (dlm/disklock.c
# P304-RETIRE-COMPLETED-SELF, P303-RETIRE-PENDING-RESTAMPED); remount-test's
# deliberate -95 refusal is not a lost write.  P236-RESTAMP-REFUSED is printed
# nowhere (switch_review_1113p).
LOST='P236-RELEASE-RACE\|P99-GUARD-LOST\|P99-UNGUARD-RACED\|P130-CLAIM-RACE\|P305-RETIRE-OWN-CAS-LOST\|P304-RETIRE-EXPIRE-WRITEFAIL\|P304-RETIRE-COMPLETE-WRITEFAIL\|P236-RELINQ-FAIL\|P236-HB-CAS-RESYNC\|P303-RESTAMP-REFUSED\|P304-RETIRE-COMPLETED-SELF slot=[0-9-]* node=[0-9]* rc=-11 \|P303-RETIRE-PENDING-RESTAMPED .* rc=-11 '
lost_total=0; cps_total=0; partial=""
step() { # <name> <bound> <drbd_rig args...>: the step's exit code, its output kept
    local name=$1 b=$2 rc; shift 2
    timeout "$b" scripts/drbd_rig.sh "$@" > "$OUT/$name.out" 2>&1 < /dev/null; rc=$?
    echo "  STEP $name rc=$rc ($(tail -1 "$OUT/$name.out" | cut -c1-160))"
    return $rc
}
check_arm() { # <test>: both nodes loaded the tree's build with the arm
    local n a
    for n in "${PAIR[@]}"; do
        measure "$n" 20 "$OUT/arm_$1_$n.txt" '^ARM ' "the module on $n before $1" \
            "echo ARM sv=\$(cat /sys/module/mxfs/srcversion) beat_thread=\$(cat $P/dl_hb_beat_thread)"
        a=$(grep -a '^ARM ' "$OUT/arm_$1_$n.txt" | tail -1)
        [[ "$a" == *"sv=$SV beat_thread=$ARM"* ]] || { echo "RESULT: ABORT label=$LABEL stage=arm-$1 ($n: $a) evidence=$OUT"; exit 2; }
    done
}
boot_into() { # <var> <node> <file>: the node's current boot id
    measure "$2" 20 "$3" '^BOOT=[0-9a-f-]+$' "the boot id on $2" "echo BOOT=\$(cat /proc/sys/kernel/random/boot_id)"
    printf -v "$1" '%s' "$(sed -n 's/^BOOT=//p' "$3" | tail -1)"
}
follow_start() { # <test>: per node, the boot id and a kernel-log follower from this test's mark
    local n b
    TMARK="BSDRBD-$LABEL-$1-$$"; KFT=/root/bsdrbd.$LABEL.$1.$$.kmsg
    for n in "${PAIR[@]}"; do
        boot_into b "$n" "$OUT/boot0_$1_$n.txt"; BOOT0[$n]=$b
        kmsg_follow_start "$n" "$TMARK" "$KFT"
    done
}
declare -A BOOT0
# The windows are the follow files (tests/lib/rig.sh kmsg_follow_start), not
# 'dmesg': drbd_rig.sh's tests clear the ring (dmesg -C) on the survivor and the
# 1 MiB ring wraps under dyndbg=+p, so a whole-ring read after a test can lack
# the lines it is graded on and count them as zero (switch_review_1113p).  A node
# that rebooted inside the test (its boot id changed: the destroyed victim) has
# no complete window: what its follow file kept before the destroy and its new
# boot's ring are read and counted, and the node is reported PARTIAL, so its
# zeros are never taken for a clean window.
grade_logs() { # <test>: keep and count both nodes' kernel logs
    local n K f o l c su st ra cp cs nl b a
    for n in "${PAIR[@]}"; do
        K="$OUT/kmsg_$1_$n.txt"
        # the boot id and the arm after the test, in one read (the arm on a node
        # that is still or again loaded; empty when the module is not loaded)
        measure "$n" 20 "$OUT/after_$1_$n.txt" '^ARM_AFTER ' "the boot id and module on $n after $1" \
            "echo BOOT=\$(cat /proc/sys/kernel/random/boot_id); echo ARM_AFTER beat_thread=\$(cat $P/dl_hb_beat_thread 2>/dev/null)"
        b=$(sed -n 's/^BOOT=//p' "$OUT/after_$1_$n.txt" | tail -1)
        a=$(sed -n 's/^ARM_AFTER beat_thread=//p' "$OUT/after_$1_$n.txt" | tail -1)
        [ -z "$a" ] || [ "$a" = "$ARM" ] || failed="$failed $1: $n runs beat_thread=$a after the test, not the arm $ARM;"
        if [ -n "$b" ] && [ "$b" = "${BOOT0[$n]}" ]; then
            window_into "$K" "$n" 30 "$TMARK" "$KFT"
            rs 20 "$n" "kill \$(cat $KFT.pid) 2>/dev/null; rm -f $KFT $KFT.pid" > /dev/null
        else
            measure "$n" 30 "$K" '^DMESG_END$' "the kernel log on $n after $1 (rebooted)" \
                "sed -n \"/$TMARK/,\\\$p\" $KFT 2>/dev/null; echo OLD_BOOT_END; dmesg; echo DMESG_END"
            if grep -qaF -- "$TMARK" "$K"; then a=kept; else a=lost; fi
            partial="$partial $1:$n(rebooted,old_window=$a)"
            echo "    $1 $n: REBOOTED inside the test; window PARTIAL (old boot's follow file $a, new boot's ring)"
        fi
        count_file_into f "$K" 'BUG:\|Oops\|general protection\|blocked for more than'
        count_file_into o "$K" 'P-HB-MONPASS-OVER.*renewed_past_bound=1'
        count_file_into l "$K" "$LOST"
        count_file_into c "$K" 'P290-AUTH-CLOSED'
        count_file_into su "$K" 'P290-AUTH-SUSPENDED'
        count_file_into st "$K" 'P-HB-MON-STUCK'
        count_file_into ra "$K" 'P-HB-RETIRE-AUTH-STOP'
        count_file_into cp "$K" 'P304-RETIRE-COMPLETED-BY-PEER'
        # the EMPTY write made while the split ran (an admission-path settle,
        # before the heartbeat starts, prints split=0)
        count_file_into cs "$K" 'P304-RETIRE-COMPLETED-BY-PEER .* split=1 '
        count_file_into nl "$K" 'P-DL-NOLOCK-READ-LONG'
        echo "    $1 $n: faults=$f renewed_past_bound=$o lost_caw=$l closed=$c suspended=$su mon_stuck=$st retire_auth_stop=$ra completed_by_peer=$cp completed_by_peer_split=$cs nolock_read_long=$nl"
        cps_total=$((cps_total + cs))
        [ "$l" -ge 1 ] && grep -a "$LOST" "$K" | head -5 | sed "s/^/      LOST-CAW $n: /"
        [ "$f" = 0 ] || failed="$failed $1: kernel faults on $n=$f;"
        [ "$ARM" = 1 ] && [ "$o" != 0 ] && failed="$failed $1: renewed_past_bound=1 on $n x$o;"
        lost_total=$((lost_total + l))
    done
}
# peersettle: the split's own EMPTY write of a peer's DRBD retiring slot
# (hb_retire_settle's DRBD-CLEAN arm -> mxfs_disklock_retire_cas_empty, run by
# the monitor).  remount-test's crash-cut step remounts the refused node at once,
# so that node's admission settle (split=0) always reads the record first and the
# monitor's write never runs (lapq_bwc3d: completed_by_peer_split=0 in every F
# lap).  Here the refused node stays down until the mounted peer's monitor has
# settled it, then returns.
peer_settle() {
    local a b mnt dev q w s0p
    a=${PAIR[0]}; b=${PAIR[1]}
    measure "$b" 20 "$OUT/peersettle_where.txt" '^WHERE ' "the mount on $b" \
        "echo WHERE \$(findmnt -n -t mxfs -o SOURCE,TARGET | head -1)"
    read -r _ dev mnt <<<"$(grep -a '^WHERE ' "$OUT/peersettle_where.txt" | tail -1)"
    [ -n "$dev" ] && [ -n "$mnt" ] || { failed="$failed peersettle: $b has no mxfs mount to depart from;"; return; }
    measure "$b" 50 "$OUT/peersettle_umount.txt" '^REFUSED=[0-9]+$' "$b's departure with its self-retire refused" \
        "echo 32 > $P/dbg_cas_nocaw_ops; timeout 30 umount $mnt; echo um_rc=\$?; echo 0 > $P/dbg_cas_nocaw_ops; sleep 1; echo REFUSED=\$(sed -n '/$TMARK/,\$p' $KFT | grep -ac 'P-DBG-CAS-NOCAW op=complete-self')"
    grep -aq '^um_rc=0' "$OUT/peersettle_umount.txt" || { failed="$failed peersettle: $b would not unmount;"; return; }
    q=$(sed -n 's/^REFUSED=//p' "$OUT/peersettle_umount.txt" | tail -1)
    [ "${q:-0}" -ge 1 ] || { echo "    peersettle: $b's self-retire was not refused: VACUOUS"; vac_ps=1; }
    # the monitor reads every slot each pass; 30 s is fifteen 2 s passes
    s0p=$(date +%s)
    measure "$a" 40 "$OUT/peersettle_wait.txt" '^SETTLED ' "$a's monitor settling $b's slot" \
        "for i in \$(seq 60); do n=\$(sed -n '/$TMARK/,\$p' $KFT | grep -ac 'P304-RETIRE-COMPLETED-BY-PEER'); [ \"\$n\" -ge 1 ] && break; sleep 0.5; done; echo SETTLED n=\$n; sed -n '/$TMARK/,\$p' $KFT | grep -a 'P304-RETIRE-COMPLETED-BY-PEER\|P304-RETIRE-DRBD-CLEAN' | tail -3"
    w=$(sed -n 's/^SETTLED n=//p' "$OUT/peersettle_wait.txt" | tail -1)
    echo "    peersettle: $a's monitor COMPLETED-BY-PEER lines=${w:-0} within $(( $(date +%s) - s0p ))s"
    [ "${w:-0}" -ge 1 ] || failed="$failed peersettle: $a's monitor did not settle $b's RETIRE_PENDING slot in 30 s;"
    measure "$b" 120 "$OUT/peersettle_mount.txt" '^mount_rc=[0-9]+$' "$b's return" \
        "timeout 100 mount -t mxfs $dev $mnt; echo mount_rc=\$?"
    grep -aq '^mount_rc=0$' "$OUT/peersettle_mount.txt" || failed="$failed peersettle: $b did not return;"
}
vac_ps=0
for t in remount peersettle death takeover; do
    step "mxfs-$t" 60 mxfs || { echo "RESULT: ABORT label=$LABEL stage=mxfs-$t evidence=$OUT"; exit 2; }
    check_arm "$t"
    follow_start "$t"
    case $t in
        remount)  step remount-test 170 remount-test || failed="$failed remount-test rc=$?;" ;;
        peersettle) peer_settle ;;
        death)    step death-test 140 death-test || failed="$failed death-test rc=$?;" ;;
        takeover) step takeover-self 420 takeover-test self || failed="$failed takeover-test self rc=$?;" ;;
    esac
    grade_logs "$t"
done
tail_f="lost_caw=$lost_total completed_by_peer_split=$cps_total peersettle_vacuous=$vac_ps partial=[${partial# }]"
if [ -n "$failed" ]; then echo "RESULT: FAIL label=$LABEL arm=$ARM:$failed $tail_f wall=$(el)s evidence=$OUT"; exit 1; fi
if [ "$ARM" = 1 ] && [ "$lost_total" != 0 ]; then echo "RESULT: EXAMINE label=$LABEL arm=1 INTEGRITY CANDIDATES: $lost_total lost compare-and-write line(s) under the split (listed above) $tail_f wall=$(el)s evidence=$OUT"; exit 1; fi
echo "RESULT: PASS label=$LABEL arm=$ARM $tail_f wall=$(el)s evidence=$OUT"
