#!/bin/bash
# tests/dirshard_container_free_lap.sh <configuration>
#
# The directed reproducer of D-DIRSHARD-CONTAINER-FREE-WAITS-ON-RELEASE-BLOCKED-BY-PARENT-ILOCK: a fresh prep at
# <configuration> on the pool's two nodes with a volume formatted mkfs_mxfs -D (sharding available), A creating a
# sharded directory of NSHARDS containers, B requesting each container's cluster lock round after round, and A
# removing the directory.
#
# The record's cycle.  mxfs_dirshard_inactive_parent (xfs/xfs_mxfs_dirshard.c), run by the rmdir's own evict, holds
# the parent's ILOCK_EXCL across every container free.  Each free commits the container onto the unlinked list and
# then releases it.  Were that its final reference while B's request had the container's release under way, the
# evict would inactivate inline and wait for the container's cluster lock behind that release, and a directory
# release whose residue path waits in the whole-AG AIL push (xfs_mxfs_bast.c) waits on the parent's inode item,
# which xfsaild cannot flush while A's remover holds its ILOCK: the remover would wait on the release and the
# release on the remover.  What the lap measures is whether the remover waits.
#
# B's requests are INJECTED (TEST ONLY dbg_dirshard_touch_inos on B): a worker igets each container by number and
# takes and drops its ILOCK_SHARED, a cluster PR request, round after round.  No path in the module makes that
# request naturally while the remover holds the parent's cluster EX: readdir, lookup, create and remove pin the
# parent first, the handle decode refuses a container (pal/linux/xfs_export.c), the bulkstat ioctls are not in the
# module (lapq_dsf3: ENOTTY), and an uncached iget requests no lock unless the image reads free or fails verify
# (lapq_dsf4: open_by_handle_at made no request).  So that a request lands between a free's commit and its release,
# A holds the parent's ILOCK HOLD_MS after each container commit (TEST ONLY dbg_dirshard_free_hold_ms).
#
# No module argument at all: dirshard_mkdir_enable and the TEST ONLY knobs are set through sysfs after the prep.
# (lapq_dsf2..dsf6 also carried an A/B switch, dirshard_free_gc_defer, that sent each freed container to inodegc;
# lapq_dsf6 showed the control does not wait either, and the switch was taken out.)
#
# The residue push (TEST ONLY dbg_dirshard_free_push_n=1 on A per removal).  A container's release normally leaves
# its durability pass settled and never reaches the residue loop's whole-AG push (lapq_dsf5 control: 16 of 16
# releases that B's request started inside the barrier finished in at most 21 ms, no push).  The push runs only for a
# release the pass leaves unsettled; the first container free of each removal arms its container's next release to
# take it once (P-DBG-DIRPUSH-FORCED, dbg_dirpush_n).
#
# Counted on A (before and after): dirshard_free_irele_n, dirshard_free_exposed_n, dirshard_free_exposed_last_n,
# agpush_long_n, dbg_dirpush_n.  EXPOSED is dirshard_free_exposed_n rising during a removal AND the forced push
# having run: at a container's release a peer's request was owed on it, the parent's inode item was in the AIL or
# CIL, and the two shared an AG (the kernel's own P-DIRSHARD-FREE-IRELE ... exposed=1 line names each one, with the
# container's reference count before the remover's release: icount >= 2 is a release that is not the final one).
# Every lap runs TRIES removals, each on a new directory and each an exposure attempt.
#
# Verdicts (one RESULT line):
#   PASS no wait  exposed, every rmdir returned rc 0 inside RM_BOUND_S, the directory is gone on both nodes, no task
#            in D sleep in the filesystem, no fault line on either node, both unmounts rc 0 and a cold chk_mxfs -n rc 0.
#            The summary carries exposed_last (exposed releases that were the final reference) and the forced push's
#            P-AGPUSH-LONG count, which say what broke the cycle.
#   FAIL reproduced  exposed and the rmdir had not returned RM_BOUND_S + OBS_S after it started (the record's cycle;
#            A's rmdir is then wedged for good, the lap does not unmount, and the next prep power-cycles the node).
#   FAIL     exposed, the rmdir returned, and any other clause above failed.
#   INVALID  never exposed (VACUOUS: the lap proves nothing), or a setup step failed.
#
# Bounds (derived).  RM_BOUND_S, one removal: tests/dirshard_rmdir_verify.sh bounds a 16-container rmdir at 5 s
# (the 0530 record's own bound); twice that, plus the injected holds NSHARDS x HOLD_MS (16 x 100 ms = 1.6 s): 12 s.
# OBS_S 20: P-AGPUSH-LONG prints at ~5 s of an unbounded push, and a wedge must outlast four of those.
# Lap: prep 300 s + followers/counters 40 s + TRIES (3) x (mkdir/info 20 s + touch start 20 s + warm 3 s + removal
# RM_BOUND_S 12 s + stop 15 s) 210 s + observation OBS_S 20 s + census/counters/logs 130 s + directory checks 20 s +
# unmounts 80 s + chk 130 s = 950 s; queue line bound 1000 s.
set -u
CONFIG=${1:-}
[ -n "$CONFIG" ] || { echo "RESULT: INVALID usage: $0 <configuration>"; exit 2; }
ARM=default
export MXFS_EXTRA_MODARGS=""
[ -n "${MXFS_POOL_NODES:-}" ] || { echo "RESULT: INVALID no pool nodes: run it from a lap queue with '#@pool 2' (tests/lap_queue.sh)"; exit 2; }
cd "$(dirname "$0")/.." || exit 2
IFS=, read -r A B extra <<<"$MXFS_POOL_NODES"
[ -n "$A" ] && [ -n "$B" ] && [ -z "${extra:-}" ] || { echo "RESULT: INVALID the pool handed [$MXFS_POOL_NODES], not two nodes"; exit 2; }
AA=$(tools/mxfs_lab.sh addr "$A") && BA=$(tools/mxfs_lab.sh addr "$B") || { echo "RESULT: INVALID no address for $A or $B"; exit 2; }
SSH=tools/mxfs_sshpass.sh
P=/sys/module/mxfs/parameters
MNT=${MXFS_MNT:-/mnt/shared}
PY=/src/mxfs/tests/dirshard_ioctl.py
NSHARDS=${NSHARDS:-16}
HOLD_MS=${HOLD_MS:-100}
RM_BOUND_S=${RM_BOUND_S:-12}
OBS_S=${OBS_S:-20}
TRIES=${TRIES:-3}
WARM_S=${WARM_S:-3}
TOUCH_MS=${TOUCH_MS:-20000}	# the injected requests' own end (warm + removal bound + margin); stopped earlier
stamp=$(date -u +%Y%m%dT%H%M%SZ)
EV="/mxfs/evidence/dirshard_container_free/${stamp}_${CONFIG//\//-}_${ARM}_${A}-${B}"
mkdir -p "$EV" || { echo "RESULT: INVALID cannot make $EV"; exit 2; }
MARK="DSF-$stamp-$$"
KL=/root/dsf_$stamp.kmsg
W=/root/dsfwl_$stamp
echo "DSF_LAP_START config=$CONFIG arm=$ARM A=$A B=$B modargs='$MXFS_EXTRA_MODARGS' nshards=$NSHARDS hold_ms=$HOLD_MS evidence=$EV $(date -u +%FT%TZ)"

