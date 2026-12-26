#!/bin/bash
# tcp_death_windows_lap.sh <part 1-8> <arm 0|1> <label> — one forced lap of a
# window of D-TCP-DEATH-PROVER-YIELD-AND-UNWIND-WINDOWS-NOW-ON-EVERY-TCP-DEATH
# (parts 1-3) or D-NORMAL-UNMOUNT-PR-WORKER-RESTARTED-AFTER-ITS-JOIN-NEVER-
# JOINED-CTX-FREED (part 4) on a prepared 2-node TCP pool (2/net/mesh/*, both
# mounted; run it after `MXFS_FORCE_PREP=1 ./run.sh <config> --pool
# prep_cluster` in a '#@pool 2' queue).
# A = MXFS_POOL_NODES[0] (the survivor / the refused mount), B = [1].
# <arm> is the part's switch on A: 0 = the control (must reproduce), 1 = the fix.
#
#   part 1  tcp_yield_own_prove_wait.  The pool is remounted B first, so B holds
#           the LOWER slot and A yields B's TCP death to it.  A's next guarded
#           prove holds its slot for HOLD_MS (dbg_fence_prove_hold_ms), longer
#           than the yield's bound plus its monitor window; B's VM is destroyed.
#           A's heartbeat monitor declares B dead and its prove holds; the
#           yield's bound passes beside it.  The capture runs until the held
#           prove has returned and the yield resolved (P-TCPDEATH-YIELD-RESOLVED
#           for B's slot) or the wait bound ends.  Control: the bare fence fires
#           beside the held prove (P-TCPDEATH-YIELD-BOUND after
#           P-FENCE-PROVE-HOLD for B's slot and before B's certificate).  Fix:
#           P-TCPDEATH-YIELD-OWN-PROVE, no P-TCPDEATH-YIELD-BOUND in the whole
#           window, the yield resolved on 'a recovery is pending', B's slot
#           certified (P236-FENCE-CERTIFIED) and no KEY_ABSENT_UNPROVEN.
#   part 2  pr_worker_refuse_after_stop.  A unmounts, then mounts with
#           bootstrap_inject=8 (the TCP mount is refused before its bootstrap
#           setup, through v5_tcp_transport_unwind and err_disklock) and
#           dbg_unwind_rearm_pr=1 (a PR worker start after the unwind's last
#           stop).  Control: P-UNWIND-PR-REARM worker_running=1.  Fix:
#           worker_running=0 and P304-PR-WORKER-START-REFUSED.  Then A mounts
#           again, clean.
#   part 3  death_fence_serialise.  The pool is remounted A first (A the lower
#           slot, so A's TCP death of B proves at once and hands over).  A's PR
#           worker holds the pending handover for DRAIN_HOLD_MS
#           (dbg_death_fence_drain_hold_ms) and B's VM is destroyed, so A's
#           heartbeat monitor's own handover of B meets the TCP death's still
#           pending.  The TCP death's handover must come first
#           (P-TCPDEATH-PROVE, then P309-DEATH-FENCE-DRAIN-HOLD, then the
#           second handover's line), else the lap is VACUOUS (ABORT).  The
#           capture runs until B's slot is recovered (P163-RECOVERY-COMPLETE)
#           or the wait bound ends.  Control: P309-DEATH-FENCE-INLINE for B's
#           slot.  Fix: no INLINE, a P309-DEATH-FENCE-COALESCED or
#           -QUEUED-BEHIND (each QUEUED-BEHIND with its -RERUN), B's slot
#           certified and recovered in the window, and no more certificates
#           than fence bodies run.
#   part 4  shutdown_pr_worker_close.  A unmounts cleanly, then mounts with
#           dbg_slife_refuse=1 (the slice-lifecycle claim is reported as
#           RESERVATION CONFLICT, so xfs_fs_fill_super takes
#           out_filestream_unmount, whose mxfs_v5_dlm_shutdown runs with the
#           PR context attached: P-DBG-SLIFE-REFUSE-INJECTED, P-SLIFE-REFUSED)
#           and dbg_shutdown_rearm_pr=1 (a PR worker start right after that
#           teardown's PR-worker join, as a fence retry armed by the settle
#           worker then does).  Not on a normal unmount: put_super runs
#           mxfs_v5_dlm_detach_pr_key before the shutdown, which sets
#           ctx->scsipr NULL, so on a SCSI-PR attachment every start in that
#           shutdown returns at its first check (lapq_tdp2 laps 25/27,
#           lapq_tdw1 laps 4/6: scsipr=0 noscsi=0, both arms).  Not on
#           out_unmount either since mount_unwind_late_pr (part 7) detaches the
#           key there too; lapq_tdw2 laps 4/6 ran it there with the window open
#           (worker_running=1 / refused), but that unwind's remount failed in
#           both arms for part 7's cause.
#           Control: P-SHUTDOWN-PR-REARM worker_running=1.  Fix:
#           worker_running=0 and P304-PR-WORKER-START-REFUSED.  A start whose
#           gates show disklock=0, or scsipr=0 with noscsi=0, returned early
#           for another reason: VACUOUS.  Then A mounts again, clean.
#   part 5  tcp_refusal_err_disklock (D-TCP-MOUNT-REFUSAL-SKIPS-THE-RETIRE-
#           WORKER-STOP-CTX-FREED-UNDER-IT and D-TCP-MOUNT-REFUSAL-DESTROYS-
#           DISKLOCK-BEFORE-JOINING-A-BOOTSTRAP-ARMED-PR-WORKER).  A unmounts,
#           then mounts with dbg_tauth_open_fail=2 (a PR worker is started, as
#           a bootstrap fence's retry arm starts one, and the ledger open after
#           the slot claim fails as -EIO: P-TAUTH-MOUNT-REFUSE).  VALID:
#           P-TAUTH-OPEN-FAIL-INJECTED with retire_running=1 and pr_running=1
#           (each worker exists to be mishandled; 0 is VACUOUS), one
#           P-REFUSAL-DESTROY-WITNESS and P-REFUSAL-RETIRE-WITNESS.  Control:
#           the destroy witness (where=tauth-in-place) shows pr_running=1 and
#           the retire witness retire_running=1.  Fix: the destroy witness
#           (where=err_disklock) shows pr_running=0 and the retire witness
#           retire_running=0.  Then A mounts again, clean.  Both arms run with
#           tcp_refusal_release_slot=1 (part 6's fix), without which the mount
#           after the refusal fails in both (lapq_tdp2 laps 29 and 31).
#   part 6  tcp_refusal_release_slot (D-TCP-LEDGER-REFUSAL-LEAVES-ITS-CLAIMED-
#           SLOT-ACTIVE-NEXT-MOUNT-REFUSED), with tcp_refusal_err_disklock=1.  As
#           part 5's refusal; VALID: exactly one P-REFUSAL-SLOT-RELEASE with
#           switch=<arm> and bootstrap_owner=0 (a bootstrap owner keeps its slot
#           in both arms: VACUOUS).  Control: released=0, and A's mount after the
#           refusal is refused or takes 30 s or more (B cannot fence the slot:
#           KEY_HELD_BY_LIVE_MEMBER, recorded).  Fix: released=1 rc=0, A's mount
#           after the refusal RC=0 in < 30 s, no KEY_HELD_BY_LIVE_MEMBER on A or B.
#   part 7  mount_unwind_late_pr (D-MOUNT-UNWIND-UNREGISTERS-PR-KEY-BEFORE-ITS-
#           LOG-FLUSH-NEXT-MOUNT-REFUSED).  A unmounts cleanly, then mounts with
#           dbg_admission_refuse=1 (out_unmount after a successful admission:
#           P291-ADMISSION-REFUSE-INJECTED).  VALID: exactly one
#           P-UNWIND-LATE-PR with switch=<arm>.  Control: the unwind's log is
#           refused (log I/O error, P277-FINAL-FLUSH-FAILED or
#           P277-SLOT-RETAINED-UNMOUNT-DIRTY on A), and A's mount after the
#           refusal is refused or takes 30 s or more (recorded with B's
#           KEY_HELD_BY_LIVE_MEMBER count).  Fix: P-UNWIND-LATE-PR switch=1
#           released=1 prret=0, none of those log lines and no 'has been shut
#           down' on A, A's mount after the refusal RC=0 in < 30 s, no
#           KEY_HELD_BY_LIVE_MEMBER on A or B.
#   part 8  tcp_refusal_err_disklock on the unclaimed-slot refusal (D-TCP-
#           UNCLAIMED-SLOT-REFUSAL-TEARDOWN-ORDER-FIX-NEVER-FORCED), the arm part 5
#           cannot reach.  A unmounts, then mounts with dbg_claim_slot_fail=2 (a PR
#           worker is started, and the heartbeat-slot claim on the sliced volume is
#           taken as failed without being issued: 'refusing to derive an unclaimed
#           slot').  VALID: P-CLAIM-SLOT-FAIL-INJECTED with retire_running=1,
#           pr_running=1 and death_running=1 (0 is VACUOUS), the refusal line,
#           exactly one P-REFUSAL-DESTROY-WITNESS and a P-REFUSAL-RETIRE-WITNESS,
#           and no P-REFUSAL-SLOT-RELEASE (nothing was claimed).  Control: the
#           destroy witness where=unclaimed-in-place pr_running=1 death_running=1
#           and the retire witness retire_running=1.  Fix: where=err_disklock
#           pr_running=0 death_running=0, retire_running=0, A's mount after the
#           refusal RC=0 in < 30 s.  An EXIT trap puts A's two switches back if
#           the refused mount's capture aborts the lap.
#   part 9  refusal_flush_before_unregister on the lock manager's init refusal
#           (D-REFUSED-MOUNT-FLUSHES-AFTER-PR-KEY-UNREGISTER-RESERVATION-
#           CONFLICT).  A unmounts, then mounts with dbg_tauth_open_fail=1 (the
#           ledger refusal, after the slot claim; tcp_refusal_err_disklock and
#           tcp_refusal_release_slot at their defaults, so the slot is released by
#           a compare-and-write first).  VALID: P-TAUTH-OPEN-FAIL-INJECTED,
#           P-REFUSAL-SLOT-RELEASE released=1 rc=0, exactly one
#           P-REFUSAL-UNREGISTER-FLUSH where=init-refusal switch=<arm>, and the
#           'scsipr: unregistered key' line.  Control: flushed=0, and a SYNCHRONIZE
#           CACHE refused after the unregister (the record's observation).  Fix:
#           flushed=1 rc=0 on a line before the unregister, A's mount after the
#           refusal RC=0 in < 30 s.  The device teardown's own flush still meets
#           the reservation after the unregister in both arms; it is counted
#           (teardown_flush_refused) and has nothing left to cover in the fix.
#   part 10 as part 9 on the refusal after the lock manager's init: dbg_slife_refuse=1
#           (the slice-lifecycle claim refused, so mxfs_v5_dlm_shutdown unregisters
#           with the PR context attached); the witness is where=shutdown, and
#           P-DBG-SLIFE-REFUSE-INJECTED + P-SLIFE-REFUSED replace the ledger lines.
# Parts 1 and 3 start B's VM again at the end (tools/node_power.sh start).
# In every part a fault, self-fence or heartbeat-stall line on A fails the FIX
# arm and is recorded in the control.
#
# Bound (derived): part 1/3 = two unmounts 2 x 70 + two mounts 2 x 110 + the
# parameters 20 + the wait for A's lines (HOLD_MS or DRAIN_HOLD_MS + 60 s, one
# deadline from the kill for both wait stages) + 5 + B's start 60 + its ssh 180
# + logs 2 x 30; part 1 at HOLD_MS=90000: 835 s; part 3 at DRAIN_HOLD_MS=45000:
# 790 s.  Part 2 = unmount 70 + refused mount 110 + mount 110 + parameters 20 +
# logs 60 = 370 s.  Part 4 = parameters 2 x 20 + unmount 70 + refused mount 110
# + mount 110 + logs 60 = 390 s.  Parts 5 and 6 = as part 2, 370 s.  Part 7 =
# as part 4, 390 s.  Parts 8 and 9 = as part 5, 370 s.  Part 10 = as part 4, 390 s.
# Exit: 0 PASS (the arm did what its part says), 1 FAIL, 2 ABORT.
set -u
PART=${1:?part 1-10}
ARM=${2:?arm 0|1}
LABEL=${3:?label}
case "$PART" in 1|2|3|4|5|6|7|8|9|10) ;; *) echo "RESULT: ABORT part must be 1 to 10"; exit 2 ;; esac
case "$ARM" in 0|1) ;; *) echo "RESULT: ABORT arm must be 0 or 1"; exit 2 ;; esac
HOLD_MS=${HOLD_MS:-90000}
DRAIN_HOLD_MS=${DRAIN_HOLD_MS:-45000}
[ -n "${MXFS_POOL_NODES:-}" ] || { echo "RESULT: ABORT label=$LABEL no pool nodes: run it from a lap queue with '#@pool 2'"; exit 2; }
cd "$(dirname "$0")/.." || exit 2
OUT=/mxfs/evidence/$(date -u +%Y%m%dT%H%M%SZ)_tcpdw_$LABEL
mkdir -p "$OUT" || exit 2
. tests/lib/rig.sh
MNT=/mnt/shared
P=/sys/module/mxfs/parameters
IFS=, read -r -a NODES <<<"$MXFS_POOL_NODES"
[ "${#NODES[@]}" -eq 2 ] || { echo "RESULT: ABORT label=$LABEL needs exactly two pool nodes ($MXFS_POOL_NODES)"; exit 2; }
A=${NODES[0]}; B=${NODES[1]}
MARK="TCPDW-$LABEL-$$"
SLOT_A=-1; SLOT_B=-1
KF=/root/tcpdw.$LABEL.$$.kmsg
KILL_T0=0
failed=""
echo "TCPDW start $(date -u +%FT%TZ) label=$LABEL part=$PART arm=$ARM A=$A B=$B hold_ms=$HOLD_MS drain_hold_ms=$DRAIN_HOLD_MS out=$OUT"

