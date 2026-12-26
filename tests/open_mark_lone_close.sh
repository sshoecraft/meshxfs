#!/bin/bash
# tests/open_mark_lone_close.sh <label> <arm lone|multi|openalone|evictctl|evictfix>
#
# arm openalone (the SET side): B opens F while ALONE (no mark is published
# alone), A joins and unlinks F.  A's EX must BAST B's cached grant, whose
# release -- now multi-node -- publishes B's mark, so A defers; B's held fd
# must still read F's original bytes.  DATA-LOSS if it does not.
#
# D-OPEN-LAST-CLOSE-SKIPS-THE-CLEAR-WHEN-ALONE-LEAVING-A-DURABLE-OPEN-MARK.
#
# mxfs_dlm_open_last_close returns early while the node is alone, so a last
# close does not clear an open mark this node published while multi-node.  On
# TCP a mark changes only inside a release, and a node at NL releases nothing
# unless something BASTs it.  The question is whether that stale mark stops a
# peer that joins later from ever freeing the file after it unlinks it.
#
#   1  both mounted; B creates F, holds it open (a sleeping reader's fd) and
#      reads it (B caches a grant)
#   2  A writes F: A's EX BASTs B, whose release publishes B's open mark
#      (P90-OPEN-PUBLISH on B) and leaves B at NL
#   3  arm lone:  A unmounts, B closes F alone, A mounts again
#      arm multi: B closes F with A still mounted (the control)
#   4  A unlinks F, and A's kernel log is read for the free: P87-OPEN-DEFER
#      (a peer's mark stops it) and P88-REAP-RETRY (the 30 s reap retries)
#
# Verdicts: DEFECT: in the lone arm A is still deferring on B's mark after
# OBSERVE_S, with no fd open anywhere.  CLEAN: no P87-OPEN-DEFER for F after
# the unlink, or a defer that stops.  VACUOUS: B never published its mark in
# step 2 (P90 absent), so the arm measured nothing.
#
# arms evictctl / evictfix (D-EVICT-ALONE-LEAVES-THE-PUBLISHED-OPEN-MARK): the
# EVICTION's release instead of the last close's.  Steps 1-2 as above, then
#   3e B reads F again with its fd still open (B caches a grant again, so its
#      eviction has a release to send); A unmounts; B is a sole survivor
#   3f B, alone, runs the same small create workload twice with
#      sole_survivor_count=1: once as shipped (sole_survivor_multi=1), once
#      with sole_survivor_multi=0, and the per-site counters of six steps a
#      lone mount used to skip are read around each (SS-SITES: a site is SHOWN
#      when the shipped pass ran it and the multi=0 pass skipped it, else
#      VACUOUS for that site; it does not change the arm's RESULT)
#   3g B: sole_survivor_multi=0 (alone answers single-node, as before),
#      evict_open_clear_alone=0 (evictctl) or 1 (evictfix: the one variable),
#      dbg_last_close_no_clear=1 (the last close leaves the mark, as when its
#      ride cannot take a grant); B closes F; drop_caches evicts F's inode and
#      B's log is read for P977-EVICT-CLEAR (the op the evict release carried)
#   3h B's switches go back to their defaults, A mounts again
#   4  as above: A unlinks F and its reap is read for 75 s
# evictctl PASS: the control SHOWS the defect: the evict release carried op=0
#   skipped_alone=1 and A deferred the free 2 or more times on B's mark.
#   VACUOUS when it does not (no P90, no P977-EVICT-CLEAR for F, op not 0, or
#   fewer than 2 defers).
# evictfix PASS: the evict release carried op=-1 and A deferred fewer than 2
#   times.  FAIL: op=-1 not carried, or 2 or more defers.  VACUOUS: no P90, or
#   no P977-EVICT-CLEAR for F (the inode was not evicted with a published mark).
# budget of these arms, 639 s: the prep bound 400; fixed sleeps 155 (2+3, 35
#   twice for the 30 s log worker to push each workload's inodes, 1+2+2, the
#   75 s observe); two unmount/mount pairs at 5 s measured each, doubled, 20;
#   22 ssh steps of about 1 s, doubled, 44; the two workloads (300 creates, an
#   80-extent file, a sync: under 1 s on native XFS, plus 380 shell forks over
#   one ssh) 10 s each, 20.
#
# derived time budgets: prep 400 s (the same 2/net/mesh/direct prep bound as
# tests/dirent_durability_loop.sh); unmount and mount ~5 s each (d0959
# harness measurement); OBSERVE_S = 75 s covers the first reap attempt (5 s)
# and two 30 s retries (MXFS_REAP_FIRST_MS / MXFS_REAP_RETRY_MS); each ssh
# step is bounded at the number beside it.
set -u
LABEL=${1:?label}
ARM=${2:?arm lone|multi|openalone}
OBSERVE_S=${OBSERVE_S:-75}
cd "$(dirname "$0")/.." || exit 2
export MXFS_NODE_LIST=${MXFS_NODE_LIST:-test1,test2}
A=${MXFS_NODE_LIST%%,*}
B=${MXFS_NODE_LIST##*,}
MNT=/mnt/shared
. "$(dirname "$0")/lib/rig.sh"
OUT=/mxfs/evidence/$(date -u +%Y%m%dT%H%M%SZ)_omlc_${ARM}_$LABEL
mkdir -p "$OUT"
SV=$(modinfo "${MXFS_KO:-mxfs.ko}" | sed -n 's/^srcversion: *//p')    # the queue's pinned build when a queue runs this
echo "=== open_mark_lone_close label=$LABEL arm=$ARM sv=$SV out=$OUT $(date -u +%FT%TZ) ==="

timeout 400 ./run.sh 2/net/mesh/direct prep_cluster > "$OUT/prep.log" 2>&1 \
    || { echo "RESULT: ABORT label=$LABEL stage=prep evidence=$OUT"; exit 2; }
mxfs_dev_resolve "$A"; DEV=$MXFS_DEV_RESOLVED

F=$MNT/omlc_$LABEL
MK="OMLC-MARK-$LABEL-$$"
for n in $A $B; do rs 20 "$n" "echo $MK > /dev/kmsg" > /dev/null; done

if [ "$ARM" = openalone ]; then
    echo "  A_LEAVE $(rs 120 "$A" "umount $MNT; echo rc=\$?" | tr '\n' ' ')"
    sleep 3
    s1=$(rs 60 "$B" "echo original-$LABEL > $F; sync -f $MNT; exec 3< $F; nohup bash -c 'sleep 90; cat /proc/self/fd/0' < $F > /tmp/omlc_read.txt 2>&1 & echo \$! > /tmp/omlc_holder.pid; cat $F > /dev/null; echo INO=\$(stat -c %i $F) ALONE=\$(dmesg | grep -a MXFS-MEMBERSHIP | tail -1 | grep -ao 'active_count=[0-9]*')")
    echo "  B $s1"
    INO=$(printf '%s' "$s1" | grep -ao 'INO=[0-9]*' | cut -d= -f2)
    echo "  A_JOIN $(rs 180 "$A" "mount -t mxfs $DEV $MNT; echo rc=\$?" | tr '\n' ' ')"
    UMK="OMLC-UNLINK-$LABEL-$$"
    rs 60 "$A" "echo $UMK > /dev/kmsg; rm -f $F; sync -f $MNT; for i in \$(seq 1 20); do : > $MNT/omlc_fill_$LABEL.\$i; done; sync -f $MNT" > /dev/null
    sleep 100
    rd=$(rs 30 "$B" "cat /tmp/omlc_read.txt")
    rs 30 "$A" "rm -f $MNT/omlc_fill_$LABEL.*; dmesg | sed -n '/$UMK/,\$p'" > "$OUT/A_after_unlink.txt" 2>/dev/null
    rs 30 "$B" "dmesg | sed -n '/$MK/,\$p'" > "$OUT/B_window.txt" 2>/dev/null
    pub=$(grep -a "P90-OPEN-PUBLISH ino=$INO " "$OUT/B_window.txt" | wc -l)
    defer=$(grep -a "ino=$INO " "$OUT/A_after_unlink.txt" | grep -ac 'P87-OPEN-DEFER ')
    echo "  B published after the join: $pub  A defers: $defer  B read through its fd: '$rd'"
    [ "$rd" = "original-$LABEL" ] && { echo "RESULT: CLEAN label=$LABEL arm=openalone pub=$pub defers=$defer evidence=$OUT"; exit 0; }
    echo "RESULT: DATA-LOSS label=$LABEL arm=openalone — B's held fd read '$rd', not the original bytes evidence=$OUT"; exit 1
fi

s1=$(rs 60 "$B" "echo data-$LABEL > $F; sync -f $MNT; nohup sleep 600 < $F > /dev/null 2>&1 & echo \$! > /tmp/omlc_holder.pid; cat $F > /dev/null; echo INO=\$(stat -c %i $F) HOLDER=\$(cat /tmp/omlc_holder.pid)")
echo "  B $s1"
INO=$(printf '%s' "$s1" | grep -ao 'INO=[0-9]*' | cut -d= -f2)
[ -n "$INO" ] || { echo "RESULT: ABORT label=$LABEL no inode number from $B: $s1"; exit 2; }

rs 60 "$A" "echo a-write >> $F; sync -f $MNT" > /dev/null
sleep 2
pub=$(rs 30 "$B" "dmesg | sed -n '/$MK/,\$p' | grep -a 'P90-OPEN-PUBLISH ino=$INO ' | wc -l")
echo "  B published its open mark (P90 for ino=$INO): ${pub:-0}"

EVOP=none; EVSKIP=none; RELOP0=0; SSV=none
if [ "$ARM" = evictctl ] || [ "$ARM" = evictfix ]; then
    P=/sys/module/mxfs/parameters
    # fields of sole_survivor_ran_n / sole_survivor_skipped_n (field = site id + 1) for the sites
    # 5 AG_CACHED_PHANTOM, 53 CREATE_FOSSIL_CLEAR, 60 ILOCK_ACQ_INFLIGHT, 61 ICWR_SUBMIT,
    # 62 IFLUSH_BMBT_DURABLE, 63 DIR_WR_COUNT (enum mxfs_alone_site, dlm/v5_mount.h)
    SSIDS="5 53 60 61 62 63"
    SSF=6,54,61,62,63,64
    ss_read() { rs 30 "$B" "echo \$(cut -d, -f$SSF $P/sole_survivor_ran_n) \$(cut -d, -f$SSF $P/sole_survivor_skipped_n)"; }
    ss_work() {     # <dir>: creates, a directory that leaves shortform, an 80-extent file, a sync
        rs 20 "$B" "t0=\$(date +%s%N); mkdir $1 && for i in \$(seq 1 300); do echo x > $1/a_name_long_enough_to_leave_shortform_\$i; done; for i in \$(seq 0 79); do dd if=/dev/zero of=$1/frag bs=4096 count=1 seek=\$((i*2)) conv=notrunc status=none; done; sync -f $MNT; echo work_rc=\$? work_ms=\$(( (\$(date +%s%N) - t0) / 1000000 ))"
    }
    ss_delta() {    # <before> <after>: the twelve differences, ran then skipped
        local b a i out=""
        read -r -a b <<<"$(tr ',' ' ' <<<"$1")"
        read -r -a a <<<"$(tr ',' ' ' <<<"$2")"
        for i in 0 1 2 3 4 5 6 7 8 9 10 11; do out="$out $(( ${a[$i]:-0} - ${b[$i]:-0} ))"; done
        echo "$out"
    }
    rs 30 "$B" "cat $F > /dev/null; sync -f $MNT" > /dev/null
    echo "  A_LEAVE $(rs 120 "$A" "umount $MNT; echo rc=\$?" | tr '\n' ' ')"
    sleep 3
    echo "  B_ALONE $(rs 30 "$B" "dmesg | grep -a 'MXFS-MEMBERSHIP' | tail -1 | grep -ao 'active_count=[0-9]*'")"
    rs 30 "$B" "echo 1 > $P/sole_survivor_count" > /dev/null
    c0=$(ss_read)
    w1=$(ss_work "$MNT/omlc_ss1_$LABEL"); sleep 35
    c1=$(ss_read)
    rs 30 "$B" "echo 0 > $P/sole_survivor_multi" > /dev/null
    w2=$(ss_work "$MNT/omlc_ss2_$LABEL"); sleep 35
    c2=$(ss_read)
    read -r -a d1 <<<"$(ss_delta "$c0" "$c1")"
    read -r -a d0 <<<"$(ss_delta "$c1" "$c2")"
    echo "  SS-WORK multi=1 [$w1] multi=0 [$w2]"
    echo "  SS-SITES ids=[$SSIDS] multi=1 ran=[${d1[*]:0:6}] skipped=[${d1[*]:6:6}]  multi=0 ran=[${d0[*]:0:6}] skipped=[${d0[*]:6:6}]"
    SSV=""; k=0
    for id in $SSIDS; do
        if [ "${d1[$k]:-0}" -gt 0 ] && [ "${d1[$((k+6))]:-0}" = 0 ] && [ "${d0[$((k+6))]:-0}" -gt 0 ] && [ "${d0[$k]:-0}" = 0 ]; then
            SSV="$SSV$id:SHOWN,"
        else
            SSV="$SSV$id:VACUOUS,"
        fi
        k=$((k+1))
    done
    case "$w1$w2" in *work_rc=0*work_rc=0*) ;; *) SSV="${SSV}WORK-INCOMPLETE" ;; esac
    ECA=0; [ "$ARM" = evictfix ] && ECA=1
    echo "  B_SWITCHES $(rs 30 "$B" "echo $ECA > $P/evict_open_clear_alone; echo 1 > $P/dbg_last_close_no_clear; echo sole_survivor_multi=\$(cat $P/sole_survivor_multi) evict_open_clear_alone=\$(cat $P/evict_open_clear_alone) dbg_last_close_no_clear=\$(cat $P/dbg_last_close_no_clear)")"
    echo "  B_CLOSE $(rs 30 "$B" "kill \$(cat /tmp/omlc_holder.pid); sleep 1; dmesg | sed -n '/$MK/,\$p' | grep -a 'ino=$INO ' | grep -ac 'P977-LAST-CLOSE-NO-CLEAR'" | sed 's/^/left_by_close=/')"
    ev=$(rs 30 "$B" "sync -f $MNT; echo 3 > /proc/sys/vm/drop_caches; sleep 2; dmesg | sed -n '/$MK/,\$p' | grep -a 'P977-EVICT-CLEAR ino=$INO ' | tail -1 | cut -c1-260")
    echo "  B_EVICT ${ev:-no P977-EVICT-CLEAR line for ino=$INO}"
    if [ -n "$ev" ]; then
        EVOP=$(printf '%s' "$ev" | grep -ao ' op=-\?[0-9]*' | cut -d= -f2)
        EVSKIP=$(printf '%s' "$ev" | grep -ao 'skipped_alone=[0-9]*' | cut -d= -f2)
    fi
    rm0=$(rs 30 "$B" "dmesg | sed -n '/$MK/,\$p' | grep -a 'P977-REL-MARK ino=$INO ' | grep -a ' op=0 ' | tail -1 | cut -c1-220")
    [ -n "$rm0" ] && RELOP0=1
    echo "  B_REL_MARK_OP0 ${rm0:-none}"
    echo "  B_RESTORE $(rs 30 "$B" "echo 1 > $P/sole_survivor_multi; echo 1 > $P/evict_open_clear_alone; echo 0 > $P/dbg_last_close_no_clear; echo 0 > $P/sole_survivor_count; echo sole_survivor_multi=\$(cat $P/sole_survivor_multi) evict_open_clear_alone=\$(cat $P/evict_open_clear_alone) dbg_last_close_no_clear=\$(cat $P/dbg_last_close_no_clear)")"
    echo "  A_JOIN $(rs 180 "$A" "mount -t mxfs $DEV $MNT; echo rc=\$?" | tr '\n' ' ')"
