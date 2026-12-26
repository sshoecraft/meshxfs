#!/bin/bash
# tests/sus_strand_lap.sh <configuration>
#
# A directed reproducer of the strand D-2TCP-SOAK-UNLINK-OF-A-SHARED-NAME-STALLED-31S-NO-PEER-DEATH's hypothesis
# H-SUS3 names, so its fix (ilock_owner_writer_only) is tested on the cause instead of waiting for the soak to meet
# it (2 stalls in ~16 soak laps).  H-SUS3: a rename refused in its set acquire on a dead incarnation cancels its
# transaction; the trans-free punt reads a stale reader stamp on the inode's ILOCK as 'this task holds the ILOCK
# exclusive' and retains a demoter claim no unlock will end; the same thread's later lookups keep re-stamping the
# field, so the reclaim sweep never takes the claim back; the claim keeps the relmark wait's give-back from running,
# the in-flight EX acquire holds the release busy for its 3 x 10 s ladder, and the peer's operation on the name
# waits ~30 s.
#
# One round (the pool's two nodes A and B, a fresh prep at <configuration>, both kernel logs followed from a mark):
#   1 B creates <dir>/x<r> on a number X that B itself can re-create (tests/sus_strand_node.py mkreuse: create a
#     scratch file, free it, re-create with the steer; the hit becomes x<r>) -- an AG B owns; A creates x<r>.src.
#     (Steps 2-4 below were written for an earlier shape; where they disagree, the round's code is current: B, not
#     A, re-creates X, in <dir>.re, and B's timed unlink is of <dir>.re/x<r>.)
#   2 A arms dbg_rename_setlock_inject=1 with dbg_rename_setlock_pause_ms=PAUSE_MS; one thread on A
#     (tests/sus_strand_node.py renamer) stats x<r> -- a shared ILOCK, which leaves that task's reader stamp on X's
#     rwsem -- then renames x<r>.src over x<r> (held PAUSE_MS before its first set acquire by the injector), then
#     stats x<r> every 20 ms for LOOK_S s.
#   3 During the hold, B unlinks x<r> and syncs (its inactivation frees X), then a SECOND process on A creates
#     files until one reuses inode number X (at most 128), naming it x<r>: A's renamer still holds the old X, now a
#     dead incarnation of a number a live file holds.  Only A can re-create X: MXFS allocates inodes only in AGs
#     the node owns (xfs/libxfs/xfs_ialloc.c xfs_dialloc's strict partition), so a reuse by B never happens
#     (measured: lapq_sss1 line 2, 64 creates on B per round, reuse=0 in every round).
#   4 After the hold has ended (A's rename met the dead member), B unlinks x<r>, timed: the peer's operation on the
#     name.  A's lookups are still running.
#   RELPAUSE_MS > 0 (H-SUS4, the record's 2026-11-09 evening entries): the injector's second hold, on the member
#     found dead, is switched off (dbg_rename_setlock_dead_hold=0); it was the whole of sss4's ~18 s peer wait, in
#     both arms.  Instead, the dead copy's own release on A (the rename's refusal drops X) is held at release stage 5,
#     RELEASING with its clean-release marker written (dbg_rel_pause_ino=X, _stage=5, _ms=RELPAUSE_MS,
#     dbg_rel_pause_stale_only=1 so X's earlier live releases pass, dbg_rel_pause_trample=1 so a local acquire then
#     reaches the lock manager inside the window), and the revocation the poisoning queued, a cluster EX acquire of
#     X, is delayed REVOKE_DELAY_MS (dbg_revoke_delay_ino=X) so it lands inside that hold, where it is answered with
#     A's own released tenure and waits in the relmark wait.  That is irs2's in-flight acquire.  At
#     ilock_owner_writer_only=0 the rename's stale-reader-stamp punt keeps a demoter claim that blocks the wait's
#     give-back; at 1 it does not.  All of it is TEST ONLY and disarmed after every round.
#   DEADHOLD_MS > 0 (with RELPAUSE_MS; v5, the record's entry after lapq_sssc7's grading): lapq_sssc7 reached the
#     revocation half and lost the punt half -- with no dead-member hold A dropped X before any request of B's for X
#     arrived (P-RENAME-SETLOCK-DEAD asked=0), so nothing was deferred onto the rename's transaction and no punt
#     happened; and A mastered X in every round, so A's acquire was answered with the same generation and the
#     paused release retired it (outcome=released).  This mode keeps both links: (a) B's x<r> is a number B itself
#     masters (mkreuse refuses numbers whose dbg_ialloc_want_master_self on B is not 1), so A's acquire is answered
#     by a remote re-affirm, as in lapq_irs2 where B was the master and A's release was refused stale; (b) the
#     injector holds the dead member DEADHOLD_MS (dbg_rename_setlock_dead_hold=DEADHOLD_MS) and B's timed unlink is
#     launched inside that hold, so the drop finds B's BAST pending (asked=1) and the release goes through the
#     trans-free punt; (c) the revocation's delay, counted from the poisoning at the hold's start, must end after
#     the hold and inside the punted release's pause: DEADHOLD_MS < REVOKE_DELAY_MS < DEADHOLD_MS + RELPAUSE_MS.
#     B's unlink then contains up to DEADHOLD_MS of the test-only hold, so a round STALLED only when B's unlink
#     took STALL_S + DEADHOLD_MS or more (the whole hold subtracted, conservatively).
#   OVERLAP_MS > 0 (with DEADHOLD_MS; D-ILOCK-PUNT-OVERLAPPING-READER-CLAIM-NEVER-CLEARED): at ilock_owner_writer_only=1
#     the stale-stamp punt above no longer happens -- the renamer's reader stamp is on an rwsem nobody holds.  This mode
#     makes another reader hold it at the decision: each round arms the TEST-ONLY one-shot dbg_ilock_overlap_ino=X
#     (dbg_ilock_overlap_ms=OVERLAP_MS), so the next trans-free drain of X on A first has a helper thread hold X's ILOCK
#     shared OVERLAP_MS and the draining task take and release a share (P-ILOCK-OVERLAP-INJECT ok=1): the stamp names
#     the renamer, another reader holds, the renamer holds nothing.  P-PUNT-DECIDE then prints what the decision read
#     and whether it punted (claim kept) or drained inline (claim cleared).  The arm under test is
#     ilock_owner_holder_record (1: the holder record overrules that stamp; 0: the control, the stamp names the
#     renamer and the punt keeps its claim).  A round is EXPOSED in this mode only when, besides P-RENAME-SETLOCK-DEAD
#     ino=X, A logged P-ILOCK-OVERLAP-INJECT ino=X ok=1 and a P-PUNT-DECIDE ino=X with overlap=1 (the forced state was
#     what the decision read).
# ROUNDS rounds, each on a fresh name.  The arm is whatever ilock_owner_writer_only (and ilock_owner_holder_record)
# the prep loaded (MXFS_EXTRA_MODARGS through run.sh); the lap reads them back and prints them.
#
# Prints SUS_/NCL_ lines and one verdict:
#   a round is EXPOSED when B's reincarnation reused X (reuse=1) AND A's rename failed (rc ESTALE: the set acquire
#     took a dead member, P-RENAME-SETLOCK-DEAD).  Rounds without reuse are vacuous: recorded, graded nowhere.
#   a round STALLED when B's unlink took STALL_S (data/release_policy.json stall_limit_s) or more, or did not
#     return inside STALL_S + 30 s.
#   RESULT: PASS      at least one exposed round, no exposed round stalled, no fault line (BUG, Oops, hung task,
#                     blocked task, shutdown, corruption) in either kernel log.
#   RESULT: FAIL      an exposed round stalled, or a fault line.
#   RESULT: INVALID   no exposed round (the lap did not reach the cause), or a setup step failed.
# Also counted from both kernel logs after the mark (recorded, graded by the queue's READ): P152-TRANSDRAIN-PUNT
# with reader_stamp=1, P-ACQ-RELMARK-WAIT outcome=bound (and with d1/d2 set), P34-ACQ-SLOW over 20 s,
# P-RENAME-SETLOCK-DEAD; and both nodes' ilock_owner_punt_reader_n / ilock_owner_reclaim_reader_n.
#
# Bound for a lap queue line (derived): prep 300 s + setup 60 s + ROUNDS x (create/cache 20 + PAUSE_MS + reincarnate
# 30 + unlink STALL_S+30 + LOOK_S + 20) + logs 60 s.  ROUNDS=6 PAUSE_MS=4000 LOOK_S=45 STALL_S=30: 300 + 60 +
# 6 x 179 + 60 = 1494 s, written 1500.
set -u
CONFIG=${1:-}
[ -n "$CONFIG" ] || { echo "RESULT: INVALID usage: $0 <configuration> (its two nodes are the pool's, MXFS_POOL_NODES)"; exit 2; }
[ -n "${MXFS_POOL_NODES:-}" ] || { echo "RESULT: INVALID no pool nodes: run it from a lap queue with '#@pool 2' (tests/lap_queue.sh)"; exit 2; }
cd "$(dirname "$0")/.." || exit 2
IFS=, read -r A B extra <<<"$MXFS_POOL_NODES"
[ -n "$A" ] && [ -n "$B" ] && [ -z "${extra:-}" ] || { echo "RESULT: INVALID the pool handed [$MXFS_POOL_NODES], not two nodes"; exit 2; }
AA=$(tools/mxfs_lab.sh addr "$A") && BA=$(tools/mxfs_lab.sh addr "$B") || { echo "RESULT: INVALID no address for $A or $B"; exit 2; }
eval "$(python3 tools/configuration.py shell "$CONFIG")" || { echo "RESULT: INVALID not a configuration: $CONFIG"; exit 2; }
[ "$CFG_NODES" = 2 ] || { echo "RESULT: INVALID $CONFIG is not a 2-node configuration"; exit 2; }
ROUNDS=${ROUNDS:-6}; PAUSE_MS=${PAUSE_MS:-4000}; LOOK_S=${LOOK_S:-45}
RELPAUSE_MS=${RELPAUSE_MS:-0}; REVOKE_DELAY_MS=${REVOKE_DELAY_MS:-200}; DEADHOLD_MS=${DEADHOLD_MS:-0}
OVERLAP_MS=${OVERLAP_MS:-0}
for v in ROUNDS PAUSE_MS LOOK_S; do
    case ${!v} in ''|*[!0-9]*|0) echo "RESULT: INVALID $v must be a positive whole number: ${!v}"; exit 2 ;; esac
