#!/bin/bash
# retire_auth_close_lap.sh <arm 0|1> <label> — does a node whose authority
# closes while it settles a peer's retiring slot still write that slot?
#
# D-WITH-DL-HB-BEAT-THREAD-0-THE-SHIPPED-DEFAULT (CHANGELOG 0.90.138 'BEAT-SPLIT-3'):
# the authority re-check before a peer's retiring-slot compare-and-write
# (hb_retire_auth_stop) ran only under dl_hb_beat_thread=1, so with the shipped
# default the WITHDRAWN write in hb_retire_settle (and the EMPTY write in
# mxfs_disklock_retire_cas_empty) ran after a context-lock wait with nothing
# checked after it.  The fix runs it on every configuration, behind its own
# switch dl_retire_auth_recheck (default 1); this lap is its control (arm 0,
# dl_retire_auth_recheck=0) against the fix (arm 1), with dl_hb_beat_thread at
# its shipped default 0 throughout.
#
# One lap on a prepared 2-node pool cluster with SCSI-PR fencing (run it after
# `MXFS_FORCE_PREP=1 ./run.sh 2/disk/caw/direct --pool prep_cluster`, both mounted):
#   1  A (the settler) is armed: dl_retire_auth_recheck=<arm> and
#      dl_inject_retire_auth_close=1, the one-shot that closes A's authority
#      inside the settlement's context-lock hold, right before the re-check and
#      the write (no healthy rig times a closure into that wait on demand).
#   2  B (the departing node) is armed as tests/pr_unregister_fail_restamp.sh's
#      crash mode arms it: dbg_pr_unregister_fail=1 (the late unregister reports
#      NOT RETIRED and the key stays) and dbg_retire_skip_restamp=1 (no WITHDRAWN
#      re-stamp), so B's record stays RETIRE_PENDING with its key PRESENT, and B
#      unmounts cleanly.
#   3  A's monitor sees the record (P304-RETIRE-PENDING-SEEN), waits out the
#      30 s grace (MXFS_DISKLOCK_RETIRE_GRACE_MS) and goes to stamp it WITHDRAWN:
#      the injection closes A's authority there (P-DBG-RETIRE-AUTH-CLOSE,
#      P290-AUTH-CLOSED).
#   4  The grade, from A's kernel log and the platter (tools/disklock_hb_dump.py):
#      arm 0  the write is made after the closure: P304-RETIRE-EXPIRED-WITHDRAWN
#             after P-DBG-RETIRE-AUTH-CLOSE and B's slot WITHDRAWN on the platter
#             (RESULT: REPRODUCED; the control met the defect).  Neither is
#             RESULT: VACUOUS.
#      arm 1  the write is not made: P-HB-RETIRE-AUTH-STOP, no
#             P304-RETIRE-EXPIRED-WITHDRAWN or P304-RETIRE-COMPLETED-BY-PEER after
#             the closure, and B's slot still RETIRE_PENDING on the platter
#             (RESULT: PASS).  A write after the closure is RESULT: FAIL, an
#             integrity defect.
#   5  A is shut down by its own closure in both arms (that is the injection, not
#      a finding); both unmount, bounded, and the next queue line preps afresh.
# Either arm: BUG/Oops on either node is RESULT: FAIL.  Also counted on A after
# its closure, in both arms (the one thread's other post-closure steps):
# P163-WITHDRAW-SEEN, 'P236-FENCE-INTENT ', P236-FENCE-CERTIFIED, P236-RELEASE-RACE.
#
# ROUTE (third argument): withdrawn (default) is the lap above.  empty drives the
# OTHER write the re-check guards, the EMPTY compare-and-write in
# mxfs_disklock_retire_cas_empty, which rac1 never reached.  It runs on the DRBD
# pair of MXFS_GROUP (default g2; `scripts/drbd_rig.sh up` and then
# `scripts/drbd_rig.sh mxfs` must have run, so both nodes have /dev/drbd0 mounted
# on /mnt/shared), because a DRBD incarnation's clean release is its retirement:
# B unmounts cleanly with NO debug arms, its record is RETIRE_PENDING, and A's
# monitor (or settle worker) publishes it EMPTY through the DRBD clean-release
# branch of hb_retire_settle, where the injection lands with step=empty.  DRBD is
# also the attachment where nothing at the target refuses the closed node's write.
#   route witness  A's one P-DBG-RETIRE-AUTH-CLOSE says step=empty (a closure at
#                  step=withdrawn ran the other route: VACUOUS for this one).
#   arm 0  P304-RETIRE-COMPLETED-BY-PEER after the closure and B's slot EMPTY on
#          the platter: RESULT: REPRODUCED.  Neither: VACUOUS.
#   arm 1  P-HB-RETIRE-AUTH-STOP step=empty, no write after the closure, B's slot
#          still RETIRE_PENDING: RESULT: PASS.  A write: RESULT: FAIL (integrity).
# B's slot is read from the closure line's peer_slot= on both routes.
#   B HELD AFTER ITS RELEASE (empty route).  A DRBD attachment has no PR key, so
#   B completes its OWN retirement (mxfs_disklock_retire_complete_self, EMPTY)
#   right after its release CAS and flush (pal/linux/xfs_super.c, the
#   'no PR key was ever registered' branch; self_retire_ok is set for every
#   v5_noscsi attachment in dlm/v5_mount.c).  Unheld, B's slot reads
#   RETIRE_PENDING for about one flush: A's settlement races B's own write, the
#   control comes out VACUOUS when B wins, and an exposed fix lap reads B's own
#   EMPTY on the platter as A's write (a false integrity FAIL)
#   (switch_review_1113n).  So B is armed with the one-shot
#   dbg_depart_crash_cut=2 (put_super parks after the release CAS, before its
#   flush, P-DBG-DEPART-CUT) for HOLD_S, its unmount runs in the background, the
#   lap requires the park line before it waits for A, and requires that B is
#   STILL parked (no 'hold expired' line) once the platter dump is taken: a dump
#   after the hold expired is an ABORT, never graded.  B then continues: its own
#   EMPTY write lands (fix) or miscompares on A's (control), after the dump.
#
# Bound (derived): parameter writes 2 x 20 + B's unmount 70 + the injection
# (first sight within one 2 s monitor interval + the 30 s grace + one interval,
# waited 60) + the outcome 20 + platter dump 60 + two unmounts 2 x 70 + logs
# 2 x 30 = 450 s.  Empty route: parameter writes 2 x 20 + B's held unmount,
# which the park wait, the injection, the outcome, the dump and the hold check
# all run inside (park 30 + HOLD_S 100 + the rest of the departure 60, bound
# 200) + two final unmounts 2 x 70 + logs 2 x 30 = 440 s.
# Exit: 0 PASS or REPRODUCED (the arm did what its role needs), 1 FAIL,
# 2 ABORT, 3 VACUOUS.
set -u
ARM=${1:?arm 0|1}
LABEL=${2:?label}
ROUTE=${3:-withdrawn}
case "$ARM" in 0|1) ;; *) echo "RESULT: ABORT arm must be 0 or 1"; exit 2 ;; esac
case "$ROUTE" in withdrawn|empty) ;; *) echo "RESULT: ABORT route must be withdrawn or empty"; exit 2 ;; esac
if [ "$ROUTE" = withdrawn ]; then
    [ -n "${MXFS_POOL_NODES:-}" ] || { echo "RESULT: ABORT label=$LABEL no pool nodes: run it from a lap queue with '#@pool 2'"; exit 2; }
