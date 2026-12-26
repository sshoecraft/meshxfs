#!/bin/bash
# tests/own_slot_adopt_depart_lap.sh <label> — D-OWN-SLOT-RECOVERY-THEN-UNMOUNT-DEPARTS-UNCLEAN
#
# A node destroyed as the only member, powered up and mounted alone, adopts its own dead heartbeat slot in the
# whole-cluster bootstrap and replays that slot's slice as its own log.  The mount's own-slot reclaim retains the dead
# incarnation's EX/PW holder bits, the settle leaves the un-adopted ones in place (P226-SETTLE-PASS1-NOPURGE) and
# closes the adopt window, and the acquires that follow succeed on those bits.  With caw_inherited_hold_track=0 (as
# before) such an acquire leaves the slot off the held list (P226-UNTRACKED-HOLD-TAKEN), the unmount's purge of its
# own index finds the bit live and unproven, and the departure is unclean: chk_mxfs rc 8 and the same boot's next mount
# refused.  With 1 the acquire enters the slot in the held list (P226-INHERITED-HOLD-TRACKED).
#
# The steps are tests/mkfs_log_claim_lap.sh's 6-7 and the two after them (lapq_mlc2 / lapq_mlc3 measured the control
# there), on a default format; nothing forged:
#   1. power up A and B, a fresh prep of MXFS_CONFIG (both mounted); B unmounts, so A is the only member.
#   2. A writes a witness (a directory and 40 files, synced) and is destroyed.
#   3. A powered up and mounted alone with caw_inherited_hold_track=$TRACK as a module argument (the first acquire that
#      meets an inherited bit is the mount's own root lookup); the mount's window is kept; A reads the witness.
#   4. A unmounts; its departure window is kept.
#   5. a cold chk_mxfs -n.
#   6. A mounts again in the same boot (refused when the departure was unclean), and unmounts when it mounted.
# Verdict lines:
#   EXPOSED = the mount adopted a dead slot (P-BOOT-ADOPTED) with bits retained, its settle skipped the purge
#     (P226-SETTLE-PASS1-NOPURGE), and an acquire met an inherited bit through the closed window (one of the two
#     P226 lines).  Not exposed = VACUOUS (exit 3).
#   TRACK=0 (control) DEMONSTRATED = exposed, P226-UNTRACKED-HOLD-TAKEN and no tracked line, the departure unclean
#     (P-DEPART-UNCLEAN-SETTLE-NOPURGE), chk rc 8, the remount refused: lapq_mlc2/mlc3's measurement.
#   TRACK=1 (fix) PASS = exposed, P226-INHERITED-HOLD-TRACKED and no untracked line, all 40 witness files read, the
#     unmount rc 0 with no P-DEPART-UNCLEAN and no P226-PURGE-LIVE-UNPROVEN line, chk rc 0, the remount accepted and
#     its unmount clean, no fault line.
# Env: TRACK (0 the control, 1 the fix; required), MXFS_CONFIG (default 2/disk/caw/direct), MXFS_NODE_LIST or
#   MXFS_POOL_NODES (two nodes, from the lap queue's #@pool 2).
# Prints STAGE lines and one 'RESULT: PASS|FAIL|VACUOUS|ABORT label=...'; exit 0 PASS, 1 FAIL, 2 ABORT, 3 VACUOUS.
#
# Bound (derived): tests/mkfs_log_claim_lap.sh, whose steps are a superset of these (3 power-ups, a format, 5 node
#   mounts, 4 slice scans, 3 unmounts, a chk against this lap's 2 power-ups, 1 prep, 2 node mounts, 3 unmounts, a
#   chk), took 252-287 s a lap net of host-load waits (lapq_mlc3 laps 4-5: 274, 269; lapq_mlc4 laps 2-3: 283, 267);
#   twice the largest, 574 s; line bound 580 s.
set -u
LABEL=${1:?label}
HERE="$(cd "$(dirname "$0")/.." && pwd)"
cd "$HERE" || exit 2
TREE=$(basename "$PWD")
TRACK=${TRACK:-}
case "$TRACK" in 0|1) ;; *) echo "RESULT: ABORT label=$LABEL stage=args TRACK must be 0 or 1"; exit 2 ;; esac
export MXFS_NODE_LIST=${MXFS_NODE_LIST:-${MXFS_POOL_NODES:-}}
[ -n "$MXFS_NODE_LIST" ] || { echo "RESULT: ABORT label=$LABEL stage=nodes no MXFS_NODE_LIST / MXFS_POOL_NODES"; exit 2; }
export MXFS_CONFIG=${MXFS_CONFIG:-2/disk/caw/direct}
IFS=, read -r -a ALL <<<"$MXFS_NODE_LIST"
[ "${#ALL[@]}" = 2 ] || { echo "RESULT: ABORT label=$LABEL stage=nodes MXFS_NODE_LIST names ${#ALL[@]} nodes, the lap needs 2"; exit 2; }
A=${ALL[0]}; B=${ALL[1]}
case "$MXFS_CONFIG" in */disk/*) TRANSPORT=caw ;; *) echo "RESULT: ABORT label=$LABEL stage=args the lap is for a disk (CAW) configuration, not $MXFS_CONFIG"; exit 2 ;; esac
MNT=/mnt/shared
P=/sys/module/mxfs/parameters
OUT=/mxfs/evidence/$(date -u +%Y%m%dT%H%M%SZ)_ownslotadoptdepart_t${TRACK}_$LABEL
mkdir -p "$OUT"
. "$HERE/tests/lib/rig.sh"
. "$HERE/tests/lib/lap_wait_bound.sh"
s0=$(date +%s); el() { echo $(( $(date +%s) - s0 )); }
field() { grep -aoE "(^| )$2=[^ ]*" "$1" | head -1 | cut -d= -f2; }
abort() { echo "ABORT: $2"; echo "RESULT: ABORT label=$LABEL stage=$1 evidence=$OUT"; exit 2; }
# the module the queue pinned (a path the nodes see: /mxfs/evidence/modules is mounted there), else the tree's
KO=/src/$TREE/mxfs.ko; KO_MD5=$(md5sum mxfs.ko | awk '{print $1}')
if [ -n "${MXFS_KO:-}" ] && [ -r "$MXFS_KO" ]; then KO=$MXFS_KO; KO_MD5=$(md5sum "$MXFS_KO" | awk '{print $1}'); fi
FAULTRX='shutting down filesystem|Shutting down filesystem|BUG:|Oops|general protection|Kernel panic|blocked for more than|mismatched uuid|[Cc]orruption|P241-RECOV-TERMINAL|P240-QUAR'
echo "=== own_slot_adopt_depart_lap label=$LABEL TRACK=$TRACK config=$MXFS_CONFIG A=$A B=$B ko_md5=$KO_MD5 $(date -u +%FT%TZ) ==="

power_up() {  # <tag> <node>...
    local tag=$1; shift
    lap_wait_bounded 102 $((102 + 240)) "$OUT/power_$tag.waits" scripts/lab_power.sh up "$@" < /dev/null > "$OUT/power_$tag.log" 2>&1
    local urc=$?
    echo "STAGE power-up $tag ($*) rc=$urc wall=$(el)s waited=$(lap_wait_total "$OUT/power_$tag.waits")s"
    [ $urc = 0 ] || abort "power-$tag" "power-up of $* rc=$urc ($OUT/power_$tag.log)"
    for n in "$@"; do ensure_src_or_abort "$n"; done
}
dev_by_fsid_into() {  # <var> <node> <fsid> <tag>: the LUN can still be logging in right after a power-up; 20 s of retries
    measure "$2" 40 "$OUT/dev_$4.txt" '^XDEV=' "$2's device with fsid $3" \
        "t=0; while [ \$t -lt 10 ]; do for c in /dev/mapper/* /dev/sd[a-z] /dev/sd[a-z][a-z]; do [ -b \"\$c\" ] || continue; case \"\$c\" in /dev/mapper/control) continue ;; esac; sh /src/$TREE/tests/setup/dev_identity.sh \"\$c\" | grep -q ' fsid=$3 ' && { echo XDEV=\$c; exit 0; }; done; sleep 2; t=\$((t + 1)); done; echo XDEV="
    printf -v "$1" '%s' "$(field "$OUT/dev_$4.txt" XDEV)"
    [ -n "${!1}" ] || abort "dev-$4" "no block device on $2 carries fsid $3"
}
mount_try() {  # <tag>: load (a fresh boot) and mount on A with the arm's switch; the capture always ends MOUNT_TRIED
    MK="OSAD-$1-$LABEL-$$"
    rsx 200 "$A" "echo '$MK' > /dev/kmsg; MXFS_DEV='$ADEV' MXFS_KO='$KO' MXFS_KO_MD5='$KO_MD5' MXFS_REPO='/src/$TREE' MXFS_RETIRE_CONTRACT='' MXFS_ARM_MODARGS='caw_inherited_hold_track=$TRACK' timeout 180 bash /src/$TREE/tests/setup/prep_node.sh $TRANSPORT 2>&1; echo MOUNT_TRIED" > "$OUT/mount_$1.txt"
    capture_require "$OUT/mount_$1.txt" '^MOUNT_TRIED$' "the mount ($1) on $A"
    capture_require "$OUT/mount_$1.txt" '^NODE_PREP_(OK|FAIL)' "the mount ($1) on $A"
}
unmount_into() {  # <rc var> <tag> <node>: an ordinary unmount with its kernel window in $OUT/win_umount_<tag>.txt
    local mk="OSAD-umount-$2-$LABEL-$$" u
    rs 15 "$3" "echo '$mk' > /dev/kmsg" > /dev/null
    value_now_into u "$3" 110 "$OUT/umount_$2.txt" '^UMOUNT_RC=[0-9]+$' "the unmount ($2) on $3" "timeout 90 umount $MNT; echo UMOUNT_RC=\$?"
    window_into "$OUT/win_umount_$2.txt" "$3" 40 "$mk"
    printf -v "$1" '%s' "${u#UMOUNT_RC=}"
}

# ---- 1. a fresh pair; B leaves, A is the only member
power_up u1 "$A" "$B"
MXFS_FORCE_PREP=1 ./run.sh "$MXFS_CONFIG" --pool prep_cluster < /dev/null > "$OUT/prep.log" 2>&1
prc=$?
echo "STAGE prep rc=$prc wall=$(el)s $(grep -am1 'prep OK\|FAIL' "$OUT/prep.log" | cut -c1-140)"
[ $prc = 0 ] || abort prep "prep_cluster rc=$prc"
DEV=$(rs 15 "$A" "awk '\$2 == \"$MNT\" && \$3 == \"mxfs\" {print \$1}' /proc/mounts | head -1" | tr -d '\r\n')
[ -n "$DEV" ] || abort device "$A has no mxfs mount at $MNT after the prep"
measure "$A" 20 "$OUT/ident.txt" '^IDENT ' "$A's LUN identity" "echo $(base64 -w0 < tests/setup/dev_identity.sh) | base64 -d | sh -s '$DEV'"
FSID=$(grep -a '^IDENT ' "$OUT/ident.txt" | tail -1 | sed -n 's/.* fsid=\([^ ]*\).*/\1/p')
case "$FSID" in ''|none|unreadable) abort ident "no MXFS fsid on $A's $DEV" ;; esac
[ "$(rs 15 "$A" "[ -e $P/caw_inherited_hold_track ] && echo Y")" = Y ] || abort module "$A's module has no $P/caw_inherited_hold_track"
unmount_into burc b "$B"
[ "$burc" = 0 ] || abort b-unmount "$B's unmount rc=$burc: $A would not be the only member"
[ "$(grep -ac 'P-DEPART-UNCLEAN' "$OUT/win_umount_b.txt")" = 0 ] || abort b-unmount "$B departed unclean: $A's mount alone would recover $B's slot too"