elif [ "$ARM" = lone ]; then
    echo "  A_LEAVE $(rs 120 "$A" "umount $MNT; echo rc=\$?" | tr '\n' ' ')"
    sleep 3
    echo "  B_ALONE $(rs 30 "$B" "dmesg | grep -a 'MXFS-MEMBERSHIP' | tail -1 | grep -ao 'active_count=[0-9]*'")"
    echo "  B_CLOSE $(rs 30 "$B" "kill \$(cat /tmp/omlc_holder.pid); sleep 1; dmesg | sed -n '/$MK/,\$p' | grep -a 'ino=$INO ' | grep -ac 'P977-OPEN-CLEAR-RIDE\|P91-OPEN-EAGER-CLEAR'" | sed 's/^/clears_logged=/')"
    echo "  A_JOIN $(rs 180 "$A" "mount -t mxfs $DEV $MNT; echo rc=\$?" | tr '\n' ' ')"
else
    echo "  B_CLOSE $(rs 30 "$B" "kill \$(cat /tmp/omlc_holder.pid); sleep 1; dmesg | sed -n '/$MK/,\$p' | grep -a 'ino=$INO ' | grep -ac 'P977-OPEN-CLEAR-RIDE\|P91-OPEN-EAGER-CLEAR'" | sed 's/^/clears_logged=/')"