timed() { # <node> <bound> <file> <what> <cmd>
    measure "$1" "$2" "$3" '^RC=[0-9]+ MS=[0-9]+$' "$4" \
        "s=\$(date +%s%N); $5; rc=\$?; echo RC=\$rc MS=\$(( (\$(date +%s%N) - s) / 1000000 ))"
}
rcms() { grep -a '^RC=' "$1" | tail -1; }

# the device and the mount options as the prep mounted them (a TCP mount carries its own)
measure "$A" 20 "$OUT/dev.txt" '^DEV=/dev/' "the device on $A" \
    "awk '\$2==\"$MNT\" && \$3==\"mxfs\" {print \"DEV=\" \$1 \" OPTS=\" \$4}' /proc/mounts"
DEV=$(sed -n 's/^DEV=\([^ ]*\) .*/\1/p' "$OUT/dev.txt" | head -1)
OPTS=$(sed -n 's/^DEV=[^ ]* OPTS=\(.*\)$/\1/p' "$OUT/dev.txt" | head -1)
MOUNT="timeout 100 mount -t mxfs -o $OPTS $DEV $MNT"
for n in "$A" "$B"; do kmsg_follow_start "$n" "$MARK" "$KF"; done

# order_slots <lower> <higher>: unmount both, mount <lower> first; each node's claim
# line (P-SLIFE ... at claim) names its slot
order_slots() {
    local lo=$1 hi=$2 n s
    for n in "$hi" "$lo"; do
        timed "$n" 70 "$OUT/umount_order_$n.txt" "the reorder unmount on $n" "timeout 60 umount $MNT"
    done
    for n in "$lo" "$hi"; do
        timed "$n" 110 "$OUT/mount_order_$n.txt" "the reorder mount on $n" "$MOUNT"
        grep -aq '^RC=0 ' "$OUT/mount_order_$n.txt" || { echo "RESULT: ABORT label=$LABEL the reorder mount on $n: $(rcms "$OUT/mount_order_$n.txt") evidence=$OUT"; exit 2; }
    done
    for n in "$lo" "$hi"; do
        s=$(rs 15 "$n" "dmesg | grep -a 'P-SLIFE slot=.*lifecycle at claim' | tail -1 | sed -n 's/.*P-SLIFE slot=\([0-9]*\).*/\1/p'" | tr -dc '0-9')
        echo "  SLOT $n=${s:-?}"
        if [ "$n" = "$A" ]; then SLOT_A=${s:--1}; else SLOT_B=${s:--1}; fi
    done
}