done
for v in RELPAUSE_MS REVOKE_DELAY_MS DEADHOLD_MS OVERLAP_MS; do
    case ${!v} in ''|*[!0-9]*) echo "RESULT: INVALID $v must be a whole number: ${!v}"; exit 2 ;; esac
done
[ "$OVERLAP_MS" = 0 ] || [ "$DEADHOLD_MS" -gt 0 ] || { echo "RESULT: INVALID OVERLAP_MS needs DEADHOLD_MS > 0 (the shape whose release goes through the trans-free drain)"; exit 2; }
if [ "$DEADHOLD_MS" -gt 0 ]; then
    [ "$RELPAUSE_MS" -gt 0 ] || { echo "RESULT: INVALID DEADHOLD_MS needs RELPAUSE_MS > 0"; exit 2; }
    # 1 is the knob's 'hold for the whole pause'; a length must be above it
    [ "$DEADHOLD_MS" -gt 1 ] || { echo "RESULT: INVALID DEADHOLD_MS must be above 1 ms"; exit 2; }
    [ "$REVOKE_DELAY_MS" -gt "$DEADHOLD_MS" ] && [ "$REVOKE_DELAY_MS" -lt $(( DEADHOLD_MS + RELPAUSE_MS )) ] || { echo "RESULT: INVALID REVOKE_DELAY_MS ($REVOKE_DELAY_MS) must fall after the dead hold ($DEADHOLD_MS) and inside the held release (before $(( DEADHOLD_MS + RELPAUSE_MS )))"; exit 2; }