fi
sleep 2
echo "  B_FDS_ON_F $(rs 30 "$B" "ls -l /proc/[0-9]*/fd 2>/dev/null | grep -c 'omlc_$LABEL'")"

UMK="OMLC-UNLINK-$LABEL-$$"
rs 30 "$A" "echo $UMK > /dev/kmsg; rm -f $F; sync -f $MNT; echo 3 > /proc/sys/vm/drop_caches" > /dev/null
sleep "$OBSERVE_S"
rs 30 "$A" "dmesg | sed -n '/$UMK/,\$p'" > "$OUT/A_after_unlink.txt" 2>/dev/null
rs 30 "$B" "dmesg | sed -n '/$MK/,\$p'" > "$OUT/B_window.txt" 2>/dev/null
defer=$(grep -a "ino=$INO " "$OUT/A_after_unlink.txt" | grep -ac 'P87-OPEN-DEFER ')
retry=$(grep -a "ino=$INO " "$OUT/A_after_unlink.txt" | grep -ac 'P88-REAP-RETRY')
check=$(grep -a "ino=$INO " "$OUT/A_after_unlink.txt" | grep -ac 'P87-OPEN-CHECK')
last=$(grep -a "ino=$INO " "$OUT/A_after_unlink.txt" | grep -a 'P87-OPEN-DEFER \|P87-OPEN-CHECK' | tail -1 | cut -c1-220)
echo "  A after unlink over ${OBSERVE_S}s: open_checks=$check defers=$defer reap_retries=$retry"
[ -n "$last" ] && echo "  last: $last"