# swap_if <1 = A must hold the higher slot | 0 = the lower>: the mount order does
# not decide the slot (lapq_tdp2 lap 13: B mounted first and claimed slot 1, A's
# just-released slot 0 not yet consumable), so when the claims came out the other
# way the two nodes trade roles: the switches, the injector and the capture go to
# whichever node holds the slot the part needs, and the other one is killed
swap_if() {
    local want_hi=$1 t
    [ "${SLOT_A:--1}" -ge 0 ] && [ "${SLOT_B:--1}" -ge 0 ] || return 0
    if { [ "$want_hi" = 1 ] && [ "$SLOT_A" -lt "$SLOT_B" ]; } ||
       { [ "$want_hi" = 0 ] && [ "$SLOT_A" -gt "$SLOT_B" ]; }; then
        t=$A; A=$B; B=$t
        t=$SLOT_A; SLOT_A=$SLOT_B; SLOT_B=$t
        echo "  ROLES SWAPPED: A=$A (slot $SLOT_A) B=$B (slot $SLOT_B)"
    fi
}

setp() { # <node> <name=value ...>: set and read back each
    local n=$1; shift
    local kv k v g
    for kv in "$@"; do
        k=${kv%%=*}; v=${kv#*=}
        g=$(rs 20 "$n" "echo $v > $P/$k && cat $P/$k" | tail -1)
        [ "$g" = "$v" ] || { echo "RESULT: ABORT label=$LABEL $k on $n reads [$g], not $v evidence=$OUT"; exit 2; }
        echo "  PARAM $n $k=$v"
    done
}

# wait_a <deadline (epoch s)> <pattern>: poll A's followed log until <pattern>
# appears after the mark or the deadline passes
wait_a() {
    local dl=$1 pat=$2 c
    while [ "$(date +%s)" -lt "$dl" ]; do
        c=$(rs 15 "$A" "sed -n '/$MARK/,\$p' $KF | grep -ac '$pat'" | tr -dc '0-9')
        [ "${c:-0}" -ge 1 ] 2>/dev/null && { echo "  [$pat] seen $(( $(date +%s) - KILL_T0 )) s after the kill"; return 0; }
        sleep 3
    done
    echo "  [$pat] NOT seen by $(( $(date +%s) - KILL_T0 )) s after the kill (the wait's bound)"
    return 1
}

kill_b_and_wait() { # <seconds to wait for A's lines, from the kill> <pattern that ends the wait early>
    echo "  KILL $B at $(date -u +%T)"
    timeout 60 tools/node_power.sh destroy "$B" > "$OUT/destroy.txt" 2>&1 || { echo "RESULT: ABORT label=$LABEL could not destroy $B evidence=$OUT"; exit 2; }
    KILL_T0=$(date +%s)
    wait_a $(( KILL_T0 + $1 )) "$2"
}

restart_b() {
    timeout 60 tools/node_power.sh start "$B" > "$OUT/start.txt" 2>&1 || failed="$failed $B did not start again;"
    local t0; t0=$(date +%s)
    # a token, never rs's exit status: rs ends in filt (grep -v), which exits 1
    # on a command with no output, so 'rs ... true' failed every probe even with
    # sshd up (lapq_tdp2 laps 15/21/23: test2's sshd listened 3 s after its
    # kernel started while this loop reported 180 s of silence)
    while [ $(( $(date +%s) - t0 )) -lt 180 ]; do
        rs 10 "$B" "echo NODE_UP" | grep -q NODE_UP && { echo "  $B answers ssh after $(( $(date +%s) - t0 )) s"; return; }
        sleep 5
    done
    failed="$failed $B did not answer ssh within 180 s;"
}

# first_line <file> <pattern>: the line number of the first match, or 0
first_line() { local l; l=$(LC_ALL=C grep -an -- "$2" "$1" | head -1 | cut -d: -f1); echo "${l:-0}"; }

case "$PART" in
1)
    order_slots "$B" "$A"
    swap_if 1
    [ "${SLOT_A:--1}" -gt "${SLOT_B:--1}" ] 2>/dev/null || { echo "RESULT: ABORT label=$LABEL A's slot ($SLOT_A) is not above B's ($SLOT_B): the yield is not exercised evidence=$OUT"; exit 2; }
    setp "$A" "tcp_yield_own_prove_wait=$ARM" "dbg_fence_prove_hold_ms=$HOLD_MS"
    kill_b_and_wait $(( HOLD_MS / 1000 + 60 )) 'P-TCPDEATH-YIELD-BOUND\|P-TCPDEATH-YIELD-OWN-PROVE'
    # the held prove holds HOLD_MS from its P-FENCE-PROVE-HOLD, then proves; the
    # capture runs on until the yield for B's slot resolves (the prove's outcome)
    # or the same deadline from the kill passes
    wait_a $(( KILL_T0 + HOLD_MS / 1000 + 60 )) "P-TCPDEATH-YIELD-RESOLVED node=[0-9]* slot=$SLOT_B "
    sleep 5
    ;;
2)
    timed "$A" 70 "$OUT/umount1.txt" "the unmount on $A" "timeout 60 umount $MNT"
    setp "$A" "pr_worker_refuse_after_stop=$ARM" "bootstrap_inject=8" "dbg_unwind_rearm_pr=1"
    timed "$A" 110 "$OUT/mount_refused.txt" "the refused mount on $A" "$MOUNT"
    echo "  $A refused mount: $(rcms "$OUT/mount_refused.txt")"
    case "$(rcms "$OUT/mount_refused.txt")" in RC=0\ *) echo "RESULT: ABORT label=$LABEL the injected refusal did not refuse the mount evidence=$OUT"; exit 2 ;; esac
    setp "$A" "bootstrap_inject=0" "dbg_unwind_rearm_pr=0"
    timed "$A" 110 "$OUT/mount2.txt" "the mount after the refusal on $A" "$MOUNT"
    echo "  $A mount again: $(rcms "$OUT/mount2.txt")"
    m2=$(rcms "$OUT/mount2.txt"); m2ms=${m2##*MS=}
    case "$m2" in RC=0\ *) [ "$m2ms" -lt 30000 ] || failed="$failed $A's mount after the refusal took ${m2ms} ms;" ;; *) failed="$failed $A's mount after the refusal: $m2;" ;; esac
    ;;
3)
    order_slots "$A" "$B"
    swap_if 0
    [ "${SLOT_A:--1}" -lt "${SLOT_B:--1}" ] 2>/dev/null || { echo "RESULT: ABORT label=$LABEL A's slot ($SLOT_A) is not below B's ($SLOT_B) evidence=$OUT"; exit 2; }
    setp "$A" "death_fence_serialise=$ARM" "dbg_death_fence_drain_hold_ms=$DRAIN_HOLD_MS"
    kill_b_and_wait $(( DRAIN_HOLD_MS / 1000 + 60 )) 'P309-DEATH-FENCE-INLINE\|P309-DEATH-FENCE-COALESCED\|P309-DEATH-FENCE-QUEUED-BEHIND'
    # the held handover runs once the hold ends; the capture runs on until B's
    # slot is recovered or the same deadline from the kill passes
    wait_a $(( KILL_T0 + DRAIN_HOLD_MS / 1000 + 60 )) "P163-RECOVERY-COMPLETE slot=$SLOT_B "
    sleep 5
    ;;
4)
    timed "$A" 70 "$OUT/umount1.txt" "the unmount on $A" "timeout 60 umount $MNT"
    echo "  $A unmount: $(rcms "$OUT/umount1.txt")"
    u1=$(rcms "$OUT/umount1.txt")
    case "$u1" in RC=0\ *) ;; *) echo "RESULT: ABORT label=$LABEL $A's clean unmount before the refused mount: $u1 evidence=$OUT"; exit 2 ;; esac
    setp "$A" "shutdown_pr_worker_close=$ARM" "dbg_shutdown_rearm_pr=1" "dbg_slife_refuse=1"
    timed "$A" 110 "$OUT/mount_refused.txt" "the slice-claim-refused mount on $A" "$MOUNT"
    echo "  $A refused mount: $(rcms "$OUT/mount_refused.txt")"
    setp "$A" "dbg_slife_refuse=0" "dbg_shutdown_rearm_pr=0" "shutdown_pr_worker_close=1"
    case "$(rcms "$OUT/mount_refused.txt")" in RC=0\ *) echo "RESULT: ABORT label=$LABEL the injected slice-claim refusal did not refuse the mount evidence=$OUT"; exit 2 ;; esac
    timed "$A" 110 "$OUT/mount2.txt" "the mount after the refusal on $A" "$MOUNT"
    echo "  $A mount again: $(rcms "$OUT/mount2.txt")"
    m2=$(rcms "$OUT/mount2.txt"); m2ms=${m2##*MS=}
    case "$m2" in RC=0\ *) [ "$m2ms" -lt 30000 ] || failed="$failed $A's mount after the refusal took ${m2ms} ms;" ;; *) failed="$failed $A's mount after the refusal: $m2;" ;; esac
    ;;