else
    [ "$RELPAUSE_MS" = 0 ] || [ "$REVOKE_DELAY_MS" -lt "$RELPAUSE_MS" ] || { echo "RESULT: INVALID REVOKE_DELAY_MS ($REVOKE_DELAY_MS) must be shorter than RELPAUSE_MS ($RELPAUSE_MS): the revocation has to land inside the held release"; exit 2; }
fi
# The hold must cover the reincarnation: B's unlink+sync, then A's steered creates retried until the peer's hold on
# the freed number is released (a peer-held number cools 500-1000 ms a probe).  Measured with a 4 s hold
# (lapq_sss2 line 2): the one steered create missed and A's rename resumed on a live target.  Floor 20 s.
HOLD_MIN_MS=20000
[ "$PAUSE_MS" -ge "$HOLD_MIN_MS" ] || PAUSE_MS=$HOLD_MIN_MS
STALL_S=$(python3 -c "import json; print(json.load(open('data/release_policy.json'))['stall_limit_s'])") \
    || { echo "RESULT: INVALID no stall_limit_s in data/release_policy.json"; exit 2; }
MNT=${MXFS_MNT:-/mnt/shared}
SSH=tools/mxfs_sshpass.sh
NODEPY="python3 /src/mxfs/tests/sus_strand_node.py"
P=/sys/module/mxfs/parameters
stamp=$(date -u +%Y%m%dT%H%M%SZ)
EV="/mxfs/evidence/sus_strand/${stamp}_${CONFIG//\//-}_${A}-${B}"
mkdir -p "$EV" || { echo "RESULT: INVALID cannot make $EV"; exit 2; }
MARK="SUSL-$stamp-$$"
KL=/root/susl_$stamp.kmsg
DIR="$MNT/susl_$stamp"
echo "NCL_LAP_START config=$CONFIG rounds=$ROUNDS pause_ms=$PAUSE_MS relpause_ms=$RELPAUSE_MS revoke_delay_ms=$REVOKE_DELAY_MS deadhold_ms=$DEADHOLD_MS overlap_ms=$OVERLAP_MS look_s=$LOOK_S stall_s=$STALL_S A=$A B=$B modargs='${MXFS_EXTRA_MODARGS:-}' evidence=$EV $(date -u +%FT%TZ)"