rcmd() {  # <addr> <seconds> <outfile> <command>
    timeout "$2" "$SSH" "$1" "$4" < /dev/null > "$3" 2>&1
}
val() {  # <file> <key> -> the first value of ' key=value' in the file
    grep -a -o " $2=[^ ]*" "$1" | head -1 | cut -d= -f2
}

MXFS_MKFS_OPTS=-D MXFS_FORCE_PREP=1 ./run.sh "$CONFIG" --pool prep_cluster < /dev/null > "$EV/prep.log" 2>&1
prep_rc=$?
tail -2 "$EV/prep.log"
[ "$prep_rc" = 0 ] || { echo "RESULT: INVALID prep failed (rc=$prep_rc)"; exit 3; }

CTRS="dirshard_mkdir_enable dbg_dirshard_free_hold_ms dirshard_free_irele_n dirshard_free_exposed_n dirshard_free_exposed_last_n agpush_long_n inline_drain_held_punt inline_drain_dir_punt_n dbg_dirshard_touch_n dbg_dirshard_touch_running dbg_dirshard_free_push_n dbg_dirpush_n"
ctrline() {  # <tag> -> a remote command printing one DSF_<tag> line with every counter
    echo "echo DSF_$1 \$(for k in $CTRS; do echo \$k=\$(cat $P/\$k 2>/dev/null || echo absent); done)"
}
for n in A B; do
    if [ $n = A ]; then addr=$AA; else addr=$BA; fi
    rcmd "$addr" 20 "$EV/follow_$n.txt" "rm -f $KL $KL.pid; nohup setsid sh -c 'echo \$\$ > $KL.pid; exec cat /dev/kmsg > $KL' > /dev/null 2>&1 < /dev/null & sleep 1; echo DSF_FOLLOW pid=\$(cat $KL.pid 2>/dev/null)"
    grep -aq '^DSF_FOLLOW pid=[0-9]' "$EV/follow_$n.txt" || { echo "RESULT: INVALID no kernel-log follower on $n"; exit 4; }
    rcmd "$addr" 20 "$EV/pre_$n.txt" "echo '$MARK' > /dev/kmsg; echo DSF_SRC srcversion=\$(cat /sys/module/mxfs/srcversion) dev=\$(findmnt -n -o SOURCE $MNT); $(ctrline PRE)"
    grep -aq 'dirshard_free_exposed_n=absent\|dbg_dirshard_touch_n=absent' "$EV/pre_$n.txt" && { echo "RESULT: INVALID $n's module lacks dirshard_free_exposed_n or dbg_dirshard_touch_n (wrong build)"; exit 4; }
    grep -a '^DSF_' "$EV/pre_$n.txt" | tr '\n' ' ' | sed "s/^/DSF_PRE_$n /"; echo