7)
    timed "$A" 70 "$OUT/umount1.txt" "the unmount on $A" "timeout 60 umount $MNT"
    echo "  $A unmount: $(rcms "$OUT/umount1.txt")"
    u1=$(rcms "$OUT/umount1.txt")
    case "$u1" in RC=0\ *) ;; *) echo "RESULT: ABORT label=$LABEL $A's clean unmount before the refused mount: $u1 evidence=$OUT"; exit 2 ;; esac
    setp "$A" "mount_unwind_late_pr=$ARM" "dbg_admission_refuse=1"
    timed "$A" 110 "$OUT/mount_refused.txt" "the admission-refused mount on $A" "$MOUNT"
    echo "  $A refused mount: $(rcms "$OUT/mount_refused.txt")"
    setp "$A" "dbg_admission_refuse=0" "mount_unwind_late_pr=1"
    case "$(rcms "$OUT/mount_refused.txt")" in RC=0\ *) echo "RESULT: ABORT label=$LABEL the injected admission refusal did not refuse the mount evidence=$OUT"; exit 2 ;; esac
    timed "$A" 110 "$OUT/mount2.txt" "the mount after the refusal on $A" "$MOUNT"
    echo "  $A mount again: $(rcms "$OUT/mount2.txt")"
    m2=$(rcms "$OUT/mount2.txt"); m2ms=${m2##*MS=}
    # the control's mount after the refusal is what it must reproduce (graded below)
    if [ "$ARM" = 1 ]; then
        case "$m2" in RC=0\ *) [ "$m2ms" -lt 30000 ] || failed="$failed $A's mount after the refusal took ${m2ms} ms;" ;; *) failed="$failed $A's mount after the refusal: $m2;" ;; esac
    fi
    ;;
5)
    timed "$A" 70 "$OUT/umount1.txt" "the unmount on $A" "timeout 60 umount $MNT"
    setp "$A" "tcp_refusal_err_disklock=$ARM" "tcp_refusal_release_slot=1" "dbg_tauth_open_fail=2"
    timed "$A" 110 "$OUT/mount_refused.txt" "the refused mount on $A" "$MOUNT"
    echo "  $A refused mount: $(rcms "$OUT/mount_refused.txt")"
    setp "$A" "dbg_tauth_open_fail=0" "tcp_refusal_err_disklock=1"
    case "$(rcms "$OUT/mount_refused.txt")" in RC=0\ *) echo "RESULT: ABORT label=$LABEL the injected ledger-open failure did not refuse the mount evidence=$OUT"; exit 2 ;; esac
    timed "$A" 110 "$OUT/mount2.txt" "the mount after the refusal on $A" "$MOUNT"
    echo "  $A mount again: $(rcms "$OUT/mount2.txt")"
    m2=$(rcms "$OUT/mount2.txt"); m2ms=${m2##*MS=}
    # the remount clause is the FIX arm's (lapq_trs1's READ); the control records it
    if [ "$ARM" = 1 ]; then
        case "$m2" in RC=0\ *) [ "$m2ms" -lt 30000 ] || failed="$failed $A's mount after the refusal took ${m2ms} ms;" ;; *) failed="$failed $A's mount after the refusal: $m2;" ;; esac
    else
        echo "  CONTROL: $A's mount after the refusal: $m2 (recorded)"
    fi
    ;;
8)
    timed "$A" 70 "$OUT/umount1.txt" "the unmount on $A" "timeout 60 umount $MNT"
    # an ABORT inside the refused mount (a capture that fails exits 2) must not
    # leave A on the control's order or with the one-shot still armed
    trap "rs 20 '$A' 'echo 0 > $P/dbg_claim_slot_fail; echo 1 > $P/tcp_refusal_err_disklock' > /dev/null" EXIT
    setp "$A" "tcp_refusal_err_disklock=$ARM" "dbg_claim_slot_fail=2"
    timed "$A" 110 "$OUT/mount_refused.txt" "the refused mount on $A" "$MOUNT"
    echo "  $A refused mount: $(rcms "$OUT/mount_refused.txt")"
    setp "$A" "dbg_claim_slot_fail=0" "tcp_refusal_err_disklock=1"
    trap - EXIT
    case "$(rcms "$OUT/mount_refused.txt")" in RC=0\ *) echo "RESULT: ABORT label=$LABEL the injected slot-claim failure did not refuse the mount evidence=$OUT"; exit 2 ;; esac
    timed "$A" 110 "$OUT/mount2.txt" "the mount after the refusal on $A" "$MOUNT"
    echo "  $A mount again: $(rcms "$OUT/mount2.txt")"
    m2=$(rcms "$OUT/mount2.txt"); m2ms=${m2##*MS=}
    # the remount clause is the FIX arm's; the control records it
    if [ "$ARM" = 1 ]; then
        case "$m2" in RC=0\ *) [ "$m2ms" -lt 30000 ] || failed="$failed $A's mount after the refusal took ${m2ms} ms;" ;; *) failed="$failed $A's mount after the refusal: $m2;" ;; esac
    else
        echo "  CONTROL: $A's mount after the refusal: $m2 (recorded)"
    fi
    ;;
9|10)
    timed "$A" 70 "$OUT/umount1.txt" "the unmount on $A" "timeout 60 umount $MNT"
    u1=$(rcms "$OUT/umount1.txt")
    case "$u1" in RC=0\ *) ;; *) echo "RESULT: ABORT label=$LABEL $A's clean unmount before the refused mount: $u1 evidence=$OUT"; exit 2 ;; esac
    if [ "$PART" = 9 ]; then INJ=dbg_tauth_open_fail; else INJ=dbg_slife_refuse; fi
    # as part 8: an ABORT inside the refused mount must not leave A on the
    # control or with the one-shot armed
    trap "rs 20 '$A' 'echo 0 > $P/$INJ; echo 1 > $P/refusal_flush_before_unregister' > /dev/null" EXIT
    setp "$A" "refusal_flush_before_unregister=$ARM" "$INJ=1"
    timed "$A" 110 "$OUT/mount_refused.txt" "the refused mount on $A" "$MOUNT"
    echo "  $A refused mount: $(rcms "$OUT/mount_refused.txt")"
    setp "$A" "$INJ=0" "refusal_flush_before_unregister=1"
    trap - EXIT
    case "$(rcms "$OUT/mount_refused.txt")" in RC=0\ *) echo "RESULT: ABORT label=$LABEL the injected refusal ($INJ) did not refuse the mount evidence=$OUT"; exit 2 ;; esac
    timed "$A" 110 "$OUT/mount2.txt" "the mount after the refusal on $A" "$MOUNT"
    echo "  $A mount again: $(rcms "$OUT/mount2.txt")"
    m2=$(rcms "$OUT/mount2.txt"); m2ms=${m2##*MS=}
    # the remount clause is the FIX arm's; the control records it
    if [ "$ARM" = 1 ]; then
        case "$m2" in RC=0\ *) [ "$m2ms" -lt 30000 ] || failed="$failed $A's mount after the refusal took ${m2ms} ms;" ;; *) failed="$failed $A's mount after the refusal: $m2;" ;; esac
    else
        echo "  CONTROL: $A's mount after the refusal: $m2 (recorded)"
    fi
    ;;
