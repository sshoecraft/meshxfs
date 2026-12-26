#!/bin/bash
# tests/inline_drain_unpin_lap.sh <configuration>
#
# The directed reproducer of D-INLINE-DRAIN-ABBA-UNDER-HELD-LOCKS at the unpin site: a fresh prep at <configuration>
# on the pool's two nodes with the arm's MXFS_EXTRA_MODARGS (inline_drain_held_punt=0 control, =1 fix), both kernel
# logs followed from a mark, a shared directory made on A (so its AG is one A allocates in), A creating files in it and
# B creating files in it and stat'ing it, then ONE injected allocation failure on A with the AGI held, then what A did.
#
# The site.  xfs_create pins the parent directory across xfs_dialloc and drops its ILOCK; when xfs_dialloc fails, the
# create unpins the parent (xfs_inode.c) with its transaction still live, and mxfs_inode_unpin
# (mxfs_clayer/pinned_resource.c) drains a release a peer's request left owed against the pin INLINE, in the create's
# task.  xfs_dialloc_try_ag can fail with the AGI it tried still locked and joined (its fall-through after a failed
# pick).  The parent is a directory, its release's whole-AG AIL push (xfs_mxfs_bast.c) waits for every item of its AG,
# and xfsaild cannot write the AGI the create holds locked: the create waits on itself, for ever.
#
# The injector (TEST ONLY, xfs/libxfs/xfs_ialloc.c dbg_dialloc_fail_held_n / _ms): the next allocation visit of the
# parent's own AG with its AGI in the AIL holds the AGI HOLD_MS (B's request for the directory lands meanwhile and is
# deferred against the pin), then fails EIO with the AGI still locked, and arms the parent's release, if the
# injecting task drains it, to take its whole-AG push once (the push a directory with residue after the durability
# pass takes; xfs_mxfs_ag_unlock.c mxfs_dbg_dirpush_arm).  The transaction is clean: the create's cancel writes
# nothing and the create fails EIO.  Up to TRIES injections, one at a time, until one reaches the drain.
#
# Counted (both nodes, read before and after): dbg_dialloc_fail_held_fired, inline_drain_unpin_n / _held_n /
# _punt_n, dbg_dirpush_n, agpush_long_n (an unbounded whole-AG push still finding items after ~5 s, with jinfo=1 when
# the waiting task has a transaction live), inline_drain_held_punt.
#
# Prints IDU_ lines and one verdict:
#   EXPOSED  an injection fired on A and A's inline_drain_unpin_held_n rose: the unpin reached the drain with the
#            create's transaction live, and a P-INLINE-DRAIN-UNPIN line on A says held_bufs>=1 (the AGI).
#   ARM=control:  RESULT: PASS (reproduced) when exposed with verdict=inline AND P-AGPUSH-LONG ... jinfo=1 on A (with
#            P-DBG-DIRPUSH-FORCED reported beside it) AND A's create loop made no progress for OBS_S seconds after the injection: the drain
#            waited on the AGI its own task holds.  RESULT: FAIL when exposed inline and A went on (no long push, A
#            progressed): the cycle did not close.
#   ARM=fix:  RESULT: PASS (clean) when exposed with verdict=punt (inline_drain_unpin_punt_n rose), no P-AGPUSH-LONG
#            with jinfo=1, A progressed after the injection, no task in D sleep in the filesystem, no fault line, both
#            unmounts rc 0 and a cold chk_mxfs -n rc 0.  RESULT: FAIL otherwise.
#   RESULT: INVALID  no injection reached the drain (not exposed), the arm's read-back does not match ARM, or a setup
#            step failed.
# A control lap that reproduces leaves A's create task (and with it the directory) wedged for good; the lap does not
# unmount then, and the next prep power-cycles the node (run.sh prep_cluster escalation).
#
# Bound for a lap queue line (derived): prep 300 s + followers/counters 40 s + mkdir/start 20 s + warm WARM_S (10)
# + TRIES (3) x (HOLD_MS 1.5 s + fire wait FIRE_S 30 s + check 10 s) 125 s + observation OBS_S (25) + stop/census/
# counters/logs 130 s + unmounts 80 s + chk 130 s = 860 s; line bound 900 s.
set -u
CONFIG=${1:-}
[ -n "$CONFIG" ] || { echo "RESULT: INVALID usage: ARM=control|fix $0 <configuration>"; exit 2; }
ARM=${ARM:-}
case "$ARM" in control|fix) ;; *) echo "RESULT: INVALID ARM must be control or fix (got '$ARM')"; exit 2 ;; esac
[ -n "${MXFS_POOL_NODES:-}" ] || { echo "RESULT: INVALID no pool nodes: run it from a lap queue with '#@pool 2' (tests/lap_queue.sh)"; exit 2; }
cd "$(dirname "$0")/.." || exit 2
IFS=, read -r A B extra <<<"$MXFS_POOL_NODES"
[ -n "$A" ] && [ -n "$B" ] && [ -z "${extra:-}" ] || { echo "RESULT: INVALID the pool handed [$MXFS_POOL_NODES], not two nodes"; exit 2; }
AA=$(tools/mxfs_lab.sh addr "$A") && BA=$(tools/mxfs_lab.sh addr "$B") || { echo "RESULT: INVALID no address for $A or $B"; exit 2; }
SSH=tools/mxfs_sshpass.sh
P=/sys/module/mxfs/parameters
MNT=${MXFS_MNT:-/mnt/shared}
HOLD_MS=${HOLD_MS:-1500}
WARM_S=${WARM_S:-10}
FIRE_S=${FIRE_S:-30}
OBS_S=${OBS_S:-25}
TRIES=${TRIES:-3}
WL_S=${WL_S:-400}		# the workloads' own end, past every phase above; stopped earlier by pid
stamp=$(date -u +%Y%m%dT%H%M%SZ)
EV="/mxfs/evidence/inline_drain_unpin/${stamp}_${CONFIG//\//-}_${ARM}_${A}-${B}"
mkdir -p "$EV" || { echo "RESULT: INVALID cannot make $EV"; exit 2; }
MARK="IDU-$stamp-$$"
KL=/root/idu_$stamp.kmsg
DIR="$MNT/idu_$stamp"
# the workload's own files: a prefix the kernel-log follower's file ($KL) does not share, since the start clears $W.*
W=/root/iduwl_$stamp
echo "IDU_LAP_START config=$CONFIG arm=$ARM A=$A B=$B modargs='${MXFS_EXTRA_MODARGS:-}' hold_ms=$HOLD_MS evidence=$EV $(date -u +%FT%TZ)"