if [ "${pub:-0}" = 0 ]; then echo "RESULT: VACUOUS label=$LABEL arm=$ARM — B never published its open mark (no P90 for ino=$INO) evidence=$OUT"; exit 1; fi
if [ "$ARM" = evictctl ] || [ "$ARM" = evictfix ]; then
    F9="label=$LABEL arm=$ARM pub=$pub evict_op=$EVOP skipped_alone=$EVSKIP rel_mark_op0=$RELOP0 defers=${defer:-0} reap_retries=${retry:-0} open_checks=${check:-0} ss_sites=$SSV sv=$SV evidence=$OUT"
    if [ "$EVOP" = none ] || [ -z "$EVOP" ]; then
        echo "RESULT: VACUOUS $F9 — no P977-EVICT-CLEAR for ino=$INO: the inode was not evicted with a published mark"; exit 1
    fi
    if [ "$ARM" = evictctl ]; then
        if [ "$EVOP" = 0 ] && [ "$EVSKIP" = 1 ] && [ "${defer:-0}" -ge 2 ]; then
            echo "RESULT: PASS $F9 — the control shows it: the lone evict release carried no clear and A deferred the free ${defer} times"; exit 0
        fi
        echo "RESULT: VACUOUS $F9 — the control did not show the skipped clear and the deferral together"; exit 1
    fi
    if [ "$EVOP" != -1 ]; then echo "RESULT: FAIL $F9 — the fix arm's evict release did not carry the clear"; exit 1; fi
    if [ "${defer:-0}" -ge 2 ]; then echo "RESULT: FAIL $F9 — A deferred the free ${defer} times after an evict release that carried the clear"; exit 1; fi
    echo "RESULT: PASS $F9"; exit 0
fi
if [ "$ARM" = lone ] && [ "${defer:-0}" -ge 2 ]; then
    echo "RESULT: DEFECT label=$LABEL arm=lone — A deferred the free $defer times on B's mark with no fd open anywhere evidence=$OUT"; exit 1
fi
if [ "${defer:-0}" -ge 2 ]; then echo "RESULT: FAIL label=$LABEL arm=$ARM — the control deferred $defer times evidence=$OUT"; exit 1; fi
echo "RESULT: CLEAN label=$LABEL arm=$ARM defers=${defer:-0} evidence=$OUT"; exit 0