6)
    timed "$A" 70 "$OUT/umount1.txt" "the unmount on $A" "timeout 60 umount $MNT"
    setp "$A" "tcp_refusal_err_disklock=1" "tcp_refusal_release_slot=$ARM" "dbg_tauth_open_fail=2"
    timed "$A" 110 "$OUT/mount_refused.txt" "the refused mount on $A" "$MOUNT"
    echo "  $A refused mount: $(rcms "$OUT/mount_refused.txt")"
    setp "$A" "dbg_tauth_open_fail=0" "tcp_refusal_release_slot=1"
    case "$(rcms "$OUT/mount_refused.txt")" in RC=0\ *) echo "RESULT: ABORT label=$LABEL the injected ledger-open failure did not refuse the mount evidence=$OUT"; exit 2 ;; esac
    timed "$A" 110 "$OUT/mount2.txt" "the mount after the refusal on $A" "$MOUNT"
    echo "  $A mount again: $(rcms "$OUT/mount2.txt")"
    m2=$(rcms "$OUT/mount2.txt"); m2ms=${m2##*MS=}
    # the control's mount after the refusal is what it must reproduce (graded below)
    if [ "$ARM" = 1 ]; then
        case "$m2" in RC=0\ *) [ "$m2ms" -lt 30000 ] || failed="$failed $A's mount after the refusal took ${m2ms} ms;" ;; *) failed="$failed $A's mount after the refusal: $m2;" ;; esac
    fi
    ;;
esac

window_into "$OUT/kmsg_$A.txt" "$A" 30 "$MARK" "$KF"
rs 20 "$A" "kill \$(cat $KF.pid) 2>/dev/null; rm -f $KF $KF.pid" > /dev/null
case "$PART" in
1|3)
    restart_b ;;
*)
    window_into "$OUT/kmsg_$B.txt" "$B" 30 "$MARK" "$KF"
    rs 20 "$B" "kill \$(cat $KF.pid) 2>/dev/null; rm -f $KF $KF.pid" > /dev/null ;;
esac
K="$OUT/kmsg_$A.txt"
# hung-task reports count: the injected holds sleep in 1 s slices, so a report
# is a real stall, not the hold (lapq_tdw1 laps 8/10/18 were the old whole-hold sleep)
count_file_into fault "$K" 'BUG:\|Oops\|hutting down filesystem\|MX-DOUBLEGRANT\|P131-SELF-FENCE\|P-PR-SELFFENCE\|P278-HB-STALL\|blocked for more than\|Corruption'
# B's log is captured only in the parts that keep B up (1 and 3 destroy it)
faultb=0
case "$PART" in 1|3) ;; *)
    count_file_into faultb "$OUT/kmsg_$B.txt" 'BUG:\|Oops\|hutting down filesystem\|MX-DOUBLEGRANT\|blocked for more than\|Corruption' ;;
esac
case "$PART" in
1)
    count_file_into hold "$K" 'P-FENCE-PROVE-HOLD'
    count_file_into holdb "$K" "P-FENCE-PROVE-HOLD slot=$SLOT_B "
    count_file_into ybound "$K" 'P-TCPDEATH-YIELD-BOUND'
    count_file_into yown "$K" 'P-TCPDEATH-YIELD-OWN-PROVE'
    count_file_into yres "$K" 'P-TCPDEATH-YIELD-RESOLVED'
    count_file_into yrespend "$K" "P-TCPDEATH-YIELD-RESOLVED node=[0-9]* slot=$SLOT_B .*a recovery is pending"
    count_file_into certb "$K" "P236-FENCE-CERTIFIED slot=$SLOT_B "
    count_file_into unproven "$K" 'KEY_ABSENT_UNPROVEN'
    l_hold=$(first_line "$K" "P-FENCE-PROVE-HOLD slot=$SLOT_B ")
    l_bound=$(first_line "$K" 'P-TCPDEATH-YIELD-BOUND')
    l_cert=$(first_line "$K" "P236-FENCE-CERTIFIED slot=$SLOT_B ")
    echo "TCPDW counts part=1 arm=$ARM slot_A=$SLOT_A slot_B=$SLOT_B prove_hold=$hold prove_hold_B=$holdb yield_bound=$ybound yield_own_prove=$yown yield_resolved=$yres yield_resolved_pending_B=$yrespend cert_B=$certb key_absent_unproven=$unproven A_fault=$fault lines: hold=$l_hold bound=$l_bound cert=$l_cert"
    [ "$hold" -ge 1 ] || { echo "RESULT: ABORT label=$LABEL no P-FENCE-PROVE-HOLD on $A: its prove never ran in the window evidence=$OUT"; exit 2; }
    [ "$holdb" -ge 1 ] || { echo "RESULT: ABORT label=$LABEL VACUOUS: the held prove was not for B's slot $SLOT_B evidence=$OUT"; exit 2; }
    if [ "$ARM" = 0 ]; then
        if [ "$ybound" -lt 1 ]; then
            failed="$failed CONTROL did not reproduce: no P-TCPDEATH-YIELD-BOUND;"
        elif [ "$l_bound" -lt "$l_hold" ] || { [ "$l_cert" -gt 0 ] && [ "$l_cert" -lt "$l_bound" ]; }; then
            failed="$failed CONTROL did not reproduce: the BOUND (line $l_bound) was not beside the held prove (hold line $l_hold, B's certificate line $l_cert);"
        fi
    else
        [ "$ybound" = 0 ] || failed="$failed $ybound P-TCPDEATH-YIELD-BOUND with the fix on;"
        [ "$yown" -ge 1 ] || failed="$failed no P-TCPDEATH-YIELD-OWN-PROVE (the fix never met the window);"
        [ "$yrespend" -ge 1 ] || failed="$failed the yield for B's slot never resolved on 'a recovery is pending';"
        [ "$certb" -ge 1 ] || failed="$failed no P236-FENCE-CERTIFIED for B's slot $SLOT_B in the window;"
        [ "$unproven" = 0 ] || failed="$failed $unproven KEY_ABSENT_UNPROVEN with the fix on;"
    fi
    ;;
2)
    count_file_into rearm "$K" 'P-UNWIND-PR-REARM'
    count_file_into run1 "$K" 'P-UNWIND-PR-REARM .*worker_running=1'
    count_file_into run0 "$K" 'P-UNWIND-PR-REARM .*worker_running=0'
    count_file_into refused "$K" 'P304-PR-WORKER-START-REFUSED'
    echo "TCPDW counts part=2 arm=$ARM rearm=$rearm worker_running_1=$run1 worker_running_0=$run0 start_refused=$refused A_fault=$fault"
    [ "$rearm" -ge 1 ] || { echo "RESULT: ABORT label=$LABEL no P-UNWIND-PR-REARM: the refusal did not reach err_disklock with the injector evidence=$OUT"; exit 2; }
    if [ "$ARM" = 0 ]; then
        [ "$run1" -ge 1 ] || failed="$failed CONTROL did not reproduce: worker_running=1 missing (a start that returned early is VACUOUS, see the line);"
    else
        [ "$run0" -ge 1 ] && [ "$run1" = 0 ] || failed="$failed the fix let a worker start after the last stop;"
        [ "$refused" -ge 1 ] || failed="$failed no P304-PR-WORKER-START-REFUSED;"
    fi
    ;;