done
grep -aq 'dirshard_free_exposed_last_n=absent\|dbg_dirpush_n=absent' "$EV/pre_A.txt" && { echo "RESULT: INVALID A's module lacks dirshard_free_exposed_last_n or dbg_dirpush_n (wrong build)"; exit 4; }
DEV=$(val "$EV/pre_A.txt" dev)
rcmd "$AA" 15 "$EV/knobs.txt" "echo 1 > $P/dirshard_mkdir_enable && echo $HOLD_MS > $P/dbg_dirshard_free_hold_ms && echo DSF_KNOBS mkdir_enable=\$(cat $P/dirshard_mkdir_enable) hold_ms=\$(cat $P/dbg_dirshard_free_hold_ms)"
grep -aq "^DSF_KNOBS mkdir_enable=[1Y] hold_ms=$HOLD_MS" "$EV/knobs.txt" || { echo "RESULT: INVALID cannot set the knobs on A: $(head -2 "$EV/knobs.txt")"; exit 4; }
# Every container release's line on A, not only the exposed ones (P-DIRSHARD-FREE-IRELE is a debug probe below
# exposure), and the commit-time drain verdicts: what a non-exposed release looked like.  Reported, not graded.
rcmd "$AA" 15 "$EV/dyndbg.txt" "for f in P-DIRSHARD-FREE-IRELE P-BAST-INACT-DEFERRED P-INLINE-DRAIN; do echo \"format \$f +p\" > /sys/kernel/debug/dynamic_debug/control && echo DSF_DYNDBG \$f=on || echo DSF_DYNDBG \$f=failed; done"
grep -a '^DSF_DYNDBG' "$EV/dyndbg.txt" | tr '\n' ' '; echo