fi
cd "$(dirname "$0")/.." || exit 2
OUT=/mxfs/evidence/$(date -u +%Y%m%dT%H%M%SZ)_retauth_$LABEL
mkdir -p "$OUT" || exit 2
. tests/lib/rig.sh
MNT=/mnt/shared
# empty route: how long B parks after its release CAS, and the bound on its
# whole held unmount (park wait 30 + HOLD_S + the rest of the departure 60 +
# 10 for the ssh around it); header: B HELD AFTER ITS RELEASE
HOLD_S=100
BU_S=$((30 + HOLD_S + 60 + 10))
if [ "$ROUTE" = empty ]; then
    read -r -a NODES <<<"$(tools/mxfs_lab.sh group "${MXFS_GROUP:-g2}")"
    [ "${#NODES[@]}" = 2 ] || { echo "RESULT: ABORT label=$LABEL group ${MXFS_GROUP:-g2} is not a pair"; exit 2; }
else
    IFS=, read -r -a NODES <<<"$MXFS_POOL_NODES"
fi
[ "${#NODES[@]}" -ge 2 ] || { echo "RESULT: ABORT label=$LABEL needs two nodes (${MXFS_POOL_NODES:-})"; exit 2; }
A=${NODES[0]}; B=${NODES[1]}
MARK="RETAUTH-$LABEL-$$"
KF=/root/retauth.$LABEL.$$.kmsg
P=/sys/module/mxfs/parameters
s0=$(date +%s); el() { echo $(( $(date +%s) - s0 )); }
echo "RETAUTH start $(date -u +%FT%TZ) label=$LABEL arm=$ARM route=$ROUTE A(settler)=$A B(departing)=$B out=$OUT"
for n in "$A" "$B"; do kmsg_follow_start "$n" "$MARK" "$KF"; done
measure "$A" 20 "$OUT/dev.txt" '^DEV=/dev/' "the device on $A" \
    "awk '\$2==\"$MNT\" && \$3==\"mxfs\" {print \"DEV=\" \$1}' /proc/mounts"