3)
    count_file_into dhold "$K" "P309-DEATH-FENCE-DRAIN-HOLD slot=$SLOT_B "
    count_file_into inline "$K" 'P309-DEATH-FENCE-INLINE'
    count_file_into inlineb "$K" "P309-DEATH-FENCE-INLINE slot=$SLOT_B "
    count_file_into coal "$K" 'P309-DEATH-FENCE-COALESCED'
    count_file_into qbeh "$K" 'P309-DEATH-FENCE-QUEUED-BEHIND'
    count_file_into rerun "$K" 'P309-DEATH-FENCE-RERUN'
    count_file_into certb "$K" "P236-FENCE-CERTIFIED slot=$SLOT_B "
    count_file_into p163b "$K" "P163-RECOVERY-COMPLETE slot=$SLOT_B "
    l_prove=$(first_line "$K" "P-TCPDEATH-PROVE node=[0-9]* slot=$SLOT_B ")
    l_dhold=$(first_line "$K" "P309-DEATH-FENCE-DRAIN-HOLD slot=$SLOT_B ")
    l_second=$(first_line "$K" "P309-DEATH-FENCE-INLINE slot=$SLOT_B \|P309-DEATH-FENCE-COALESCED slot=$SLOT_B \|P309-DEATH-FENCE-QUEUED-BEHIND slot=$SLOT_B ")
    echo "TCPDW counts part=3 arm=$ARM slot_A=$SLOT_A slot_B=$SLOT_B drain_hold_B=$dhold inline=$inline inline_B=$inlineb coalesced=$coal queued_behind=$qbeh rerun=$rerun cert_B=$certb recovered_B=$p163b A_fault=$fault lines: tcpdeath_prove=$l_prove drain_hold=$l_dhold second_handover=$l_second"
    [ "$dhold" -ge 1 ] || { echo "RESULT: ABORT label=$LABEL no P309-DEATH-FENCE-DRAIN-HOLD for B's slot: nothing was pending to hold evidence=$OUT"; exit 2; }
    if [ "$l_prove" = 0 ] || [ "$l_second" = 0 ] || [ "$l_prove" -gt "$l_dhold" ] || [ "$l_dhold" -gt "$l_second" ]; then
        echo "RESULT: ABORT label=$LABEL VACUOUS: the TCP death's handover did not come first (P-TCPDEATH-PROVE line $l_prove, drain hold line $l_dhold, second handover line $l_second) evidence=$OUT"; exit 2
    fi
    if [ "$ARM" = 0 ]; then
        [ "$inlineb" -ge 1 ] || failed="$failed CONTROL did not reproduce: no P309-DEATH-FENCE-INLINE for B's slot;"
    else
        [ "$inline" = 0 ] || failed="$failed $inline P309-DEATH-FENCE-INLINE with the fix on;"
        [ $((coal + qbeh)) -ge 1 ] || failed="$failed no COALESCED/QUEUED-BEHIND (the second handover never met the pending one);"
        [ "$qbeh" -le "$rerun" ] || failed="$failed a queued-behind handover never ran (queued_behind=$qbeh rerun=$rerun);"
        [ "$certb" -ge 1 ] || failed="$failed no P236-FENCE-CERTIFIED for B's slot $SLOT_B in the window;"
        [ "$certb" -le $((1 + rerun)) ] || failed="$failed $certb certificates for B's slot from $((1 + rerun)) fence bodies;"
        [ "$p163b" -ge 1 ] || failed="$failed no P163-RECOVERY-COMPLETE for B's slot $SLOT_B in the window;"
    fi
    ;;
4)
    count_file_into rearm "$K" 'P-SHUTDOWN-PR-REARM'
    count_file_into run1 "$K" 'P-SHUTDOWN-PR-REARM .*worker_running=1'
    count_file_into run0 "$K" 'P-SHUTDOWN-PR-REARM .*worker_running=0'
    count_file_into nodl "$K" 'P-SHUTDOWN-PR-REARM .*disklock=0'
    count_file_into refused "$K" 'P304-PR-WORKER-START-REFUSED'
    count_file_into areject "$K" 'P-DBG-SLIFE-REFUSE-INJECTED'
    count_file_into srefused "$K" 'P-SLIFE-REFUSED'
    count_file_into nopr "$K" 'P-SHUTDOWN-PR-REARM .* scsipr=0 noscsi=0 '
    echo "TCPDW counts part=4 arm=$ARM slife_injected=$areject slife_refused=$srefused rearm=$rearm worker_running_1=$run1 worker_running_0=$run0 disklock_0=$nodl no_pr_context=$nopr start_refused=$refused A_fault=$fault"
    [ "$areject" -ge 1 ] && [ "$srefused" -ge 1 ] || { echo "RESULT: ABORT label=$LABEL no P-DBG-SLIFE-REFUSE-INJECTED + P-SLIFE-REFUSED: the mount did not fail through the slice-claim refusal (out_filestream_unmount) evidence=$OUT"; exit 2; }
    [ "$rearm" -ge 1 ] || { echo "RESULT: ABORT label=$LABEL no P-SHUTDOWN-PR-REARM: the refused mount's teardown never reached the injector evidence=$OUT"; exit 2; }
    [ "$nodl" = 0 ] || { echo "RESULT: ABORT label=$LABEL VACUOUS: the disklock was already gone at the injector, so the start returned early for another reason evidence=$OUT"; exit 2; }
    [ "$nopr" = 0 ] || { echo "RESULT: ABORT label=$LABEL VACUOUS: no PR context at the injector (scsipr=0 noscsi=0), so the start returned at its first check evidence=$OUT"; exit 2; }
    if [ "$ARM" = 0 ]; then
        [ "$run1" -ge 1 ] || failed="$failed CONTROL did not reproduce: worker_running=1 missing (a start that returned early is VACUOUS, see the line);"
    else
        [ "$run0" -ge 1 ] && [ "$run1" = 0 ] || failed="$failed the fix let a worker start after the shutdown's join;"
        [ "$refused" -ge 1 ] || failed="$failed no P304-PR-WORKER-START-REFUSED;"
    fi
    ;;
5)
    count_file_into inj "$K" 'P-TAUTH-OPEN-FAIL-INJECTED'
    count_file_into injr1 "$K" 'P-TAUTH-OPEN-FAIL-INJECTED .*retire_running=1 pr_running=1'
    count_file_into trefuse "$K" 'P-TAUTH-MOUNT-REFUSE'
    count_file_into dwit "$K" 'P-REFUSAL-DESTROY-WITNESS'
    # the fields only: each witness's own explanation ends '(...; pr_running=1 =
    # a PR worker would run ...)', which an unanchored '.*pr_running=1' counted
    # (lapq_tdp2 lap 31's false FAIL)
    count_file_into dwitc "$K" 'P-REFUSAL-DESTROY-WITNESS node=[0-9]* where=tauth-in-place pr_running=1 '
    count_file_into dwitf "$K" 'P-REFUSAL-DESTROY-WITNESS node=[0-9]* where=err_disklock pr_running=0 '
    count_file_into dwit1 "$K" 'P-REFUSAL-DESTROY-WITNESS node=[0-9]* where=[^ ]* pr_running=1 '
    count_file_into wit "$K" 'P-REFUSAL-RETIRE-WITNESS'
    count_file_into wit1 "$K" 'P-REFUSAL-RETIRE-WITNESS node=[0-9]* retire_running=1 '
    count_file_into wit0 "$K" 'P-REFUSAL-RETIRE-WITNESS node=[0-9]* retire_running=0 '
    echo "TCPDW counts part=5 arm=$ARM injected=$inj injected_both_running=$injr1 tauth_refuse=$trefuse destroy_witness=$dwit destroy_inplace_pr1=$dwitc destroy_errdisklock_pr0=$dwitf destroy_pr1=$dwit1 retire_witness=$wit retire_running_1=$wit1 retire_running_0=$wit0 A_fault=$fault"
    [ "$inj" -ge 1 ] || { echo "RESULT: ABORT label=$LABEL no P-TAUTH-OPEN-FAIL-INJECTED: the mount never reached the ledger open (no ledger region, or refused earlier) evidence=$OUT"; exit 2; }
    [ "$injr1" -ge 1 ] || { echo "RESULT: ABORT label=$LABEL VACUOUS: the retire worker and the PR worker were not both running at the refusal (no SCSI PR on this mount, or the PR worker did not start), so there was nothing to mishandle evidence=$OUT"; exit 2; }
    [ "$trefuse" -ge 1 ] || { echo "RESULT: ABORT label=$LABEL no P-TAUTH-MOUNT-REFUSE after the injection evidence=$OUT"; exit 2; }
    [ "$dwit" = 1 ] || { echo "RESULT: ABORT label=$LABEL $dwit P-REFUSAL-DESTROY-WITNESS lines, not 1: the refusal did not reach exactly one disklock destroy evidence=$OUT"; exit 2; }
    [ "$wit" -ge 1 ] || { echo "RESULT: ABORT label=$LABEL no P-REFUSAL-RETIRE-WITNESS: the refusal never reached err_scsipr (a quarantine returns before it) evidence=$OUT"; exit 2; }
    if [ "$ARM" = 0 ]; then
        [ "$dwitc" -ge 1 ] || failed="$failed CONTROL did not reproduce: the in-place destroy did not find the PR worker running;"
        [ "$wit1" -ge 1 ] || failed="$failed CONTROL did not reproduce: the retire worker was not running at err_scsipr;"
    else
        [ "$dwitf" -ge 1 ] && [ "$dwit1" = 0 ] || failed="$failed the disklock was destroyed with the PR worker still running (or not at err_disklock);"
        [ "$wit0" -ge 1 ] && [ "$wit1" = 0 ] || failed="$failed the refusal reached err_scsipr with the retire worker still running;"
    fi
    ;;