exposed=0; tries=0; wedged=0; rm_fail=0; rm_walls=""; dinos=""; dirs=""; DINO=""
x0=$(val "$EV/pre_A.txt" dirshard_free_exposed_n)
while [ "$tries" -lt "$TRIES" ]; do	# every removal runs: each one is an exposure attempt
    tries=$((tries + 1))
    name="dsf_${stamp}_$tries"; DIR="$MNT/$name"
    rcmd "$AA" 20 "$EV/mkdir_$tries.txt" "python3 $PY mkdir $MNT $name $NSHARDS && python3 $PY info $DIR && echo DSF_DIR ino=\$(stat -c %i $DIR)"
    grep -aq '^OK' "$EV/mkdir_$tries.txt" && grep -aq '^DSF_DIR ino=[0-9]' "$EV/mkdir_$tries.txt" || { echo "RESULT: INVALID sharded mkdir failed on A: $(grep -a 'ERR\|state=' "$EV/mkdir_$tries.txt" | head -2)"; exit 4; }
    DINO=$(val "$EV/mkdir_$tries.txt" ino); dinos="$dinos $DINO"; dirs="$dirs $DIR"
    cinos=$(python3 -c 'import json,sys; t=open(sys.argv[1]).read(); d=json.loads(t[t.index("{"):t.rindex("}")+1]); print(",".join(str(s["ino"]) for s in d["shards"] if s["live"]))' "$EV/mkdir_$tries.txt")
    nc=$(echo "$cinos" | tr ',' ' ' | wc -w)
    [ "$nc" = "$NSHARDS" ] || { echo "RESULT: INVALID the info named $nc live containers, not $NSHARDS"; exit 4; }
    echo "DSF_DIR try=$tries dir=$DIR ino=$DINO containers=[$cinos]"
    # B: the injected requests (dbg_dirshard_touch_inos), until TOUCH_MS or the stop below
    rcmd "$BA" 20 "$EV/touch_start_$tries.txt" "echo $TOUCH_MS > $P/dbg_dirshard_touch_ms && echo $cinos > $P/dbg_dirshard_touch_inos && sleep 1 && echo DSF_TOUCH inos=\$(cat $P/dbg_dirshard_touch_inos) running=\$(cat $P/dbg_dirshard_touch_running) ilocks=\$(cat $P/dbg_dirshard_touch_n)"
    grep -aq "^DSF_TOUCH inos=$NSHARDS running=1" "$EV/touch_start_$tries.txt" || { echo "RESULT: INVALID the injected requests did not start on B: $(grep -a 'DSF_TOUCH\|rror\|denied' "$EV/touch_start_$tries.txt" | head -2)"; exit 4; }
    sleep "$WARM_S"
    # A: the removal, timed on the node; its rc and wall land in $W.rm_<try>.  The first container free arms its
    # container's next release to take the residue push once (dbg_dirshard_free_push_n).
    rcmd "$AA" 15 "$EV/rm_start_$tries.txt" "echo 1 > $P/dbg_dirshard_free_push_n; rm -f $W.rm_$tries; nohup setsid sh -c 't0=\$(date +%s%N); rmdir $DIR; r=\$?; echo rc=\$r ms=\$(( (\$(date +%s%N) - t0) / 1000000 )) > $W.rm_$tries' > /dev/null 2>&1 < /dev/null & echo DSF_RM_STARTED"
    grep -aq DSF_RM_STARTED "$EV/rm_start_$tries.txt" || { echo "RESULT: INVALID cannot start the rmdir on A"; exit 4; }
    t_rm=$(date +%s); done_rm=0
    while [ $(( $(date +%s) - t_rm )) -lt "$RM_BOUND_S" ]; do
        sleep 1
        rcmd "$AA" 8 "$EV/rm_poll.txt" "cat $W.rm_$tries 2>/dev/null; echo DSF_POLL x=\$(cat $P/dirshard_free_exposed_n)"
        grep -aq '^rc=' "$EV/rm_poll.txt" && { done_rm=1; break; }
    done
    rcmd "$AA" 8 "$EV/rm_end_$tries.txt" "cat $W.rm_$tries 2>/dev/null; echo DSF_POLL x=\$(cat $P/dirshard_free_exposed_n) xlast=\$(cat $P/dirshard_free_exposed_last_n) forced=\$(cat $P/dbg_dirpush_n) irele=\$(cat $P/dirshard_free_irele_n)"
    x=$(val "$EV/rm_end_$tries.txt" x)
    case "$x" in ''|*[!0-9]*) x=$x0 ;; esac
    [ "$x" -gt "$x0" ] && exposed=1
    x0=$x
    rrc=$(grep -a -o '^rc=[0-9]*' "$EV/rm_end_$tries.txt" | cut -d= -f2)
    rms=$(val "$EV/rm_end_$tries.txt" ms)
    [ -z "$rrc" ] && rrc=$(grep -a -o 'rc=[0-9]*' "$EV/rm_end_$tries.txt" | head -1 | cut -d= -f2)
    rm_walls="$rm_walls ${rms:-none}"
    echo "DSF_TRY try=$tries exposed_now=$exposed rmdir_done=$done_rm rmdir_rc=${rrc:-none} rmdir_ms=${rms:-none} $(grep -a '^DSF_POLL' "$EV/rm_end_$tries.txt")"
    # stop B's injected requests (a worker wedged in the kernel stays running; the census names it)
    rcmd "$BA" 15 "$EV/touch_stop_$tries.txt" "echo > $P/dbg_dirshard_touch_inos; for i in 1 2 3 4 5; do [ \"\$(cat $P/dbg_dirshard_touch_running)\" = 0 ] && break; sleep 1; done; echo DSF_TOUCH_STOPPED running=\$(cat $P/dbg_dirshard_touch_running) ilocks=\$(cat $P/dbg_dirshard_touch_n)"
    grep -a '^DSF_TOUCH_STOPPED' "$EV/touch_stop_$tries.txt" | sed "s/^/DSF_TOUCH_$tries /"
    if [ "$done_rm" = 0 ]; then wedged=1; break; fi
    [ "${rrc:-x}" = 0 ] || rm_fail=$((rm_fail + 1))
