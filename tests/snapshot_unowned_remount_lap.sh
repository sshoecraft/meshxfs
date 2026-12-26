#!/bin/bash
# tests/snapshot_unowned_remount_lap.sh <configuration> pool
#
# Run from a lap queue with '#@pool 2': the VMs come from tools/vm_pool.sh in MXFS_POOL_NODES; the
# first two are used.  ARM=ctl|fix sets recov_snap_unowned_take (0|1) on both nodes at run time.
#
# THE DEFECT: D-16NETMESH-WHOLE-CLUSTER-UNMOUNT-LEAVES-VOLUME-REFUSED, its last step.  A clean unmount
# gives every recovery lease it holds back UNOWNED with the stage kept (P236-RECOV-RELINQUISH).  A
# lease at SNAPSHOTTING (the victim's exclusion proved, its fence-time manifest not yet sealed) could
# then never be claimed: the claim refuses an attempt with no sealed manifest, and the takeover that
# redoes the scan and seal was reached only for a holder named on the descriptor.  On rel138bs1
# (16/net/mesh/mpath) the last survivor unmounted with three slices at SNAPSHOTTING and the remount's
# whole-cluster bootstrap refused the volume (P236-CLAIM-UNCERTIFIED stage=2 -> P-BOOT-FENCE-UNPROVEN ->
# P-BOOT-REFUSING FENCE_UNPROVEN) until an operator repaired it.
#
# THE SCHEDULE.  A is the lower claimed slot, B the higher.
#   1. fresh prep (run.sh prep_cluster), each node's build, slot and node id recorded; the arm's
#      recov_snap_unowned_take written on both and read back, rman_inject cleared;
#   2. a kernel-log follower and tests/mpath/pathload.py on both nodes (acknowledged files in a
#      manifest off the filesystem);
#   3. rman_inject=2 on A: its fence-time manifest snapshot seals B (its late releases refused),
#      writes the manifest and fails before the pointer CAS, so B's attempt parks at SNAPSHOTTING with
#      A as its holder (dlm/v5_mount.c v5_rman_snapshot).  Mode 1 fails before the seal: B is never
#      sealed, A's releases to B stay unacknowledged, A's unmount goes unclean and keeps its lease
#      instead of giving it back, and the same-boot remount is refused as a dirty predecessor
#      (P305-PR-SAME-BOOT-DIRTY-PREDECESSOR) -- sur2c laps 1-2, which never reached the lease;
#   3b. both loads stopped and finished, then a freeze cover on A takes the superblock summary key
#      from B (a key the victim holds stays frozen until its parked recovery: sur2d);
#   4. B destroyed (virsh destroy); A fences it and logs P-RMAN-INJECT slot=<B's slot> mode=2;
#   5. A unmounted (its load was stopped before the inject; it gives B's lease back: P236-RECOV-RELINQUISH stage=2), then
#      A's rman_inject cleared;
#   6. A mounts again with B still down: the whole-cluster bootstrap meets B's slice at SNAPSHOTTING,
#      unowned;
#   7. both manifests read back on A, A unmounted, chk_mxfs -n cold on A; B powered up again.
#
# VERDICTS (the arm decides which is asked):
#   exposed   A logged the inject for B's slot and its unmount gave B's lease back at stage 2.
#             Without it the lap is INCONCLUSIVE (exit 2).
#   ctl       REPRODUCED (exit 0) when exposed, A's remount failed and its window shows
#             P-BOOT-FENCE-UNPROVEN slot=<B's slot>; NOT-REPRODUCED (exit 1) otherwise.
#   fix       PASS (exit 0) when exposed, A's remount succeeded, its window shows
#             P-RMAN-SNAPSHOT-UNOWNED-TAKE slot=<B's slot> and B's slice recovered, every read-back is
#             bad=0 missing=0, A's last unmount left nothing mounted and chk_mxfs -n is clean; FAIL
#             (exit 1) otherwise.
#   Any read-back bad or missing is CORRUPTION (exit 5) in either arm.
#
# Bound for a lap queue line (derived): prep 300 s (run.sh prep_cluster, manifest) + builds, slots
# and switches 40 s + followers 25 s + the loads and their warm-up 35 s + the inject 15 s + B's death
# to A's inject line <= 90 s (heartbeat expiry ~15-20 s, fence and certificate) + settle 10 s + A's
# load stopped and finished 60 s + B's load stopped and finished 60 s + the freeze cover on A 40 s + A's unmount 60 s + inject cleared 15 s + A's bootstrap mount 120 s (the survivor
# scan's 12 s window, claim, seal, fence, snapshot, one slice replayed) + windows 40 s + read-backs
# 150 s + the last unmount 60 s + chk_mxfs 200 s + scripts/lab_power.sh up 250 s (its BOOT_S 240)
# = 1585 s, plus up to 5 more freeze covers and B remounts 5 x (40 + 120) s = 800 s while A does not
# master the summary key, plus the first try's remount 120 s: 2505 s; 2600 s.  A timeout IS a failure.
#
# Exit: 0 PASS / REPRODUCED; 1 FAIL / NOT-REPRODUCED; 2 ABORT or INCONCLUSIVE; 3 prep failed;
# 5 CORRUPTION.
set -u
CONFIG=${1:-}
GROUP=${2:-}
ARM=${ARM:-}
case "$ARM" in ctl) TAKE=0 ;; fix) TAKE=1 ;; *) echo "SUR_FAIL ARM must be ctl or fix (got '$ARM')"; exit 2 ;; esac
[ -n "$CONFIG" ] && [ "$GROUP" = pool ] || { echo "SUR_FAIL usage: ARM=ctl|fix $0 <configuration> pool, from a lap queue with '#@pool 2'"; exit 2; }
[ -n "${MXFS_POOL_NODES:-}" ] || { echo "SUR_FAIL MXFS_POOL_NODES is empty: run this from a lap queue with '#@pool 2'"; exit 2; }
cd "$(dirname "$0")/.." || exit 2
set -- ${MXFS_POOL_NODES//,/ }
[ $# -ge 2 ] || { echo "SUR_FAIL the pool handed $# nodes [$MXFS_POOL_NODES]; the lap needs 2"; exit 2; }
ALL="$1 $2"
MNT=${MXFS_MNT:-/mnt/shared}
P=/sys/module/mxfs/parameters
stamp=$(date -u +%Y%m%dT%H%M%SZ)
LABEL="sur-$stamp-$ARM"
OUT="/mxfs/evidence/snapshot_unowned/${stamp}_${CONFIG//\//-}_$ARM"
mkdir -p "$OUT" || { echo "SUR_FAIL cannot make $OUT"; exit 2; }
. tests/lib/rig.sh
fails=0
KFILE=/root/sur_kmsg.txt
STOP=/run/sur_pathload.stop
MARK="SUR-MARK-$stamp"
say() { echo "[$(date -u +%T)] $*" | tee -a "$OUT/summary.txt"; }
result() {  # <verdict> <exit> [fields]
    say "SUR config=$CONFIG arm=$ARM verdict=$1 ${3:-} evidence=$OUT"
    echo "RESULT: $1 label=$LABEL ${3:-} evidence=$OUT"
    exit "$2"
}
say "SUR_LAP_START config=$CONFIG arm=$ARM nodes=[$ALL] evidence=$OUT"

MXFS_FORCE_PREP=1 ./run.sh "$CONFIG" --pool prep_cluster < /dev/null > "$OUT/prep.log" 2>&1
prep_rc=$?
[ "$prep_rc" = 0 ] || result PREP-FAILED 3 "prep_rc=$prep_rc"

# ── 1. build, slot, node id; the arm
declare -A SLOT NID
SV=""
for n in $ALL; do
    value_now_into info "$n" 20 "$OUT/info_$n.txt" '^INFO ' "the build, slot and switches on $n" \
        "echo INFO sv=\$(cat /sys/module/mxfs/srcversion) m=\$(grep -c ' $MNT mxfs ' /proc/mounts) inject_w=\$(test -w $P/rman_inject && echo 1 || echo 0) take_w=\$(test -w $P/recov_snap_unowned_take && echo 1 || echo 0) \$(dmesg | grep -ao 'claimed heartbeat slot [0-9]* for node [0-9]*' | tail -1 | awk '{print \"slot=\" \$4 \" nid=\" \$7}')"
    say "INFO $n $info"
    [[ "$info" == *" m=1 inject_w=1 take_w=1 "* ]] || result ABORT 2 "stage=info($n: not mounted, or rman_inject/recov_snap_unowned_take not writable)"
    s=$(grep -ao 'slot=[0-9]*' <<<"$info" | cut -d= -f2); id=$(grep -ao 'nid=[0-9]*' <<<"$info" | cut -d= -f2)
    v=$(grep -ao 'sv=[0-9A-F]*' <<<"$info" | cut -d= -f2)
    [ -n "$s" ] && [ -n "$id" ] && [ -n "$v" ] || result ABORT 2 "stage=info($n logged no slot claim or build)"
    [ -z "$SV" ] && SV=$v
    [ "$v" = "$SV" ] || result ABORT 2 "stage=build($n runs $v, not $SV)"
    SLOT[$n]=$s; NID[$n]=$id
done
read -r A B <<< "$(for n in $ALL; do echo "${SLOT[$n]} $n"; done | sort -n | awk '{printf "%s ", $2}')"
SA=${SLOT[$A]}; SB=${SLOT[$B]}
say "ROLES A=$A (slot $SA node ${NID[$A]}) B=$B (slot $SB node ${NID[$B]}) build=$SV"
for n in $ALL; do
    value_now_into armv "$n" 15 "$OUT/arm_$n.txt" '^ARMED ' "the arm's switch on $n" \
        "echo $TAKE > $P/recov_snap_unowned_take && echo 0 > $P/rman_inject && echo ARMED take=\$(cat $P/recov_snap_unowned_take) inject=\$(cat $P/rman_inject)"
    ck "$n: recov_snap_unowned_take is the arm's ($ARM), rman_inject clear" "$armv" "ARMED take=$TAKE inject=0"
done
[ "$fails" = 0 ] || result ABORT 2 "stage=arm"

b_dead=0
cleanup() {
    trap - EXIT
    rs 15 "$A" "echo 0 > $P/rman_inject; echo 1 > $P/recov_snap_unowned_take; touch $STOP; kill \$(cat $KFILE.pid 2>/dev/null) 2>/dev/null; rm -f $KFILE.pid" > /dev/null
    if [ "$b_dead" = 1 ]; then
        timeout 250 scripts/lab_power.sh up "$B" < /dev/null > "$OUT/power_up.out" 2>&1
        say "CLEANUP power_up[$B] rc=$?"
    fi
}
trap cleanup EXIT

# ── 2. followers, loads
for n in $ALL; do kmsg_follow_start "$n" "$MARK" "$KFILE"; done
for n in $ALL; do
    mkdir -p "$OUT/load_$n"
    rs 20 "$n" "rm -f $STOP; PATHLOAD_VERIFY=1 nohup setsid python3 /src/mxfs/tests/mpath/pathload.py run $n $MNT $OUT/load_$n $STOP > $OUT/load_$n/run.out 2>&1 < /dev/null &" > /dev/null
done
sleep 15
for n in $ALL; do
    c=$(grep -ac ' ok$' "$OUT/load_$n/ops.log" 2>/dev/null)
    [ "${c:-0}" -gt 0 ] || result ABORT 2 "stage=load_not_running_on_$n"
done
say "LOADS running on $ALL"

# ── 3. A's load stopped and finished (its later unmount must find nothing open: after B's death an
# operation on a lock B held waits for B's recovery, which the inject keeps parked -- sur2 lap 1, an
# A churn op blocked 36 s and the unmount said 'target is busy'); B's load runs on into its death
rs 15 "$A" "touch $STOP" > /dev/null
i=0
while [ "$i" -lt 60 ] && ! grep -aq '^PATHLOAD node=' "$OUT/load_$A/run.out" 2>/dev/null; do sleep 1; i=$((i + 1)); done
grep -aq '^PATHLOAD node=' "$OUT/load_$A/run.out" 2>/dev/null || result ABORT 2 "stage=load_on_${A}_did_not_finish_within_60s"
say "LOAD on $A finished after ${i}s: $(grep -a '^PATHLOAD node=' "$OUT/load_$A/run.out" | tail -1)"
# B's load stopped too, then A takes the superblock summary key with a freeze cover just before B's
# death: every node's periodic log cover takes that key and keeps the grant until asked, and a key
# the victim holds stays frozen until its recovery, which the inject keeps parked, so A's unmount
# would wait on it for good (sur2d laps 1-2: put_super sbsync=68416 ms, until the cleanup cleared
# the inject).  In the 16-node failure the survivor's unmount had the key.
rs 15 "$B" "touch $STOP" > /dev/null
i=0
while [ "$i" -lt 60 ] && ! grep -aq '^PATHLOAD node=' "$OUT/load_$B/run.out" 2>/dev/null; do sleep 1; i=$((i + 1)); done
grep -aq '^PATHLOAD node=' "$OUT/load_$B/run.out" 2>/dev/null || result ABORT 2 "stage=load_on_${B}_did_not_finish_within_60s"
say "LOAD on $B finished after ${i}s: $(grep -a '^PATHLOAD node=' "$OUT/load_$B/run.out" | tail -1)"
# The key's master must be A too: a resource mastered by the dead B cannot be acquired until B's
# pages are taken over, after its parked recovery (sur2e lap 1: master_self=0 at the cover, then
# P-ACQ-UNREACHABLE-MASTER-WAIT in A's put_super until the unmount was killed).  The master follows
# the page mapping over the view, and B draws a new node id at each mount, so B is remounted until
# A's freeze cover reports master_self=1 (each try 1-in-2 on two nodes; 6 tries).
mxfs_dev_resolve "$B"; DEVB=$MXFS_DEV_RESOLVED
ms=0; try=0
while [ "$try" -lt 6 ]; do
    try=$((try + 1))
    value_now_into fz "$A" 40 "$OUT/freeze_${A}_$try.txt" '^freeze_rc=' "the freeze cover on $A (try $try)" \
        "echo SUR-FREEZE-$stamp-$try > /dev/kmsg; timeout 30 fsfreeze -f $MNT; f=\$?; timeout 30 fsfreeze -u $MNT; t=\$?; echo freeze_rc=\$f thaw_rc=\$t \$(dmesg | sed -n '/SUR-FREEZE-$stamp-$try/,\$p' | grep -ao 'P-SB-SUMMARY-LOCK slot=[0-9]* rc=0 epoch=[0-9]* master_self=[01] at=quiesce' | tail -1 | grep -ao 'master_self=[01]')"
    ck "$A: freeze cover taken and thawed (try $try)" "$(awk '{print $1" "$2}' <<<"$fz")" "freeze_rc=0 thaw_rc=0"
    [ "$fails" = 0 ] || result ABORT 2 "stage=freeze_cover"
    say "FREEZE try=$try $fz"
    [[ "$fz" == *"master_self=1"* ]] && { ms=1; break; }
    [[ "$fz" == *"master_self=0"* ]] || result ABORT 2 "stage=freeze_cover_printed_no_summary_lock_line(try $try: $fz)"
    measure "$B" 120 "$OUT/remountB_$try.txt" '^remount_rc=' "B's remount (try $try)" \
        "timeout 45 umount $MNT; u=\$?; timeout 60 mount -t mxfs $DEVB $MNT; echo remount_rc=\$? umount_rc=\$u mounted=\$(grep -c ' $MNT mxfs ' /proc/mounts)"
    rb=$(grep -ao 'remount_rc=[0-9]* umount_rc=[0-9]* mounted=[0-9]*' "$OUT/remountB_$try.txt" | tail -1)
    say "REMOUNT B try=$try $rb"
    [[ "$rb" == "remount_rc=0 umount_rc=0 mounted=1" ]] || result ABORT 2 "stage=remount_B(try $try: $rb)"
done
[ "$ms" = 1 ] || result INCONCLUSIVE 2 "stage=A_never_mastered_the_summary_key_in_6_tries"

# ── 3b. the inject on A
value_now_into iv "$A" 15 "$OUT/inject_$A.txt" '^INJECT ' "rman_inject on $A" "echo 2 > $P/rman_inject && echo INJECT \$(cat $P/rman_inject)"
ck "$A: rman_inject armed" "$iv" "INJECT 2"
[ "$fails" = 0 ] || result ABORT 2 "stage=inject"

# ── 4. B destroyed; A must park B's attempt at SNAPSHOTTING
timeout 20 virsh -c qemu:///system destroy "$B" > "$OUT/destroy_B.out" 2>&1; r=$?
b_dead=1
say "DESTROY B=$B rc=$r"
i=0; parked=0
while [ "$i" -lt 90 ]; do
    c=$(rs 10 "$A" "dmesg | sed -n \"/$MARK/,\\\$p\" | grep -ac 'P-RMAN-INJECT slot=$SB victim=.*mode=2'" | tr -dc '0-9')
    [ "${c:-0}" -ge 1 ] 2>/dev/null && { parked=1; break; }
    sleep 1; i=$((i + 1))
done
say "PARKED B's snapshot on A: parked=$parked after ${i}s"
sleep 10

# ── 5. A unmounted with B's lease at SNAPSHOTTING, inject cleared
t0=$(date +%s%3N)
measure "$A" 60 "$OUT/umount1_$A.txt" '^umount_rc=' "the first unmount of $A" "timeout 45 umount $MNT; echo umount_rc=\$? mounted=\$(grep -c ' $MNT mxfs ' /proc/mounts)"
um1_ms=$(( $(date +%s%3N) - t0 ))
um1=$(grep -ao 'umount_rc=[0-9]* mounted=[0-9]*' "$OUT/umount1_$A.txt" | tail -1)
say "UMOUNT1 $A $um1 ms=$um1_ms"
value_now_into iv "$A" 15 "$OUT/inject_clear_$A.txt" '^INJECT ' "rman_inject cleared on $A" "echo 0 > $P/rman_inject && echo INJECT \$(cat $P/rman_inject)"
ck "$A: rman_inject cleared" "$iv" "INJECT 0"
window_into "$OUT/win_umount_$A.txt" "$A" 25 "$MARK"
[[ "$um1" == "umount_rc=0 mounted=0" ]] || result ABORT 2 "stage=first_unmount($um1)"

# ── 6. A's bootstrap mount, B still down
mxfs_dev_resolve "$A"; DEV=$MXFS_DEV_RESOLVED
t0=$(date +%s%3N)
measure "$A" 130 "$OUT/mount2_$A.txt" '^mount_rc=' "the bootstrap mount of $A" "timeout 120 mount -t mxfs $DEV $MNT; echo mount_rc=\$? mounted=\$(grep -c ' $MNT mxfs ' /proc/mounts)"
mount2_ms=$(( $(date +%s%3N) - t0 ))
mount2=$(grep -ao 'mount_rc=[0-9]* mounted=[0-9]*' "$OUT/mount2_$A.txt" | tail -1)
say "MOUNT2 $A $mount2 ms=$mount2_ms"
sleep 5
window_into "$OUT/win_mount_$A.txt" "$A" 30 "$MARK"

# ── 7. read-backs, unmount, cold check (only on a mounted A)
for n in $ALL; do
    awk 'NF == 2 && $1 ~ /^[0-9a-f]+$/ && length($1) == 64' "$OUT/load_$n/manifest" > "$OUT/load_$n/manifest.complete" 2>/dev/null
done
vbound() { echo $(( 60 + $(grep -c . "$OUT/load_$1/manifest.complete" 2>/dev/null || echo 0) / 200 )); }
vbad=0; vsum=""; chk_rc=not-mounted; um2="none"
if [[ "$mount2" == "mount_rc=0 mounted=1" ]]; then
    for n in $ALL; do
        measure "$A" "$(vbound "$n")" "$OUT/verify_${n}_on_$A.txt" '^VERIFY files=' "the read-back of $n's manifest on $A" \
            "sync; echo 3 > /proc/sys/vm/drop_caches; python3 /src/mxfs/tests/mpath/pathload.py verify $OUT/load_$n/manifest.complete"
        l=$(grep -a '^VERIFY files=' "$OUT/verify_${n}_on_$A.txt" | tail -1)
        b=$(sed -n 's/.* bad=\([0-9]*\).*/\1/p' <<<"$l"); m=$(sed -n 's/.* missing=\([0-9]*\).*/\1/p' <<<"$l")
        [ "${b:-1}" = 0 ] && [ "${m:-1}" = 0 ] || vbad=$((vbad + 1))
        vsum="$vsum $n:$(sed -n 's/.*files=\([0-9]*\) ok=\([0-9]*\) bad=\([0-9]*\) missing=\([0-9]*\).*/\1\/\2\/\3\/\4/p' <<<"$l")"
    done
    measure "$A" 60 "$OUT/umount2_$A.txt" '^umount_rc=' "the last unmount of $A" "timeout 45 umount $MNT; echo umount_rc=\$? mounted=\$(grep -c ' $MNT mxfs ' /proc/mounts)"
    um2=$(grep -ao 'umount_rc=[0-9]* mounted=[0-9]*' "$OUT/umount2_$A.txt" | tail -1)
    if [[ "$um2" == *"mounted=0" ]]; then
        measure "$A" 200 "$OUT/chk_cold.txt" '^chk_rc=' "the cold chk_mxfs -n on $A" "timeout 170 /src/mxfs/tools/chk_mxfs -n $DEV > /tmp/sur_chk_$stamp.txt 2>&1; echo chk_rc=\$?; grep -a 'ERROR' /tmp/sur_chk_$stamp.txt | head -24; tail -3 /tmp/sur_chk_$stamp.txt"
        chk_rc=$(grep -ao '^chk_rc=[0-9]*' "$OUT/chk_cold.txt" | cut -d= -f2)
    else
        chk_rc=unmount-failed
    fi
fi

# ── grading, from captures that crossed
WU="$OUT/win_umount_$A.txt"; WM="$OUT/win_mount_$A.txt"
count_file_into inj "$WU" "P-RMAN-INJECT slot=$SB victim=.*mode=2"
# victim=[0-9]*: B draws a new node id at every remount of the summary-key retry (sur2f lap 4 graded
# exposed=0 on the id from before them)
count_file_into relinq "$WU" "P236-RECOV-RELINQUISH slot=$SB victim=[0-9]* stage=2 "
count_file_into relinq_any "$WU" "P236-RECOV-RELINQUISH slot=$SB "
count_file_into unproven "$WM" "P-BOOT-FENCE-UNPROVEN slot=$SB "
count_file_into refusing "$WM" "P-BOOT-REFUSING slot=$SB "
count_file_into take "$WM" "P-RMAN-SNAPSHOT-UNOWNED-TAKE slot=$SB "
count_file_into sealed "$WM" "P-RMAN-SNAPSHOT slot=$SB victim="
# a whole-cluster bootstrap adopts the victim's slot and replays it as its own log: its completion is
# P-BOOT-RECOVERY-COMPLETE, not a per-slot P163 line (sur2e lap 2 graded recovered=0 on a mount that
# had recovered and verified clean)
count_file_into recov "$WM" "P163-RECOVERY-COMPLETE slot=$SB \|P163-RECOVERED slot=$SB \|P-BOOT-RECOVERY-COMPLETE term="
count_file_into lost "$WM" "Shutting down filesystem\|P131-SELF-FENCE\|P-PR-SELFFENCE"
exposed=0
[ "$inj" -ge 1 ] && [ "$relinq" -ge 1 ] && exposed=1
fields="srcversion=$SV A=$A/slot$SA B=$B/slot$SB parked=$parked exposed=$exposed inject=$inj relinquish_stage2=$relinq relinquish_any=$relinq_any"
fields="$fields umount1=[$um1] umount1_ms=$um1_ms mount2=[$mount2] mount2_ms=$mount2_ms fence_unproven=$unproven refusing=$refusing"
fields="$fields unowned_take=$take snapshot_sealed=$sealed recovered=$recov lost=$lost verify=[${vsum# }] umount2=[$um2] chk_rc=$chk_rc"
[ "$vbad" = 0 ] || result CORRUPTION 5 "$fields"
[ "$exposed" = 1 ] || result INCONCLUSIVE 2 "$fields"
if [ "$ARM" = ctl ]; then
    if [[ "$mount2" != "mount_rc=0 mounted=1" ]] && [ "$unproven" -ge 1 ]; then
        result REPRODUCED 0 "$fields"
    fi
    result NOT-REPRODUCED 1 "$fields"
fi
[[ "$mount2" == "mount_rc=0 mounted=1" ]] && [ "$take" -ge 1 ] && [ "$recov" -ge 1 ] && [ "$lost" = 0 ] \
    && [[ "$um2" == "umount_rc=0 mounted=0" ]] && [ "$chk_rc" = 0 ] && result PASS 0 "$fields"
result FAIL 1 "$fields"