rcmd() {  # <addr> <seconds> <outfile> <command>
    timeout "$2" "$SSH" "$1" "$4" < /dev/null > "$3" 2>&1
}
val() {  # <file> <key> -> the value of 'IDU_<tag> key=value' lines
    grep -a -o " $2=[^ ]*" "$1" | head -1 | cut -d= -f2
}

MXFS_FORCE_PREP=1 ./run.sh "$CONFIG" --pool prep_cluster < /dev/null > "$EV/prep.log" 2>&1
prep_rc=$?
tail -2 "$EV/prep.log"
[ "$prep_rc" = 0 ] || { echo "RESULT: INVALID prep failed (rc=$prep_rc)"; exit 3; }

CTRS="inline_drain_held_punt dbg_dialloc_fail_held_n dbg_dialloc_fail_held_ms dbg_dialloc_fail_held_fired inline_drain_unpin_n inline_drain_unpin_held_n inline_drain_unpin_punt_n dbg_dirpush_n agpush_long_n inline_drain_held_n inline_drain_dir_n inline_drain_dir_punt_n"
ctrline() {  # <tag> -> a remote command printing one IDU_<tag> line with every counter
    echo "echo IDU_$1 \$(for k in $CTRS; do echo \$k=\$(cat $P/\$k 2>/dev/null || echo absent); done)"
}
for n in A B; do
    if [ $n = A ]; then addr=$AA; else addr=$BA; fi
    rcmd "$addr" 20 "$EV/follow_$n.txt" "rm -f $KL $KL.pid; nohup setsid sh -c 'echo \$\$ > $KL.pid; exec cat /dev/kmsg > $KL' > /dev/null 2>&1 < /dev/null & sleep 1; echo IDU_FOLLOW pid=\$(cat $KL.pid 2>/dev/null)"
    grep -aq '^IDU_FOLLOW pid=[0-9]' "$EV/follow_$n.txt" || { echo "RESULT: INVALID no kernel-log follower on $n"; exit 4; }
    rcmd "$addr" 20 "$EV/pre_$n.txt" "echo '$MARK' > /dev/kmsg; echo IDU_SRC srcversion=\$(cat /sys/module/mxfs/srcversion) dev=\$(findmnt -n -o SOURCE $MNT); $(ctrline PRE)"
    grep -aq 'dbg_dialloc_fail_held_fired=absent' "$EV/pre_$n.txt" && { echo "RESULT: INVALID $n's module has no dbg_dialloc_fail_held_fired (wrong build)"; exit 4; }
    grep -a '^IDU_' "$EV/pre_$n.txt" | tr '\n' ' ' | sed "s/^/IDU_PRE_$n /"; echo