rcmd() {  # <addr> <seconds> <outfile> <command>: one remote command, its capture kept
    timeout "$2" "$SSH" "$1" "$4" < /dev/null > "$3" 2>&1
}
sus() {  # <file>: the node helper's own lines
    grep -a '^SUS_' "$1" | tr '\n' ' ' | sed 's/ $//'
}
val() {  # <file> <tag> <key>: one value from the node helper's line <tag>
    grep -a "^SUS_$2 " "$1" | tail -1 | tr ' ' '\n' | awk -F= -v k="$3" '$1 == k { print $2 }'
}

MXFS_FORCE_PREP=1 ./run.sh "$CONFIG" --pool prep_cluster < /dev/null > "$EV/prep.log" 2>&1
prep_rc=$?
tail -2 "$EV/prep.log"
[ "$prep_rc" = 0 ] || { echo "RESULT: INVALID prep failed (rc=$prep_rc)"; exit 3; }

CTRS="ilock_owner_writer_only ilock_owner_punt_reader_n ilock_owner_reclaim_reader_n ailstuck_probe ilock_owner_holder_record ilock_owner_punt_overlap_n ilock_owner_reclaim_overlap_n dbg_ilock_overlap_n"
for n in A B; do
    if [ $n = A ]; then addr=$AA; else addr=$BA; fi
    rcmd "$addr" 20 "$EV/follow_$n.txt" "rm -f $KL $KL.pid; nohup setsid sh -c 'echo \$\$ > $KL.pid; exec cat /dev/kmsg > $KL' > /dev/null 2>&1 < /dev/null & sleep 1; echo NCL_FOLLOW pid=\$(cat $KL.pid 2>/dev/null)"
    grep -aq '^NCL_FOLLOW pid=[0-9]' "$EV/follow_$n.txt" || { echo "RESULT: INVALID no kernel-log follower on $n"; exit 4; }
    rcmd "$addr" 20 "$EV/pre_$n.txt" "echo '$MARK' > /dev/kmsg; echo NCL_DEV=\$(findmnt -n -o SOURCE $MNT) srcversion=\$(cat /sys/module/mxfs/srcversion); for k in $CTRS dbg_rename_setlock_inject dbg_rename_setlock_pause_ms dbg_ialloc_want_ino dbg_rename_setlock_dead_hold dbg_rel_pause_stale_only dbg_revoke_delay_ino dbg_ialloc_want_master_self; do echo NCL_PRE \$k=\$(cat $P/\$k 2>/dev/null || echo absent); done"
    grep -aq '^NCL_DEV=/' "$EV/pre_$n.txt" || { echo "RESULT: INVALID $n had no mount after the prep"; exit 4; }
    if [ "$RELPAUSE_MS" -gt 0 ]; then
        for k in dbg_rename_setlock_dead_hold dbg_rel_pause_stale_only dbg_revoke_delay_ino; do
            grep -aq "NCL_PRE $k=absent" "$EV/pre_$n.txt" && { echo "RESULT: INVALID $n's module has no $k (RELPAUSE_MS needs it)"; exit 4; }
        done
    fi
    if [ "$DEADHOLD_MS" -gt 0 ]; then
        grep -aq "NCL_PRE dbg_ialloc_want_master_self=absent" "$EV/pre_$n.txt" && { echo "RESULT: INVALID $n's module has no dbg_ialloc_want_master_self (DEADHOLD_MS needs it)"; exit 4; }
    fi
    if [ "$OVERLAP_MS" -gt 0 ]; then
        for k in dbg_ilock_overlap_n ilock_owner_holder_record; do
            grep -aq "NCL_PRE $k=absent" "$EV/pre_$n.txt" && { echo "RESULT: INVALID $n's module has no $k (OVERLAP_MS needs it)"; exit 4; }
        done
    fi
    grep -aq 'NCL_PRE dbg_rename_setlock_inject=absent' "$EV/pre_$n.txt" && { echo "RESULT: INVALID $n's module has no dbg_rename_setlock_inject"; exit 4; }
    grep -aq 'NCL_PRE dbg_ialloc_want_ino=absent' "$EV/pre_$n.txt" && { echo "RESULT: INVALID $n's module has no dbg_ialloc_want_ino"; exit 4; }