DEV=$(grep -a '^DEV=' "$OUT/dev.txt" | head -1); DEV=${DEV#DEV=}
if [ "$ROUTE" = empty ]; then
    # the DRBD clean-release branch needs both sides on DRBD, mounted
    measure "$B" 20 "$OUT/dev_B.txt" '^DEV=/dev/' "the device on $B" \
        "awk '\$2==\"$MNT\" && \$3==\"mxfs\" {print \"DEV=\" \$1}' /proc/mounts"
    DEVB=$(grep -a '^DEV=' "$OUT/dev_B.txt" | head -1); DEVB=${DEVB#DEV=}
    [ "$DEV" = /dev/drbd0 ] && [ "$DEVB" = /dev/drbd0 ] || { echo "RESULT: ABORT label=$LABEL stage=drbd (A=${DEV:-none} B=${DEVB:-none}; run scripts/drbd_rig.sh mxfs first) evidence=$OUT"; exit 2; }
fi
# the module the queue pinned (tests/lap_queue.sh exports MXFS_KO), else the tree's
SV=$(modinfo -F srcversion "${MXFS_KO:-./mxfs.ko}")

timed() { # <node> <bound> <file> <what> <cmd>
    measure "$1" "$2" "$3" '^RC=[0-9]+ MS=[0-9]+$' "$4" \
        "s=\$(date +%s%N); $5; rc=\$?; echo RC=\$rc MS=\$(( (\$(date +%s%N) - s) / 1000000 ))"
}
rcms() { grep -a '^RC=' "$1" | tail -1; }
since_mark() { # <node> <pattern>: matches in the follower from this lap's mark on
    rs 15 "$1" "sed -n '/$MARK/,\$p' $KF | grep -ac '$2'" | tr -dc '0-9'
}

# 1  arm A: the switch under test, the beat split at its default, the injection
measure "$A" 20 "$OUT/arm_A.txt" '^ARMED ' "the parameters on $A" \
    "echo $ARM > $P/dl_retire_auth_recheck && echo 1 > $P/dl_inject_retire_auth_close && echo ARMED sv=\$(cat /sys/module/mxfs/srcversion) recheck=\$(cat $P/dl_retire_auth_recheck) inject=\$(cat $P/dl_inject_retire_auth_close) beat_thread=\$(cat $P/dl_hb_beat_thread)"
armA=$(grep -a '^ARMED ' "$OUT/arm_A.txt" | tail -1)
echo "  $A $armA"
[[ "$armA" == *"sv=$SV "* ]] || { echo "RESULT: ABORT label=$LABEL stage=build ($A does not run the tree's $SV) evidence=$OUT"; exit 2; }
[[ "$armA" == *" recheck=$ARM inject=1 beat_thread=0"* ]] || { echo "RESULT: ABORT label=$LABEL stage=arm-A (switch, injection or beat_thread not as the arm needs) evidence=$OUT"; exit 2; }
# 2  arm B (withdrawn route only; on the empty route B departs as it always
#    does, and the debug arms read back 0) and depart
if [ "$ROUTE" = withdrawn ]; then
    measure "$B" 20 "$OUT/arm_B.txt" '^ARMED ' "the parameters on $B" \
        "echo 1 > $P/dbg_pr_unregister_fail && echo 1 > $P/dbg_retire_skip_restamp && echo ARMED unreg_fail=\$(cat $P/dbg_pr_unregister_fail) skip_restamp=\$(cat $P/dbg_retire_skip_restamp)"
    want_b="unreg_fail=1 skip_restamp=1"
else
    # the hold after the release CAS (header: B HELD AFTER ITS RELEASE)
    measure "$B" 20 "$OUT/arm_B.txt" '^ARMED ' "the parameters on $B" \
        "echo $((HOLD_S * 1000)) > $P/dbg_depart_crash_hold_ms && echo 2 > $P/dbg_depart_crash_cut && echo ARMED unreg_fail=\$(cat $P/dbg_pr_unregister_fail) skip_restamp=\$(cat $P/dbg_retire_skip_restamp) cut=\$(cat $P/dbg_depart_crash_cut) hold_ms=\$(cat $P/dbg_depart_crash_hold_ms)"
    want_b="unreg_fail=0 skip_restamp=0 cut=2 hold_ms=$((HOLD_S * 1000))"
fi
armB=$(grep -a '^ARMED ' "$OUT/arm_B.txt" | tail -1)
echo "  $B $armB"
if [[ "$armB" != *"$want_b"* ]]; then
    # never leave the one-shot park armed for a later unmount
    [ "$ROUTE" = empty ] && rs 20 "$B" "echo 0 > $P/dbg_depart_crash_cut" > /dev/null
    echo "RESULT: ABORT label=$LABEL stage=arm-B (want $want_b) evidence=$OUT"; exit 2
fi
if [ "$ROUTE" = withdrawn ]; then
    timed "$B" 70 "$OUT/umount_B.txt" "the departure of $B" "timeout 60 umount $MNT"
    echo "  $B departure: $(rcms "$OUT/umount_B.txt")"
    grep -aq '^RC=0 ' "$OUT/umount_B.txt" || { echo "RESULT: ABORT label=$LABEL stage=depart ($B did not unmount) evidence=$OUT"; exit 2; }
else
    # B's unmount parks for HOLD_S after its release CAS: run it in the
    # background (rsx, not measure, so no exit happens in the subshell) and
    # join it after the platter dump
    rsx "$BU_S" "$B" "s=\$(date +%s%N); timeout $((BU_S - 10)) umount $MNT; rc=\$?; echo RC=\$rc MS=\$(( (\$(date +%s%N) - s) / 1000000 ))" > "$OUT/umount_B.txt" &
    bpid=$!
    join_b() { wait "$bpid"; capture_require "$OUT/umount_B.txt" '^RC=[0-9]+ MS=[0-9]+$' "the held departure of $B"; }
    t0=$(date +%s); parked=none
    while [ $(( $(date +%s) - t0 )) -lt 30 ]; do
        c=$(since_mark "$B" 'P-DBG-DEPART-CUT cut=2 phase=after-cas-before-flush -- parking')
        [ "${c:-0}" -ge 1 ] 2>/dev/null && { parked=$(( $(date +%s) - t0 ))s; break; }
        sleep 1
    done
    echo "  $B parked after its release CAS after: ${parked}"
    [ "$parked" != none ] || { join_b; echo "RESULT: ABORT label=$LABEL stage=park ($B printed no P-DBG-DEPART-CUT cut=2 within 30 s; departure $(rcms "$OUT/umount_B.txt")) evidence=$OUT"; exit 2; }
fi

# 3  the injection on A: first sight, the grace, the WITHDRAWN step
t0=$(date +%s); inj=none
while [ $(( $(date +%s) - t0 )) -lt 60 ]; do
    c=$(since_mark "$A" 'P-DBG-RETIRE-AUTH-CLOSE')
    [ "${c:-0}" -ge 1 ] 2>/dev/null && { inj=$(( $(date +%s) - t0 )); break; }
    sleep 2
done
echo "  injection on $A after B's departure: ${inj}"
# the outcome: the write or its refusal, within one monitor interval of the closure
t1=$(date +%s)
while [ "$inj" != none ] && [ $(( $(date +%s) - t1 )) -lt 20 ]; do
    w=$(since_mark "$A" 'P304-RETIRE-EXPIRED-WITHDRAWN\|P304-RETIRE-COMPLETED-BY-PEER\|P-HB-RETIRE-AUTH-STOP\|P304-RETIRE-EXPIRE-WRITEFAIL')
    [ "${w:-0}" -ge 1 ] 2>/dev/null && break
    sleep 2
done

# 4  the platter: B's slot as A's settlement left it
measure "$A" 60 "$OUT/hb_after.txt" '^slot +[0-9]+ magic=' "the platter dump on $A" \
    "python3 /src/mxfs/tools/disklock_hb_dump.py $DEV"
if [ "$ROUTE" = empty ]; then
    # B must still have been parked when the dump was taken, or the platter may
    # hold B's own EMPTY write; checked after the dump, so a park that ended
    # during it is caught too
    exp=$(since_mark "$B" 'P-DBG-DEPART-CUT cut=2 phase=after-cas-before-flush -- hold expired')
    join_b
    echo "  $B held departure: $(rcms "$OUT/umount_B.txt") hold_expired_before_dump_end=${exp:-?}"
    [ "$exp" = 0 ] || { echo "RESULT: ABORT label=$LABEL stage=hold ($B's park ended before the platter dump did, or could not be read: expired=${exp:-none}) evidence=$OUT"; exit 2; }
    grep -aq '^RC=0 ' "$OUT/umount_B.txt" || { echo "RESULT: ABORT label=$LABEL stage=depart ($B did not unmount) evidence=$OUT"; exit 2; }
fi

# 5  both down, bounded (A's mount is shut down by its own closure)
for n in "$A" "$B"; do
    timed "$n" 70 "$OUT/umount_end_$n.txt" "the final unmount on $n" "grep -q ' $MNT mxfs ' /proc/mounts && timeout 60 umount $MNT; true"
done
for n in "$A" "$B"; do
    window_into "$OUT/kmsg_$n.txt" "$n" 30 "$MARK" "$KF"
    rs 20 "$n" "kill \$(cat $KF.pid) 2>/dev/null; rm -f $KF $KF.pid" > /dev/null
done

# grading, from the windows
KA="$OUT/kmsg_$A.txt"; KB="$OUT/kmsg_$B.txt"
count_file_into rel "$KB" 'P304-RETIRE-PENDING-RELEASED'
count_file_into p301 "$KB" 'P301-DEPARTURE-INCOMPLETE'
count_file_into skip "$KB" 'P-DBG-RETIRE-SKIP-RESTAMP'
count_file_into seen "$KA" 'P304-RETIRE-PENDING-SEEN'
count_file_into injn "$KA" 'P-DBG-RETIRE-AUTH-CLOSE'
count_file_into fault "$OUT/kmsg_$A.txt" 'BUG:\|Oops\|general protection'
count_file_into faultb "$OUT/kmsg_$B.txt" 'BUG:\|Oops\|general protection'
echo "  B: RELEASED=$rel P301=$p301 skip_restamp=$skip   A: RETIRE-PENDING-SEEN=$seen inject=$injn faults=$fault/$faultb"
# everything on A from the injection line on
sed -n '/P-DBG-RETIRE-AUTH-CLOSE/,$p' "$KA" > "$OUT/A_after_close.txt"
count_file_into closed "$OUT/A_after_close.txt" 'P290-AUTH-CLOSED'
count_file_into wrote "$OUT/A_after_close.txt" 'P304-RETIRE-EXPIRED-WITHDRAWN\|P304-RETIRE-COMPLETED-BY-PEER'
count_file_into stopped "$OUT/A_after_close.txt" 'P-HB-RETIRE-AUTH-STOP'
count_file_into wfail "$OUT/A_after_close.txt" 'P304-RETIRE-EXPIRE-WRITEFAIL'
count_file_into post "$OUT/A_after_close.txt" "P163-WITHDRAW-SEEN\|P236-FENCE-INTENT \|P236-FENCE-CERTIFIED\|P236-RELEASE-RACE"
grep -a 'P-DBG-RETIRE-AUTH-CLOSE' "$KA" | head -1 | sed 's/^/  /'
# the route the closure landed in, and B's slot, from the closure line itself
STEP=$(grep -a 'P-DBG-RETIRE-AUTH-CLOSE' "$KA" | head -1 | sed -n 's/.* step=\([a-z]*\).*/\1/p')
BSLOT=$(grep -a 'P-DBG-RETIRE-AUTH-CLOSE' "$KA" | head -1 | sed -n 's/.* peer_slot=\([0-9]*\).*/\1/p')
[ -n "$BSLOT" ] || BSLOT=$(grep -a 'P304-RETIRE-PENDING-SEEN' "$KA" | head -1 | sed -n 's/.*P304-RETIRE-PENDING-SEEN slot=\([0-9]*\).*/\1/p')
BFLAGS=$(awk -v s="${BSLOT:--1}" '$1=="slot" && $2==s {for (i=3;i<=NF;i++) if ($i ~ /^flags=/) {sub(/^flags=/,"",$i); print $i}}' "$OUT/hb_after.txt" | head -1)
echo "  A after its closure: AUTH-CLOSED=$closed wrote=$wrote retire_auth_stop=$stopped writefail=$wfail other_post_closure=$post step=${STEP:-?}   platter: B slot=${BSLOT:-?} flags=${BFLAGS:-?}"

[ "$fault" = 0 ] && [ "$faultb" = 0 ] || { echo "RESULT: FAIL label=$LABEL arm=$ARM route=$ROUTE kernel fault (A=$fault B=$faultb) wall=$(el)s evidence=$OUT"; exit 1; }
if [ "$ROUTE" = withdrawn ]; then
    [ "$rel" -ge 1 ] && [ "$p301" -ge 1 ] && [ "$skip" -ge 1 ] || { echo "RESULT: ABORT label=$LABEL arm=$ARM stage=departure (B's record not left RETIRE_PENDING with its key: RELEASED=$rel P301=$p301 skip=$skip) evidence=$OUT"; exit 2; }
    [ "$seen" -ge 1 ] && [ "$injn" = 1 ] && [ "$closed" -ge 1 ] || { echo "RESULT: VACUOUS label=$LABEL arm=$ARM the injection did not land in a settlement (seen=$seen inject=$injn closed=$closed) wall=$(el)s evidence=$OUT"; exit 3; }
    WANT_FLAGS=WITHDRAWN
else
    [ "$injn" = 1 ] && [ "$closed" -ge 1 ] && [ "$STEP" = empty ] || { echo "RESULT: VACUOUS label=$LABEL arm=$ARM route=empty the injection did not land in the EMPTY write (inject=$injn closed=$closed step=${STEP:-none}) wall=$(el)s evidence=$OUT"; exit 3; }
    WANT_FLAGS=EMPTY
fi
if [ "$ARM" = 0 ]; then
    if [ "$wrote" -ge 1 ] && [ "$BFLAGS" = "$WANT_FLAGS" ]; then
        echo "RESULT: REPRODUCED label=$LABEL arm=0 route=$ROUTE the retiring slot was written $WANT_FLAGS after this node's authority closed (wrote=$wrote platter=$BFLAGS post_closure=$post) wall=$(el)s evidence=$OUT"; exit 0
    fi
    echo "RESULT: VACUOUS label=$LABEL arm=0 the control did not write after the closure (wrote=$wrote platter=${BFLAGS:-?} stop=$stopped) wall=$(el)s evidence=$OUT"; exit 3
fi
if [ "$wrote" -ge 1 ] || [ "$BFLAGS" = WITHDRAWN ] || [ "$BFLAGS" = EMPTY ]; then
    echo "RESULT: FAIL label=$LABEL arm=1 INTEGRITY: a retiring-slot write after the closure (wrote=$wrote platter=${BFLAGS:-?}) wall=$(el)s evidence=$OUT"; exit 1
fi
if [ "$stopped" -ge 1 ] && [ "$BFLAGS" = RETIRE_PENDING ]; then
    echo "RESULT: PASS label=$LABEL arm=1 the re-check stopped the write (retire_auth_stop=$stopped platter=$BFLAGS post_closure=$post) wall=$(el)s evidence=$OUT"; exit 0
fi
echo "RESULT: FAIL label=$LABEL arm=1 no write, but no P-HB-RETIRE-AUTH-STOP or the slot not RETIRE_PENDING (stop=$stopped platter=${BFLAGS:-?} writefail=$wfail) wall=$(el)s evidence=$OUT"; exit 1