done
punt_rb=$(val "$EV/pre_A.txt" inline_drain_held_punt)
want=0; [ "$ARM" = fix ] && want=1
[ "$punt_rb" = "$want" ] || { echo "RESULT: INVALID arm=$ARM but A reads inline_drain_held_punt=$punt_rb"; exit 4; }
DEV=$(grep -a -o 'dev=[^ ]*' "$EV/pre_A.txt" | head -1 | cut -d= -f2)

# The workloads: each node creates files in the shared directory, one create per loop pass, and writes its pass count
# to a progress file; B also stats the directory every pass.  Pids recorded to stop them by pid.  The create is
# 'true > file', not ': > file': a failed redirection on ':' (a special builtin) ends a POSIX shell, so the injected
# EIO killed the loop and read as a stall (lapq_idu1 F1/F2, createfails=0, no task in D sleep).
rcmd "$AA" 20 "$EV/mkdir.txt" "mkdir -p $DIR && echo IDU_DIR ino=\$(stat -c %i $DIR)"
grep -aq '^IDU_DIR ino=[0-9]' "$EV/mkdir.txt" || { echo "RESULT: INVALID cannot make $DIR on A"; exit 4; }
DINO=$(val "$EV/mkdir.txt" ino)
echo "IDU_DIR dir=$DIR ino=$DINO"
for n in A B; do
    if [ $n = A ]; then addr=$AA; extra_op=""; else addr=$BA; extra_op="stat $DIR > /dev/null 2>&1;"; fi
    rcmd "$addr" 20 "$EV/start_$n.txt" "rm -f $W.*; nohup setsid timeout $WL_S sh -c 'echo \$\$ > $W.pid; i=0; while :; do i=\$((i+1)); true > $DIR/${n}_\$i 2>> $W.err || echo createfail \$i >> $W.err; $extra_op echo \$i > $W.prog; done' > /dev/null 2>&1 < /dev/null & sleep 2; echo IDU_START pid=\$(cat $W.pid 2>/dev/null) prog=\$(cat $W.prog 2>/dev/null)"
    grep -aq '^IDU_START pid=[0-9]' "$EV/start_$n.txt" || { echo "RESULT: INVALID the workload did not start on $n"; exit 4; }
done
sleep "$WARM_S"

# Inject on A, one at a time, until an injection reaches the drain (inline_drain_unpin_held_n rises).
exposed=0; tries=0; t_fire=0
h0=$(val "$EV/pre_A.txt" inline_drain_unpin_held_n)
f0=$(val "$EV/pre_A.txt" dbg_dialloc_fail_held_fired)
while [ "$tries" -lt "$TRIES" ] && [ "$exposed" = 0 ]; do
    tries=$((tries + 1))
    rcmd "$AA" 15 "$EV/arm_$tries.txt" "echo $HOLD_MS > $P/dbg_dialloc_fail_held_ms && echo 1 > $P/dbg_dialloc_fail_held_n && echo IDU_ARMED try=$tries"
    grep -aq IDU_ARMED "$EV/arm_$tries.txt" || { echo "RESULT: INVALID cannot arm the injector on A"; exit 4; }
    fired=0; waited=0
    while [ "$waited" -lt "$FIRE_S" ]; do
        sleep 2; waited=$((waited + 2))
        rcmd "$AA" 10 "$EV/fire.txt" "echo IDU_FIRE fired=\$(cat $P/dbg_dialloc_fail_held_fired) held=\$(cat $P/inline_drain_unpin_held_n) prog=\$(cat $W.prog 2>/dev/null)"
        f=$(val "$EV/fire.txt" fired)
        case "$f" in ''|*[!0-9]*) continue ;; esac
        if [ "$f" -gt "$f0" ]; then fired=1; break; fi
    done
    [ "$fired" = 1 ] || { echo "IDU_TRY try=$tries fired=0 waited=${waited}s"; continue; }
    t_fire=$(date +%s)
    sleep $(( HOLD_MS / 1000 + 3 ))
    rcmd "$AA" 10 "$EV/check_$tries.txt" "echo IDU_CHECK fired=\$(cat $P/dbg_dialloc_fail_held_fired) held=\$(cat $P/inline_drain_unpin_held_n) prog=\$(cat $W.prog 2>/dev/null)"
    h=$(val "$EV/check_$tries.txt" held); f=$(val "$EV/check_$tries.txt" fired)
    echo "IDU_TRY try=$tries fired=1 $(grep -a '^IDU_CHECK' "$EV/check_$tries.txt")"
    case "$h" in ''|*[!0-9]*) h=$h0 ;; esac
    [ "$h" -gt "$h0" ] && exposed=1
    f0=${f:-$f0}; h0=$h