8)
    count_file_into inj "$K" 'P-CLAIM-SLOT-FAIL-INJECTED'
    count_file_into injr1 "$K" 'P-CLAIM-SLOT-FAIL-INJECTED node=[0-9]* retire_running=1 pr_running=1 death_running=1 '
    count_file_into crefuse "$K" 'refusing to derive an unclaimed slot'
    count_file_into rel "$K" 'P-REFUSAL-SLOT-RELEASE'
    # the fields only, as part 5 (the witness's own explanation carries 'pr_running=1 =')
    count_file_into dwit "$K" 'P-REFUSAL-DESTROY-WITNESS'
    # the death thread too: the record names its join, and the old order destroyed
    # the disklock with it running
    count_file_into dwitc "$K" 'P-REFUSAL-DESTROY-WITNESS node=[0-9]* where=unclaimed-in-place pr_running=1 death_running=1 '
    count_file_into dwitf "$K" 'P-REFUSAL-DESTROY-WITNESS node=[0-9]* where=err_disklock pr_running=0 death_running=0 '
    count_file_into dwit1 "$K" 'P-REFUSAL-DESTROY-WITNESS node=[0-9]* where=[^ ]* pr_running=1 '
    count_file_into wit "$K" 'P-REFUSAL-RETIRE-WITNESS'
    count_file_into wit1 "$K" 'P-REFUSAL-RETIRE-WITNESS node=[0-9]* retire_running=1 '
    count_file_into wit0 "$K" 'P-REFUSAL-RETIRE-WITNESS node=[0-9]* retire_running=0 '
    echo "TCPDW counts part=8 arm=$ARM injected=$inj injected_both_running=$injr1 unclaimed_refuse=$crefuse slot_release=$rel destroy_witness=$dwit destroy_inplace_pr1=$dwitc destroy_errdisklock_pr0=$dwitf destroy_pr1=$dwit1 retire_witness=$wit retire_running_1=$wit1 retire_running_0=$wit0 A_fault=$fault"
    [ "$inj" -ge 1 ] || { echo "RESULT: ABORT label=$LABEL no P-CLAIM-SLOT-FAIL-INJECTED: the mount never reached the slot claim (unsliced volume, a bootstrap owner's adoption, or refused earlier) evidence=$OUT"; exit 2; }
    [ "$injr1" -ge 1 ] || { echo "RESULT: ABORT label=$LABEL VACUOUS: the retire worker, the PR worker and the death thread were not all running at the refusal, so there was nothing to mishandle evidence=$OUT"; exit 2; }
    [ "$crefuse" -ge 1 ] || { echo "RESULT: ABORT label=$LABEL no 'refusing to derive an unclaimed slot' after the injection evidence=$OUT"; exit 2; }
    [ "$rel" = 0 ] || { echo "RESULT: ABORT label=$LABEL $rel P-REFUSAL-SLOT-RELEASE: the refusal took another arm (nothing was claimed to release) evidence=$OUT"; exit 2; }
    [ "$dwit" = 1 ] || { echo "RESULT: ABORT label=$LABEL $dwit P-REFUSAL-DESTROY-WITNESS lines, not 1: the refusal did not reach exactly one disklock destroy evidence=$OUT"; exit 2; }
    [ "$wit" -ge 1 ] || { echo "RESULT: ABORT label=$LABEL no P-REFUSAL-RETIRE-WITNESS: the refusal never reached err_scsipr (a quarantine returns before it) evidence=$OUT"; exit 2; }
    if [ "$ARM" = 0 ]; then
        [ "$dwitc" -ge 1 ] || failed="$failed CONTROL did not reproduce: the in-place destroy did not find the PR worker and the death thread running;"
        [ "$wit1" -ge 1 ] || failed="$failed CONTROL did not reproduce: the retire worker was not running at err_scsipr;"
    else
        [ "$dwitf" -ge 1 ] && [ "$dwit1" = 0 ] || failed="$failed the disklock was destroyed with the PR worker or the death thread still running (or not at err_disklock);"
        [ "$wit0" -ge 1 ] && [ "$wit1" = 0 ] || failed="$failed the refusal reached err_scsipr with the retire worker still running;"
    fi
    ;;
9|10)
    if [ "$PART" = 9 ]; then
        WHERE=init-refusal
        count_file_into inj "$K" 'P-TAUTH-OPEN-FAIL-INJECTED'
        count_file_into refuse "$K" 'P-TAUTH-MOUNT-REFUSE'
        count_file_into rel1 "$K" 'P-REFUSAL-SLOT-RELEASE .* slice_adopted=[01] released=1 rc=0 '
    else
        WHERE=shutdown
        count_file_into inj "$K" 'P-DBG-SLIFE-REFUSE-INJECTED'
        count_file_into refuse "$K" 'P-SLIFE-REFUSED'
        rel1=-
    fi
    count_file_into fw "$K" 'P-REFUSAL-UNREGISTER-FLUSH node=[0-9]* where='
    count_file_into fwarm "$K" "P-REFUSAL-UNREGISTER-FLUSH node=[0-9]* where=$WHERE switch=$ARM "
    count_file_into fw0 "$K" "P-REFUSAL-UNREGISTER-FLUSH node=[0-9]* where=$WHERE switch=[01] flushed=0 "
    count_file_into fw1 "$K" "P-REFUSAL-UNREGISTER-FLUSH node=[0-9]* where=$WHERE switch=[01] flushed=1 rc=0 registered=1 "
    count_file_into fwreg "$K" "P-REFUSAL-UNREGISTER-FLUSH node=[0-9]* where=$WHERE switch=[01] flushed=[01] rc=[-0-9]* registered=1 "
    count_file_into unreg "$K" 'scsipr: unregistered key'
    l_fw=$(first_line "$K" "P-REFUSAL-UNREGISTER-FLUSH node=[0-9]* where=$WHERE ")
    # the unregister that follows the witness (the clean unmount before the refused
    # mount unregisters too, earlier in the window)
    l_unreg=0; l_sync=0
    if [ "$l_fw" -gt 0 ]; then
        l=$(tail -n +"$l_fw" "$K" | LC_ALL=C grep -an 'scsipr: unregistered key' | head -1 | cut -d: -f1)
        [ -n "$l" ] && l_unreg=$(( l_fw + l - 1 ))
    fi
    syncref=0; prefail=0
    # a refused SYNCHRONIZE CACHE between the witness and the unregister: the fix
    # arm's flushed=1 rc=0 must be a flush the target took (rc 0 alone would also
    # read 0 for a device that completes an empty flush locally)
    if [ "$l_fw" -gt 0 ] && [ "$l_unreg" -gt "$l_fw" ]; then
        prefail=$(sed -n "${l_fw},${l_unreg}p" "$K" | LC_ALL=C grep -ac 'CDB: Synchronize Cache')
    fi
    if [ "$l_unreg" -gt 0 ]; then
        syncref=$(tail -n +"$l_unreg" "$K" | LC_ALL=C grep -ac 'CDB: Synchronize Cache')
        l=$(tail -n +"$l_unreg" "$K" | LC_ALL=C grep -an 'CDB: Synchronize Cache' | head -1 | cut -d: -f1)
        [ -n "$l" ] && l_sync=$(( l_unreg + l - 1 ))
    fi
    echo "TCPDW counts part=$PART arm=$ARM injected=$inj refused=$refuse slot_released_1=$rel1 flush_witness=$fw flush_witness_this_arm=$fwarm flushed_0=$fw0 flushed_1_rc0=$fw1 unregistered=$unreg pre_unregister_flush_refused=$prefail teardown_flush_refused=$syncref A_fault=$fault lines: flush_witness=$l_fw unregister_after=$l_unreg sync_refused_after=$l_sync"
    [ "$inj" -ge 1 ] && [ "$refuse" -ge 1 ] || { echo "RESULT: ABORT label=$LABEL the injected refusal ($inj) or its refusal line ($refuse) is missing evidence=$OUT"; exit 2; }
    [ "$PART" = 10 ] || [ "$rel1" = 1 ] || { echo "RESULT: ABORT label=$LABEL VACUOUS: the refused mount did not release its slot (released=1 rc=0), so no compare-and-write preceded the flush evidence=$OUT"; exit 2; }
    [ "$fw" = 1 ] && [ "$fwarm" = 1 ] || { echo "RESULT: ABORT label=$LABEL $fw P-REFUSAL-UNREGISTER-FLUSH lines ($fwarm where=$WHERE switch=$ARM), not exactly one: the refusal did not unregister through that teardown evidence=$OUT"; exit 2; }
    [ "$fwreg" = 1 ] || { echo "RESULT: ABORT label=$LABEL VACUOUS: the refused mount held no live registration at the witness, so there was no unregister to order the flush before evidence=$OUT"; exit 2; }
    [ "$l_unreg" -gt 0 ] || { echo "RESULT: ABORT label=$LABEL no 'scsipr: unregistered key' after the flush witness evidence=$OUT"; exit 2; }
    if [ "$ARM" = 0 ]; then
        [ "$fw0" = 1 ] || failed="$failed CONTROL flushed before the unregister (flushed=0 missing);"
        [ "$syncref" -ge 1 ] || failed="$failed CONTROL did not reproduce: no SYNCHRONIZE CACHE refused after the unregister;"
    else
        [ "$fw1" = 1 ] || failed="$failed the refused mount's flush before the unregister did not run or failed (flushed=1 rc=0 missing);"
        [ "$prefail" = 0 ] || failed="$failed $prefail SYNCHRONIZE CACHE refused between the flush witness and the unregister;"
    fi
    ;;