done
rcmd "$AA" 10 "$EV/disarm.txt" "echo 0 > $P/dbg_dirshard_free_hold_ms; echo DSF_DISARMED"

# Observation: a removal that did not return inside its bound gets OBS_S more
still=0
if [ "$wedged" = 1 ]; then
    sleep "$OBS_S"
    rcmd "$AA" 8 "$EV/obs.txt" "cat $W.rm_$tries 2>/dev/null; echo DSF_OBS"
    grep -aq '^rc=' "$EV/obs.txt" && echo "DSF_OBS late return: $(grep -a '^rc=' "$EV/obs.txt")" || still=1
fi
echo "DSF_REMOVALS exposed=$exposed tries=$tries wedged=$wedged still_after_obs=$still rmdir_failures=$rm_fail walls_ms=[${rm_walls# }]"

fault=0; dstate=0; dstate_a=0; dshard_stack=0
for n in A B; do
    if [ $n = A ]; then addr=$AA; else addr=$BA; fi
    # tasks in uninterruptible sleep inside the filesystem: /proc/<pid>/stat, comm and stack only (safe on a wedged
    # task; cmdline is not)
    # The heartbeat I/O kthread idles in an uninterruptible condition wait (hb_io_worker_fn -> mxfs_pal_cond_wait,
    # lapq_dsf7 lap 3): named DSF_DIDLE, not counted.
    rcmd "$addr" 30 "$EV/dstate_$n.txt" "for s in /proc/[0-9]*/stat; do d=\${s%/stat}; read -r st < \$s 2>/dev/null || continue; case \"\$st\" in *') D '*) grep -q 'mxfs\\|xfs_' \$d/stack 2>/dev/null || continue; if head -2 \$d/stack 2>/dev/null | tr '\\n' ' ' | grep -q 'mxfs_pal_cond_wait.*hb_io_worker_fn'; then echo DSF_DIDLE pid=\${d#/proc/} comm=\$(cat \$d/comm 2>/dev/null); else echo DSF_DTASK pid=\${d#/proc/} comm=\$(cat \$d/comm 2>/dev/null); head -24 \$d/stack 2>/dev/null; fi ;; esac; done; echo DSF_DSTATE_DONE"
    grep -aq DSF_DSTATE_DONE "$EV/dstate_$n.txt" || { echo "RESULT: INVALID the D-state census on $n did not complete"; exit 4; }
    dn=$(grep -a -c '^DSF_DTASK' "$EV/dstate_$n.txt"); dstate=$((dstate + dn))
    if [ $n = A ]; then dstate_a=$dn; dshard_stack=$(grep -a -c 'mxfs_dirshard_inactive_parent' "$EV/dstate_$n.txt"); fi
    [ "$dn" -gt 0 ] && grep -a '^DSF_DTASK' "$EV/dstate_$n.txt" | sed "s/^/DSF_DTASK_$n /"
    rcmd "$addr" 20 "$EV/post_$n.txt" "$(ctrline POST)"
    rcmd "$addr" 60 "$EV/kmsg_$n.txt" "awk -v m='$MARK' 'f || index(\$0, m) { f = 1; print }' $KL; kill \$(cat $KL.pid) 2>/dev/null; rm -f $KL $KL.pid"
    k="$EV/kmsg_$n.txt"
    c() { grep -a -c -E "$1" "$k"; }
    f=$(c 'BUG:|Oops|blocked for more than|hung_task|Shutting down filesystem|Corruption|possible circular|possible recursive locking|P-DIRSHARD-INACTIVE parent=[0-9]* err=')
    fault=$((fault + f))
    echo "DSF_KMSG $n: irele_lines=$(c 'P-DIRSHARD-FREE-IRELE ') owed=$(c 'P-DIRSHARD-FREE-IRELE .*owed=1') p_in_ail=$(c 'P-DIRSHARD-FREE-IRELE .*p_in_ail=1') p_pinned=$(c 'P-DIRSHARD-FREE-IRELE .*p_pinned=1') same_ag_lines=$(c 'P-DIRSHARD-FREE-IRELE .*(ag=|ag_p=([0-9]+) ag_c=\2 )') exposed_lines=$(c 'P-DIRSHARD-FREE-IRELE .*exposed=1') exposed_icount1=$(c 'P-DIRSHARD-FREE-IRELE .*icount=1 exposed=1') drain_dir_punt=$(c 'P-INLINE-DRAIN .*type=dir .*verdict=punt') bast_inact_deferred=$(c 'P-BAST-INACT-DEFERRED') agpush_long=$(c 'P-AGPUSH-LONG ') fault=$f | $(grep -a '^DSF_POST' "$EV/post_$n.txt")"