done
rcmd "$AA" 10 "$EV/disarm.txt" "echo 0 > $P/dbg_dialloc_fail_held_n; echo IDU_DISARMED"

# Observation: does A's create loop go on after the injection?
pa0=""; pa1=""
if [ "$exposed" = 1 ]; then
    rcmd "$AA" 10 "$EV/obs0.txt" "echo IDU_OBS0 prog=\$(cat $W.prog 2>/dev/null)"
    sleep "$OBS_S"
    rcmd "$AA" 10 "$EV/obs1.txt" "echo IDU_OBS1 prog=\$(cat $W.prog 2>/dev/null)"
    pa0=$(val "$EV/obs0.txt" prog); pa1=$(val "$EV/obs1.txt" prog)
fi
progressed=0
case "$pa0$pa1" in ''|*[!0-9]*) ;; *) [ "$pa1" -gt "$pa0" ] && progressed=1 ;; esac
echo "IDU_OBS exposed=$exposed tries=$tries a_prog=${pa0:-?}->${pa1:-?} progressed=$progressed obs_s=$OBS_S"

# Stop the workloads by pid (a task wedged in the kernel stays; the census below names it).
for n in A B; do
    if [ $n = A ]; then addr=$AA; else addr=$BA; fi
    rcmd "$addr" 15 "$EV/stop_$n.txt" "p=\$(cat $W.pid 2>/dev/null); [ -n \"\$p\" ] && kill -TERM -\$p 2>/dev/null; kill -TERM \$p 2>/dev/null; sleep 3; echo IDU_STOP prog=\$(cat $W.prog 2>/dev/null) createfails=\$(grep -c createfail $W.err 2>/dev/null)"
    grep -a '^IDU_STOP' "$EV/stop_$n.txt" | sed "s/^/IDU_STOP_$n /"
done

fault=0; dstate=0; dstate_a=0
for n in A B; do
    if [ $n = A ]; then addr=$AA; else addr=$BA; fi
    # tasks in uninterruptible sleep inside the filesystem: /proc/<pid>/stat and /proc/<pid>/stack only (safe on a
    # wedged task; cmdline is not).
    rcmd "$addr" 30 "$EV/dstate_$n.txt" "for s in /proc/[0-9]*/stat; do d=\${s%/stat}; read -r st < \$s 2>/dev/null || continue; case \"\$st\" in *') D '*) grep -q 'mxfs\\|xfs_' \$d/stack 2>/dev/null && { echo IDU_DTASK pid=\${d#/proc/} comm=\$(cat \$d/comm 2>/dev/null); head -16 \$d/stack 2>/dev/null; } ;; esac; done; echo IDU_DSTATE_DONE"
    grep -aq IDU_DSTATE_DONE "$EV/dstate_$n.txt" || { echo "RESULT: INVALID the D-state census on $n did not complete"; exit 4; }
    dn=$(grep -a -c '^IDU_DTASK' "$EV/dstate_$n.txt"); dstate=$((dstate + dn))
    [ $n = A ] && dstate_a=$dn
    [ "$dn" -gt 0 ] && grep -a '^IDU_DTASK' "$EV/dstate_$n.txt" | sed "s/^/IDU_DTASK_$n /"
    rcmd "$addr" 20 "$EV/post_$n.txt" "$(ctrline POST)"
    rcmd "$addr" 60 "$EV/kmsg_$n.txt" "awk -v m='$MARK' 'f || index(\$0, m) { f = 1; print }' $KL; kill \$(cat $KL.pid) 2>/dev/null; rm -f $KL $KL.pid"
    k="$EV/kmsg_$n.txt"
    c() { grep -a -c -E "$1" "$k"; }
    f=$(c 'BUG:|Oops|blocked for more than|hung_task|Shutting down filesystem|Corruption|possible circular|possible recursive locking')
    fault=$((fault + f))
    echo "IDU_KMSG $n: inject=$(c 'P-DIALLOC-FAIL-HELD-INJECT') unpin_lines=$(c 'P-INLINE-DRAIN-UNPIN ') unpin_held_bufs=$(c 'P-INLINE-DRAIN-UNPIN .*ctx=live .*held_bufs=[1-9]') unpin_inline=$(c 'P-INLINE-DRAIN-UNPIN .*verdict=inline') unpin_punt=$(c 'P-INLINE-DRAIN-UNPIN .*verdict=punt') dirpush_forced=$(c 'P-DBG-DIRPUSH-FORCED') agpush_long=$(c 'P-AGPUSH-LONG ') agpush_long_jinfo=$(c 'P-AGPUSH-LONG .*jinfo=1') fault=$f | $(grep -a '^IDU_POST' "$EV/post_$n.txt")"