# ---- 2. the witness, then A destroyed alone
rsx 60 "$A" "mkdir -p $MNT/w_a && cd $MNT/w_a && for i in \$(seq 1 40); do echo wa\$i > f\$i; done; sync -f $MNT/w_a; echo WA_DONE" > "$OUT/witness_a.txt" 2>&1
capture_require "$OUT/witness_a.txt" '^WA_DONE' "the witness on $A"
timeout 20 virsh -c qemu:///system destroy "$A" > "$OUT/destroy_$A.txt" 2>&1
st=$(timeout 15 virsh -c qemu:///system domstate "$A" 2>/dev/null | head -1)
[ "$st" = "shut off" ] || abort destroy "$A is '$st' after virsh destroy"
echo "STAGE $A destroyed alone with its witness synced (+$(el)s)"

# ---- 3. A alone: the mount that adopts its own dead slot
power_up a2 "$A"
dev_by_fsid_into ADEV "$A" "$FSID" a2
mount_try a2
grep -qa '^NODE_PREP_OK' "$OUT/mount_a2.txt" || abort mount-a2 "$A's mount alone failed: $(grep -a '^NODE_PREP_FAIL' "$OUT/mount_a2.txt" | head -1 | cut -c1-200)"
MK_A2=$MK
tsw=$(rs 15 "$A" "cat $P/caw_inherited_hold_track" | tr -dc '0-9')
[ "$tsw" = "$TRACK" ] || abort switch "$A's caw_inherited_hold_track reads '$tsw', the arm wants $TRACK"
rsx 60 "$A" "echo OWN_N=\$(ls $MNT/w_a 2>/dev/null | wc -l) OWN_F40=\$(cat $MNT/w_a/f40 2>/dev/null)" > "$OUT/own.txt" 2>&1
capture_require "$OUT/own.txt" '^OWN_N=' "the own-recovery read on $A"
own=$(field "$OUT/own.txt" OWN_N); own40=$(field "$OUT/own.txt" OWN_F40)
window_into "$OUT/win_a2.txt" "$A" 40 "$MK_A2"
count_file_into adopted "$OUT/win_a2.txt" 'P-BOOT-ADOPTED slot'
count_file_into nopurge "$OUT/win_a2.txt" 'P226-SETTLE-PASS1-NOPURGE'
count_file_into taken "$OUT/win_a2.txt" 'P226-UNTRACKED-HOLD-TAKEN'
count_file_into tracked "$OUT/win_a2.txt" 'P226-INHERITED-HOLD-TRACKED'
count_file_into bootdone "$OUT/win_a2.txt" 'P-BOOT-RECOVERY-COMPLETE'
retained=$(grep -ao 'RETAINED [0-9]* EX/PW' "$OUT/win_a2.txt" | tail -1 | tr -dc '0-9')
cnt_tracked=$(rs 15 "$A" "cat $P/caw_inherited_hold_tracked" | tr -dc '0-9'); cnt_left=$(rs 15 "$A" "cat $P/caw_untracked_hold_left" | tr -dc '0-9')
grep -aE 'P226-UNTRACKED-HOLD-TAKEN|P226-INHERITED-HOLD-TRACKED' "$OUT/win_a2.txt" | sed 's/.*mxfs: //; s/ -- .*//' | cut -c1-200 | sed "s/^/  $A: /"
echo "STAGE a2 on $A: adopted=$adopted retained=${retained:-0} nopurge=$nopurge boot_complete=$bootdone taken=$taken tracked=$tracked counters tracked=${cnt_tracked:-?} left=${cnt_left:-?} witness=${own:-?}/${own40:-?} (+$(el)s)"

# ---- 4. A leaves
unmount_into aurc a2 "$A"
count_file_into unclean "$OUT/win_umount_a2.txt" 'P-DEPART-UNCLEAN'
count_file_into unclean_nopurge "$OUT/win_umount_a2.txt" 'P-DEPART-UNCLEAN-SETTLE-NOPURGE'
count_file_into live_unproven "$OUT/win_umount_a2.txt" 'P226-PURGE-LIVE-UNPROVEN'
count_file_into retry_ok "$OUT/win_umount_a2.txt" 'P-DEPART-SETTLE-RETRY-OK'
count_file_into retry_failed "$OUT/win_umount_a2.txt" 'P-DEPART-SETTLE-RETRY-FAILED'
grep -aE 'P226-PURGE-LIVE-UNPROVEN|P226-SETTLE-LIVE-SKIP|P-DEPART-SETTLE-RETRY|P-DEPART-UNCLEAN|departed clean' "$OUT/win_umount_a2.txt" | sed 's/.*mxfs: //; s/ -- .*//' | cut -c1-200 | sed "s/^/  $A: /"
echo "STAGE $A's departure: umount_rc=$aurc unclean_lines=$unclean (nopurge $unclean_nopurge) live_unproven=$live_unproven retry_ok=$retry_ok retry_failed=$retry_failed (+$(el)s)"

# ---- 5. the cold check
rsx 130 "$A" "timeout 120 /src/$TREE/tools/chk_mxfs -n $ADEV > /tmp/osad_chk.txt 2>&1; echo CHK_RC=\$?; tail -5 /tmp/osad_chk.txt; rm -f /tmp/osad_chk.txt" > "$OUT/chk.txt" 2>&1
capture_require "$OUT/chk.txt" '^CHK_RC=' "the cold chk_mxfs on $A"
chk=$(field "$OUT/chk.txt" CHK_RC)

# ---- 6. the same boot's next mount
mount_try a3
remount=refused; unclean3=none; a3urc=none
if grep -qa '^NODE_PREP_OK' "$OUT/mount_a3.txt"; then
    remount=ok
    unmount_into a3urc a3 "$A"
    count_file_into unclean3 "$OUT/win_umount_a3.txt" 'P-DEPART-UNCLEAN'
fi
window_into "$OUT/win_a3.txt" "$A" 40 "$MK"
count_file_into dirty_pred "$OUT/win_a3.txt" 'P305-PR-SAME-BOOT-DIRTY-PREDECESSOR'
faults=$(cat "$OUT/win_a2.txt" "$OUT/win_umount_a2.txt" "$OUT/win_a3.txt" | grep -acE "$FAULTRX")
echo "STAGE chk_rc=${chk:-?} remount=$remount (dirty-predecessor lines $dirty_pred) remount's unmount rc=$a3urc unclean_lines=$unclean3 faults=$faults (+$(el)s)"

exposed=0
[ "$adopted" -ge 1 ] && [ "$nopurge" -ge 1 ] && [ "${retained:-0}" -ge 1 ] && [ $(( taken + tracked )) -ge 1 ] && exposed=1
summary="arm=$([ "$TRACK" = 1 ] && echo fix || echo control) exposed=$exposed adopted=$adopted retained=${retained:-0} nopurge=$nopurge taken=$taken tracked=$tracked witness=${own:-?} umount_rc=$aurc unclean_lines=$unclean live_unproven=$live_unproven retry_ok=$retry_ok retry_failed=$retry_failed chk_rc=${chk:-?} remount=$remount remount_unclean=$unclean3 faults=$faults wall=$(el)s evidence=$OUT"
if [ "$exposed" != 1 ]; then
    # no acquire met an inherited bit through a closed adopt window on a mount that adopted a dead slot
    echo "RESULT: VACUOUS label=$LABEL $summary"
    exit 3
fi
if [ "$TRACK" = 0 ]; then
    # DEMONSTRATED: the measurement of lapq_mlc2 / lapq_mlc3
    if [ "$taken" -ge 1 ] && [ "$tracked" = 0 ] && [ "$unclean_nopurge" -ge 1 ] && [ "${chk:-x}" = 8 ] && [ "$remount" = refused ]; then
        echo "RESULT: PASS label=$LABEL control=DEMONSTRATED $summary"
        exit 0
    fi
    echo "RESULT: FAIL label=$LABEL control=NOT-DEMONSTRATED $summary"
    exit 1
fi
if [ "$tracked" -ge 1 ] && [ "$taken" = 0 ] && [ "${own:-0}" = 40 ] && [ "${own40:-}" = wa40 ] && [ "$aurc" = 0 ] && [ "$unclean" = 0 ] && [ "$live_unproven" = 0 ] && [ "${chk:-x}" = 0 ] && [ "$remount" = ok ] && [ "$a3urc" = 0 ] && [ "$unclean3" = 0 ] && [ "$faults" = 0 ]; then
    echo "RESULT: PASS label=$LABEL $summary"
    exit 0
fi
echo "RESULT: FAIL label=$LABEL $summary"
exit 1