done
kA="$EV/kmsg_A.txt"
longp=0
for d in $dinos; do longp=$((longp + $(grep -a -c -E "P-AGPUSH-LONG .*stuck_ino=$d ilocked=1" "$kA"))); done
l0=$(val "$EV/pre_A.txt" dirshard_free_exposed_last_n); l1=$(val "$EV/post_A.txt" dirshard_free_exposed_last_n)
case "$l0$l1" in ''|*[!0-9]*) xlast=unread ;; *) xlast=$(( l1 - l0 )) ;; esac
xicount=$(grep -a -o 'P-DIRSHARD-FREE-IRELE .*icount=[0-9]* exposed=1' "$kA" | grep -o 'icount=[0-9]*' | cut -d= -f2 | tr '\n' ',')
p0=$(val "$EV/pre_A.txt" dbg_dirpush_n); p1=$(val "$EV/post_A.txt" dbg_dirpush_n)
case "$p0$p1" in ''|*[!0-9]*) forced=0 ;; *) forced=$(( p1 - p0 )) ;; esac
# a wedged A may not answer the counter read: the forced push's own line is the fallback
[ "$forced" -gt 0 ] 2>/dev/null || forced=$(grep -a -c 'P-DBG-DIRPUSH-FORCED' "$kA")

gone=skip; umount_a=skip; umount_b=skip; chk_rc=skip
if [ "$dstate" = 0 ] && [ "$wedged" = 0 ]; then
    gone=1
    for n in A B; do
        if [ $n = A ]; then addr=$AA; else addr=$BA; fi
        rcmd "$addr" 10 "$EV/gone_$n.txt" "for d in $dirs; do [ -e \$d ] && echo DSF_PRESENT \$d; done; echo DSF_GONE_DONE"
        grep -aq DSF_GONE_DONE "$EV/gone_$n.txt" && ! grep -aq DSF_PRESENT "$EV/gone_$n.txt" || gone=0
    done
    for n in A B; do
        if [ $n = A ]; then addr=$AA; else addr=$BA; fi
        rcmd "$addr" 40 "$EV/umount_$n.txt" "timeout 35 umount $MNT; echo DSF_UMOUNT_RC=\$?"
    done
    umount_a=$(grep -a -o '^DSF_UMOUNT_RC=[0-9]*' "$EV/umount_A.txt" | cut -d= -f2)
    umount_b=$(grep -a -o '^DSF_UMOUNT_RC=[0-9]*' "$EV/umount_B.txt" | cut -d= -f2)
    if [ "${umount_a:-x}" = 0 ] && [ "${umount_b:-x}" = 0 ] && [ -n "$DEV" ]; then
        rcmd "$AA" 130 "$EV/chk.txt" "timeout 120 /src/mxfs/tools/chk_mxfs -n $DEV; echo DSF_CHK_RC=\$?"
        chk_rc=$(grep -a -o '^DSF_CHK_RC=[0-9]*' "$EV/chk.txt" | cut -d= -f2)
    fi