done
ARM=$(grep -a '^NCL_PRE ilock_owner_writer_only=' "$EV/pre_A.txt" | cut -d= -f2)
echo "NCL_ARM ilock_owner_writer_only=$ARM (A) $(grep -a '^NCL_PRE ilock_owner_writer_only=' "$EV/pre_B.txt" | cut -d= -f2) (B)"
ARM_REC=$(grep -a '^NCL_PRE ilock_owner_holder_record=' "$EV/pre_A.txt" | cut -d= -f2)
echo "NCL_ARM ilock_owner_holder_record=$ARM_REC (A) $(grep -a '^NCL_PRE ilock_owner_holder_record=' "$EV/pre_B.txt" | cut -d= -f2) (B)"
# DIR2 takes the reincarnated number: A's held rename keeps DIR's VFS lock through its hold (lock_rename comes
# before the set acquire the injector holds), so a create in DIR waits the whole hold out (measured: lapq_sss2
# line 3, a steered create in DIR took 39 s behind a 20 s hold).  The chain needs X's number reused, not its name.
DIR2="$DIR.re"
rcmd "$AA" 20 "$EV/mkdir.txt" "mkdir -p $DIR $DIR2 && echo NCL_DIR ok" ; grep -aq NCL_DIR "$EV/mkdir.txt" || { echo "RESULT: INVALID cannot make $DIR / $DIR2"; exit 4; }