done
kA="$EV/kmsg_A.txt"
inj_held=$(grep -a -c -E 'P-INLINE-DRAIN-UNPIN .*ctx=live .*held_bufs=[1-9]' "$kA")
unpin_inline=$(grep -a -c -E 'P-INLINE-DRAIN-UNPIN .*ctx=live .*verdict=inline' "$kA")
unpin_punt=$(grep -a -c -E 'P-INLINE-DRAIN-UNPIN .*ctx=live .*verdict=punt' "$kA")
forced=$(grep -a -c 'P-DBG-DIRPUSH-FORCED' "$kA")
longj=$(grep -a -c -E 'P-AGPUSH-LONG .*jinfo=1' "$kA")

umount_a=skip; umount_b=skip; chk_rc=skip
if [ "$dstate" = 0 ]; then
    for n in A B; do
        if [ $n = A ]; then addr=$AA; else addr=$BA; fi
        rcmd "$addr" 40 "$EV/umount_$n.txt" "timeout 35 umount $MNT; echo IDU_UMOUNT_RC=\$?"
    done
    umount_a=$(grep -a -o '^IDU_UMOUNT_RC=[0-9]*' "$EV/umount_A.txt" | cut -d= -f2)
    umount_b=$(grep -a -o '^IDU_UMOUNT_RC=[0-9]*' "$EV/umount_B.txt" | cut -d= -f2)
    if [ "${umount_a:-x}" = 0 ] && [ "${umount_b:-x}" = 0 ] && [ -n "$DEV" ]; then
        rcmd "$AA" 130 "$EV/chk.txt" "timeout 120 /src/mxfs/tools/chk_mxfs -n $DEV; echo IDU_CHK_RC=\$?"
        chk_rc=$(grep -a -o '^IDU_CHK_RC=[0-9]*' "$EV/chk.txt" | cut -d= -f2)
    fi
fi

summary="arm=$ARM exposed=$exposed tries=$tries inj_held=$inj_held unpin_inline=$unpin_inline unpin_punt=$unpin_punt dirpush_forced=$forced agpush_long_jinfo=$longj progressed=$progressed dstate_tasks=$dstate dstate_A=$dstate_a fault_lines=$fault umount=${umount_a:-?}/${umount_b:-?} chk_rc=${chk_rc:-?} evidence=$EV"
if [ "$exposed" != 1 ] || [ "$inj_held" -le 0 ]; then echo "RESULT: INVALID not exposed: $summary"; exit 5; fi
if [ "$ARM" = control ]; then
    # the forced push is reported, not required: a residue push of the same release (the late dirent audit) closes the
    # same cycle
    if [ "$unpin_inline" -gt 0 ] && [ "$longj" -gt 0 ] && [ "$progressed" = 0 ]; then
        echo "RESULT: PASS reproduced: $summary"; exit 0
    fi
    echo "RESULT: FAIL not reproduced: $summary"; exit 1
fi
if [ "$unpin_punt" -gt 0 ] && [ "$unpin_inline" = 0 ] && [ "$longj" = 0 ] && [ "$progressed" = 1 ] && [ "$dstate" = 0 ] && \
   [ "$fault" = 0 ] && [ "${umount_a:-x}" = 0 ] && [ "${umount_b:-x}" = 0 ] && [ "${chk_rc:-x}" = 0 ]; then
    echo "RESULT: PASS clean: $summary"; exit 0
fi
echo "RESULT: FAIL $summary"
exit 1