fi

summary="arm=$ARM exposed=$exposed forced_push=$forced tries=$tries wedged=$wedged still=$still rmdir_failures=$rm_fail walls_ms=[${rm_walls# }] exposed_icounts=[${xicount%,}] exposed_last=$xlast agpush_long_parent=$longp dstate_tasks=$dstate dstate_A=$dstate_a dirshard_stack_A=$dshard_stack fault_lines=$fault gone=$gone umount=${umount_a:-?}/${umount_b:-?} chk_rc=${chk_rc:-?} evidence=$EV"
if [ "$exposed" != 1 ] || [ "$forced" -le 0 ]; then echo "RESULT: INVALID VACUOUS not exposed: $summary"; exit 5; fi
if [ "$wedged" = 1 ] && [ "$still" = 1 ]; then echo "RESULT: FAIL reproduced: $summary"; exit 1; fi
if [ "$wedged" = 0 ] && [ "$rm_fail" = 0 ] && [ "$gone" = 1 ] && [ "$dstate" = 0 ] && \
   [ "$fault" = 0 ] && [ "${umount_a:-x}" = 0 ] && [ "${umount_b:-x}" = 0 ] && [ "${chk_rc:-x}" = 0 ]; then
    echo "RESULT: PASS no wait: $summary"; exit 0
fi
echo "RESULT: FAIL $summary"
exit 1