exposed=0; stalled=0; vacuous=0
for r in $(seq 1 "$ROUNDS"); do
    nm="x$r"; R="$EV/r$r"
    # B creates x<r> on a number B itself can re-create (calibrated: create, free, re-create with the steer), i.e. in
    # an AG B owns -- MXFS allocates inodes only in AGs the node owns, so only the owner can reincarnate a number
    # (measured: lapq_sss3 line 2, A's 16 steered tries a round at a number in an AG A did not own, 0 hits).
    # DEADHOLD mode: only a number B masters (each refused hit is kept, so the next calibration lands elsewhere;
    # a page's master is a hash, about half the numbers)
    if [ "$DEADHOLD_MS" -gt 0 ]; then mk_tries=10; mk_master=1; else mk_tries=4; mk_master=0; fi
    rcmd "$BA" $(( mk_tries * 20 + 30 )) "$R.mk.txt" "$NODEPY mkreuse $DIR $nm $mk_tries $P/dbg_ialloc_want_ino 15 $mk_master; echo 0 > $P/dbg_ialloc_want_ino"
    X=$(val "$R.mk.txt" MKREUSE ino)
    [ -n "$X" ] && [ "$X" != 0 ] || { echo "SUS_ROUND r=$r SETUP_FAIL mkreuse: $(grep -a '^SUS_' "$R.mk.txt" | tail -1)"; vacuous=$((vacuous + 1)); continue; }
    rcmd "$AA" 20 "$R.src.txt" "$NODEPY mksrc $DIR $nm"
    rcmd "$AA" 20 "$R.arm.txt" "echo $PAUSE_MS > $P/dbg_rename_setlock_pause_ms && echo 1 > $P/dbg_rename_setlock_inject && echo NCL_ARMED \$(cat $P/dbg_rename_setlock_inject) \$(cat $P/dbg_rename_setlock_pause_ms)"
    grep -aq "^NCL_ARMED 1 $PAUSE_MS" "$R.arm.txt" || { echo "SUS_ROUND r=$r SETUP_FAIL arm: $(tail -1 "$R.arm.txt")"; vacuous=$((vacuous + 1)); continue; }
    if [ "$RELPAUSE_MS" -gt 0 ]; then
        rcmd "$AA" 20 "$R.armrel.txt" "echo $DEADHOLD_MS > $P/dbg_rename_setlock_dead_hold && echo 1 > $P/dbg_rel_pause_stale_only && echo 5 > $P/dbg_rel_pause_stage && echo $X > $P/dbg_rel_pause_ino && echo $RELPAUSE_MS > $P/dbg_rel_pause_ms && echo 1 > $P/dbg_rel_pause_trample && echo $REVOKE_DELAY_MS > $P/dbg_revoke_delay_ms && echo $X > $P/dbg_revoke_delay_ino && echo NCL_ARMED_REL \$(cat $P/dbg_rename_setlock_dead_hold) \$(cat $P/dbg_rel_pause_ino) \$(cat $P/dbg_rel_pause_ms) \$(cat $P/dbg_revoke_delay_ino)"
        grep -aq "^NCL_ARMED_REL $DEADHOLD_MS $X $RELPAUSE_MS $X" "$R.armrel.txt" || { echo "SUS_ROUND r=$r SETUP_FAIL armrel: $(tail -1 "$R.armrel.txt")"; vacuous=$((vacuous + 1)); continue; }
    fi
    if [ "$OVERLAP_MS" -gt 0 ]; then
        rcmd "$AA" 20 "$R.armov.txt" "echo $OVERLAP_MS > $P/dbg_ilock_overlap_ms && echo $X > $P/dbg_ilock_overlap_ino && echo NCL_ARMED_OV \$(cat $P/dbg_ilock_overlap_ino) \$(cat $P/dbg_ilock_overlap_ms)"
        grep -aq "^NCL_ARMED_OV $X $OVERLAP_MS" "$R.armov.txt" || { echo "SUS_ROUND r=$r SETUP_FAIL armov: $(tail -1 "$R.armov.txt")"; vacuous=$((vacuous + 1)); continue; }
    fi
    # A's one thread: stat, the held rename, the lookups
    ren_t0=$(date +%s%N)
    ( rcmd "$AA" $(( PAUSE_MS / 1000 + LOOK_S + 60 )) "$R.ren.txt" "$NODEPY renamer $DIR $nm $LOOK_S $DIR2/$nm" ) &
    rpid=$!
    sleep 1
    # B frees X (its unlink, then a sync: B's inactivation frees the number), then B -- whose partition holds X --
    # re-creates the number in DIR2 with the steer (TEST ONLY dbg_ialloc_want_ino, retried while A's cached grant on
    # X is still being released) and names it x<r>: A's renamer still holds its old X, now a dead incarnation of a
    # number B's live file holds -- the soak's peer-reuse shape.
    rcmd "$BA" 60 "$R.unsync.txt" "$NODEPY unlinksync $DIR/$nm"
    rcmd "$BA" $(( PAUSE_MS / 1000 + 30 )) "$R.reinc.txt" "$NODEPY recreate $DIR2 $nm $X 64 $P/dbg_ialloc_want_ino $(( PAUSE_MS / 1000 - 4 )); echo 0 > $P/dbg_ialloc_want_ino; echo NCL_WANT hit=\$(cat $P/dbg_ialloc_want_hit) miss=\$(cat $P/dbg_ialloc_want_miss)"
    reuse=$(val "$R.reinc.txt" RECREATE reuse)
    # let A's hold end and its set acquire meet the member, then B's operation on the name.  RELPAUSE mode starts it
    # a fixed time after the rename was launched (the hold, plus the ssh launch, plus RELPAUSE_MS so the revocation
    # is in its relmark wait): the old fixed sleep after the reincarnation started it ~2.6 s after the hold ended
    # (lapq_sss4 round 1), and the strand's bound waits run ~30 s from there, so a stall would read short of 30 s.
    # DEADHOLD mode launches it inside the dead hold instead: the hold starts ~0.5 s after PAUSE_MS (the renamer's
    # ssh launch, then its first set acquires; RENAME ms=20180-20442 at PAUSE_MS=20000 in lapq_sssc7) and the unlink's
    # own ssh launch takes ~0.3 s, so a launch at PAUSE_MS + 200 + DEADHOLD_MS/2 puts B's request mid-hold.
    if [ "$DEADHOLD_MS" -gt 0 ]; then
        wait_ms=$(( PAUSE_MS + 200 + DEADHOLD_MS / 2 - ( $(date +%s%N) - ren_t0 ) / 1000000 ))
        [ "$wait_ms" -gt 0 ] && sleep "$(awk -v m="$wait_ms" 'BEGIN { printf "%.3f", m / 1000 }')"
    elif [ "$RELPAUSE_MS" -gt 0 ]; then
        wait_ms=$(( PAUSE_MS + 1500 + RELPAUSE_MS - ( $(date +%s%N) - ren_t0 ) / 1000000 ))
        [ "$wait_ms" -gt 0 ] && sleep "$(awk -v m="$wait_ms" 'BEGIN { printf "%.3f", m / 1000 }')"
    else
        sleep $(( PAUSE_MS / 1000 + 1 ))
    fi
    b_launch_ms=$(( ( $(date +%s%N) - ren_t0 ) / 1000000 ))
    UNL_S=$(( STALL_S + 30 + (DEADHOLD_MS + 999) / 1000 ))
    rcmd "$BA" "$UNL_S" "$R.unl.txt" "$NODEPY unlink $DIR2/$nm"
    urc=$?
    wait "$rpid"
    rcmd "$AA" 20 "$R.disarm.txt" "echo 0 > $P/dbg_rename_setlock_inject; echo 0 > $P/dbg_ialloc_want_ino; if [ $RELPAUSE_MS -gt 0 ]; then echo 0 > $P/dbg_rel_pause_ms; echo 0 > $P/dbg_rel_pause_ino; echo 0 > $P/dbg_rel_pause_trample; echo 0 > $P/dbg_rel_pause_stale_only; echo 0 > $P/dbg_rel_pause_stage; echo 0 > $P/dbg_revoke_delay_ino; echo 0 > $P/dbg_revoke_delay_ms; echo 1 > $P/dbg_rename_setlock_dead_hold; fi; if [ $OVERLAP_MS -gt 0 ]; then echo 0 > $P/dbg_ilock_overlap_ino; fi; echo NCL_DISARMED \$(cat $P/dbg_rename_setlock_inject) \$(cat $P/dbg_ialloc_want_ino)"
    rcmd "$BA" 20 "$R.disarmB.txt" "echo 0 > $P/dbg_ialloc_want_ino; echo NCL_DISARMED_B \$(cat $P/dbg_ialloc_want_ino)"
    ren=$(val "$R.ren.txt" RENAME rc); ums=$(val "$R.unl.txt" UNLINK ms)
    [ "$urc" = 124 ] && ums=$(( UNL_S * 1000 ))
    # graded after the kernel logs are in: a round is exposed when A's set acquire took X as a dead member
    # (P-RENAME-SETLOCK-DEAD ino=X).  Not the rename's return: the VFS retries a rename refused ESTALE once with a
    # revalidated lookup, so the syscall returns 0 (measured: lapq_sss2 line 3, SETLOCK-DEAD drop=1 rc=-116 in all
    # six rounds, every rename rc 0).
    ROUNDLINE[$r]="X=$X master_self_B=$(val "$R.mk.txt" MKREUSE master_self) reuse=${reuse:-?} rename_rc=${ren:-?} b_launch_ms=$b_launch_ms b_unlink_ms=${ums:-?} b_unlink_rc=$(val "$R.unl.txt" UNLINK rc) | A: $(sus "$R.ren.txt") | A2: $(sus "$R.reinc.txt")"
    ROUNDX[$r]=$X; ROUNDMS[$r]=${ums:-0}
    echo "SUS_ROUND_RAW r=$r ${ROUNDLINE[$r]}"