6)
    count_file_into inj "$K" 'P-TAUTH-OPEN-FAIL-INJECTED'
    count_file_into trefuse "$K" 'P-TAUTH-MOUNT-REFUSE'
    count_file_into rel "$K" 'P-REFUSAL-SLOT-RELEASE'
    count_file_into relarm "$K" "P-REFUSAL-SLOT-RELEASE node=[0-9]* slot=[0-9]* switch=$ARM "
    count_file_into relown "$K" 'P-REFUSAL-SLOT-RELEASE .* bootstrap_owner=1 '
    count_file_into noadopt "$K" 'P-REFUSAL-SLOT-RELEASE .* bootstrap_owner=[01] slice_adopted=0 released='
    count_file_into rel1 "$K" 'P-REFUSAL-SLOT-RELEASE .* slice_adopted=[01] released=1 rc=0 '
    count_file_into rel0 "$K" 'P-REFUSAL-SLOT-RELEASE .* slice_adopted=[01] released=0 rc='
    count_file_into keyheld_a "$K" 'KEY_HELD_BY_LIVE_MEMBER'
    count_file_into keyheld_b "$OUT/kmsg_$B.txt" 'KEY_HELD_BY_LIVE_MEMBER'
    count_file_into settled "$K" 'P305-RETIRE-SETTLED-OWN'
    count_file_into cdepart_b "$OUT/kmsg_$B.txt" 'P163-CLEAN-DEPART'
    echo "TCPDW counts part=6 arm=$ARM injected=$inj tauth_refuse=$trefuse slot_release=$rel slot_release_this_arm=$relarm bootstrap_owner_1=$relown slice_not_adopted=$noadopt released_1=$rel1 released_0=$rel0 key_held_by_live_member_A=$keyheld_a key_held_by_live_member_B=$keyheld_b retire_settled_own_A=$settled clean_depart_B=$cdepart_b A_fault=$fault"
    [ "$inj" -ge 1 ] || { echo "RESULT: ABORT label=$LABEL no P-TAUTH-OPEN-FAIL-INJECTED: the mount never reached the ledger open evidence=$OUT"; exit 2; }
    [ "$trefuse" -ge 1 ] || { echo "RESULT: ABORT label=$LABEL no P-TAUTH-MOUNT-REFUSE after the injection evidence=$OUT"; exit 2; }
    [ "$rel" = 1 ] && [ "$relarm" = 1 ] || { echo "RESULT: ABORT label=$LABEL $rel P-REFUSAL-SLOT-RELEASE lines ($relarm with switch=$ARM), not exactly one evidence=$OUT"; exit 2; }
    [ "$relown" = 0 ] || { echo "RESULT: ABORT label=$LABEL VACUOUS: the refused mount was the bootstrap owner, which keeps its slot in both arms evidence=$OUT"; exit 2; }
    [ "$noadopt" = 0 ] || { echo "RESULT: ABORT label=$LABEL VACUOUS: the claim reclaimed a predecessor's slot (slice not adopted), which is kept in both arms evidence=$OUT"; exit 2; }
    if [ "$ARM" = 0 ]; then
        [ "$rel0" = 1 ] || failed="$failed CONTROL did not leave the slot: released=0 missing;"
        case "$m2" in RC=0\ *) [ "$m2ms" -ge 30000 ] || failed="$failed CONTROL did not reproduce: the mount after the refusal was clean (${m2ms} ms);" ;; esac
    else
        [ "$rel1" = 1 ] || failed="$failed the refused mount's slot was not released (released=1 rc=0 missing);"
        [ "$keyheld_a" = 0 ] && [ "$keyheld_b" = 0 ] || failed="$failed a fence met the boot's key held by a live member (A $keyheld_a, B $keyheld_b);"
    fi
    ;;
7)
    count_file_into inj "$K" 'P291-ADMISSION-REFUSE-INJECTED'
    count_file_into wit "$K" 'P-UNWIND-LATE-PR switch='
    count_file_into witarm "$K" "P-UNWIND-LATE-PR switch=$ARM "
    count_file_into rel1 "$K" 'P-UNWIND-LATE-PR switch=1 key=0x[0-9a-f]* released=1 prret=0 '
    count_file_into logerr "$K" 'log I/O error\|P277-FINAL-FLUSH-FAILED\|P277-SLOT-RETAINED-UNMOUNT-DIRTY'
    count_file_into fsdown "$K" 'has been shut down'
    count_file_into keyheld_a "$K" 'KEY_HELD_BY_LIVE_MEMBER'
    count_file_into keyheld_b "$OUT/kmsg_$B.txt" 'KEY_HELD_BY_LIVE_MEMBER'
    count_file_into settled "$K" 'P305-RETIRE-SETTLED'
    echo "TCPDW counts part=7 arm=$ARM injected=$inj late_pr_witness=$wit late_pr_this_arm=$witarm released_1=$rel1 unwind_log_refused=$logerr fs_shut_down=$fsdown key_held_by_live_member_A=$keyheld_a key_held_by_live_member_B=$keyheld_b retire_settled_A=$settled A_fault=$fault"
    [ "$inj" -ge 1 ] || { echo "RESULT: ABORT label=$LABEL no P291-ADMISSION-REFUSE-INJECTED: the mount failed before its admission commit, not through out_unmount evidence=$OUT"; exit 2; }
    [ "$wit" = 1 ] && [ "$witarm" = 1 ] || { echo "RESULT: ABORT label=$LABEL $wit P-UNWIND-LATE-PR lines ($witarm with switch=$ARM), not exactly one evidence=$OUT"; exit 2; }
    if [ "$ARM" = 0 ]; then
        [ "$logerr" -ge 1 ] || failed="$failed CONTROL did not reproduce: the unwind's log was not refused;"
        case "$m2" in RC=0\ *) [ "$m2ms" -ge 30000 ] || failed="$failed CONTROL did not reproduce: the mount after the refusal was clean (${m2ms} ms);" ;; esac
    else
        [ "$rel1" = 1 ] || failed="$failed the failed mount's key was not retired after a released slot (released=1 prret=0 missing);"
        [ "$logerr" = 0 ] && [ "$fsdown" = 0 ] || failed="$failed the unwind's log was refused or the filesystem shut down ($logerr, $fsdown);"
        [ "$keyheld_a" = 0 ] && [ "$keyheld_b" = 0 ] || failed="$failed a fence met the boot's key held by a live member (A $keyheld_a, B $keyheld_b);"
    fi
    ;;
esac
# a fault or self-fence fails the FIX arm; in the control it is recorded (the
# window itself is what the control must show)
if [ "$fault" != 0 ]; then
    if [ "$ARM" = 1 ]; then failed="$failed fault/self-fence/heartbeat-stall line on $A ($fault);"
    else echo "  CONTROL: fault/self-fence/heartbeat-stall lines on $A: $fault (recorded)"; fi
fi
# an oops, hang or corruption on the peer fails either arm: neither part puts B
# in a window of its own
[ "$faultb" = 0 ] || failed="$failed fault/hung-task/corruption line on $B ($faultb);"
if [ -n "$failed" ]; then echo "RESULT: FAIL label=$LABEL part=$PART arm=$ARM:$failed evidence=$OUT"; exit 1; fi
echo "RESULT: PASS label=$LABEL part=$PART arm=$ARM evidence=$OUT"
exit 0