done

for n in A B; do
    if [ $n = A ]; then addr=$AA; else addr=$BA; fi
    rcmd "$addr" 20 "$EV/post_$n.txt" "for k in $CTRS; do echo NCL_POST \$k=\$(cat $P/\$k 2>/dev/null || echo absent); done"
    rcmd "$addr" 60 "$EV/kmsg_$n.txt" "awk -v m='$MARK' 'f || index(\$0, m) { f = 1; print }' $KL; kill \$(cat $KL.pid) 2>/dev/null; rm -f $KL $KL.pid"
done
# Rounds usually reuse the same X (the recreate takes the freed number back), so a round's lines are the k-th of
# their kind for X, k counting this round among the rounds on that X -- not any line for X (lapq_ipo1 printed the last
# round's inject and decide on all six rounds, and one round's lines could have marked another exposed).
declare -A XSEEN=()
for r in $(seq 1 "$ROUNDS"); do
    [ -n "${ROUNDX[$r]:-}" ] || continue
    e=0; s=0; ov=""
    XSEEN[${ROUNDX[$r]}]=$(( ${XSEEN[${ROUNDX[$r]}]:-0} + 1 ))
    k=${XSEEN[${ROUNDX[$r]}]}
    [ "$(grep -ac "P-RENAME-SETLOCK-DEAD ino=${ROUNDX[$r]} " "$EV/kmsg_A.txt")" -ge "$k" ] && e=1
    if [ "$OVERLAP_MS" -gt 0 ]; then
        # the forced state must be what the decision read, or the round says nothing about it
        inj=$(grep -a "P-ILOCK-OVERLAP-INJECT ino=${ROUNDX[$r]} " "$EV/kmsg_A.txt" | sed -n "${k}p" | grep -ao 'ok=[01] why=[a-z-]* hold_ms=[0-9]* pid=[0-9]*')
        dec=$(grep -a "P-PUNT-DECIDE ino=${ROUNDX[$r]} " "$EV/kmsg_A.txt" | grep -a ' overlap=1 ' | sed -n "${k}p" | grep -ao 'pid=[0-9]* .*verdict=[a-z]* claim=[a-z]*' | sed 's/ comm=[^ ]*//')
        ov=" | OV: inject=[${inj:-none}] decide=[${dec:-none}]"
        case "$inj" in ok=1*) ;; *) e=0 ;; esac
        [ -n "$dec" ] || e=0
    fi
    [ "${ROUNDMS[$r]}" -ge $(( STALL_S * 1000 + DEADHOLD_MS )) ] && s=1
    if [ $e = 1 ]; then exposed=$((exposed + 1)); [ $s = 1 ] && stalled=$((stalled + 1)); else vacuous=$((vacuous + 1)); fi
    echo "SUS_ROUND r=$r exposed=$e stalled=$s ${ROUNDLINE[$r]}$ov"
done
fault=0
for n in A B; do
    k="$EV/kmsg_$n.txt"
    c() { grep -a -c -E "$1" "$k"; }
    f=$(c 'BUG:|Oops|blocked for more than|hung_task|Shutting down filesystem|Corruption')
    fault=$((fault + f))
    echo "NCL_KMSG $n: setlock_dead=$(c 'P-RENAME-SETLOCK-DEAD') setlock_dead_asked=$(c 'P-RENAME-SETLOCK-DEAD.* asked=1') stale_release_skip=$(c 'P6G-STALE-RELEASE-SKIP') relmark_retire=$(c 'P-ACQ-RELMARK-RETIRE') punt_reader_stamp1=$(c 'P152-TRANSDRAIN-PUNT.*reader_stamp=1') punt=$(c 'P152-TRANSDRAIN-PUNT') relmark_bound=$(c 'P-ACQ-RELMARK-WAIT.*outcome=bound') relmark_bound_d=$(grep -a 'P-ACQ-RELMARK-WAIT.*outcome=bound' "$k" | grep -a -c -E 'd[12]=1') acq_over20s=$(c 'P34-ACQ-SLOW.*dur_ms=[2-9][0-9]{4}') relpause=$(c 'P-D512-RELPAUSE') trample=$(c 'P-DBG-REL-TRAMPLE') revoke_delay=$(c 'P-DBG-REVOKE-DELAY') phr_route=$(c 'P-PHR-ROUTE') relmark_wait=$(c 'P-ACQ-RELMARK-WAIT') bound_stack=$(c 'P-ACQ-RELMARK-BOUND-STACK') overlap_inject_ok=$(c 'P-ILOCK-OVERLAP-INJECT.* ok=1') overlap_inject_refused=$(c 'P-ILOCK-OVERLAP-INJECT.* ok=0') decide=$(c 'P-PUNT-DECIDE') decide_overlap_punt=$(c 'P-PUNT-DECIDE.* overlap=1 .*verdict=punt') decide_overlap_inline=$(c 'P-PUNT-DECIDE.* overlap=1 .*verdict=inline') reclaim_overlap=$(c 'P-PUNT-RECLAIM-OVERLAP') punt_reclaim=$(c 'P213-PUNT-RECLAIM') fault=$f | $(grep -a '^NCL_POST' "$EV/post_$n.txt" | tr '\n' ' ')"
done
summary="arm=$ARM holder_record=${ARM_REC:-?} overlap_ms=$OVERLAP_MS rounds=$ROUNDS exposed=$exposed stalled=$stalled vacuous=$vacuous fault_lines=$fault evidence=$EV"
if [ "$stalled" -gt 0 ] || [ "$fault" -gt 0 ]; then echo "RESULT: FAIL $summary"; exit 1; fi
if [ "$exposed" = 0 ]; then echo "RESULT: INVALID no exposed round (the cause was not reached): $summary"; exit 5; fi
echo "RESULT: PASS $summary"
exit 0
