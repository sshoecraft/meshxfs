#!/bin/bash
# caw_join_slow_purge.sh — does a CAW joiner keep beating while its own-slot
# reclaim scans the lock region, or is it silent long enough for its peer to
# declare it dead and fence it mid-join?
#
# WHAT THIS IS ABOUT.  mxfs_v5_dlm_init claims the heartbeat slot, proves COMPARE
# AND WRITE on it, and then runs the own-slot reclaim (a scan of all 65536 lock
# slots) before step 6 starts the heartbeat.  A healthy scan is under a second,
# but on a stalled LUN it ran 17 s and more, and at the 12 s default death window
# the peer saw the fresh slot "frozen since first sight", fenced it with PREEMPT
# AND ABORT and the joiner reset
# (D-CAW-JOINER-CLAIMS-SLOT-THEN-SILENT-THROUGH-MOUNT-PURGE-IS-FENCED).
#
# WHY IT NEEDS INJECTION.  caw_inject_purge_delay_ms parks the next purge at its
# entry; armed on B before its mount, that purge is the mount's own-slot reclaim.
# DELAY_MS defaults to 20 s, past the 12 s window.
#
# THE TWO ARMS, on one build:
#
#   control  dl_hb_at_claim=0: the heartbeat starts after the reclaim, as before
#            the fix.  PASSES when it reproduces the defect: A declares B's slot
#            dead during B's mount.
#
#   fix      dl_hb_at_claim=1 (the default): B beats from its admitted claim,
#            monitoring nothing until step 6 has installed its death callbacks.
#            A declares nothing, fences nothing, B's mount succeeds, B is not
#            self-fenced, and work B writes after the join is read back on A.
#
# THE BUDGET (derived, a timeout is a failure):
#   prep 300 (measured 48-69) + umount 30 (a clean unmount measures 1-4 s) +
#   the mount: the park DELAY_MS plus a healthy CAW join (measured 5-15 s) at 2x,
#   so DELAY_MS/1000 + 30 + captures, liveness and cleanup 180.  With DELAY_MS=20000
#   that is 560 s.  Caller bound 620 s.
#
# THE FENCED JOINER'S MOUNT.  A control lap is a joiner fenced mid-mount, which
# is also the trigger of
# D-FENCED-JOINER-MOUNT-WAITS-OUT-72S-RECOVERY-BARRIER-AFTER-AUTHORITY-CLOSED:
# its authority closes, and a mount that reaches the recovery barrier after that
# waited there up to its 72 s ghost bound.  BAA sets barrier_auth_abort on B
# (1, the default: the barrier fails a closed mount -EIO, P-BARRIER-AUTH-CLOSED;
# 0: as before, the control).  A control lap whose mount failed before the
# barrier (its log recovery write refused) does not reach it: BARRIER=unreached,
# reported, not graded.  For the BAA=0 arm MOUNT_BOUND_S must cover the bound:
# claim 3 + the park 20 + the barrier's 72 + 25 = 120.
#
# Usage: tests/caw_join_slow_purge.sh <label>
# Env:   ARM (control|fix, default fix), DELAY_MS (20000), BAA (1),
#        MOUNT_BOUND_S (DELAY_MS/1000 + 30),
#        MXFS_NODE_LIST (test1,test2), MXFS_CONFIG (2/disk/caw/direct)
# Exit 0 PASS, 1 FAIL, 2 ABORT/INFRA.
set -u
LABEL=${1:?label}
cd "$(dirname "$0")/.." || exit 2
export MXFS_NODE_LIST=${MXFS_NODE_LIST:-test1,test2}
export MXFS_CONFIG=${MXFS_CONFIG:-2/disk/caw/direct}
A=${MXFS_NODE_LIST%%,*}
B=${MXFS_NODE_LIST##*,}          # the joiner whose reclaim is parked
ARM=${ARM:-fix}
DELAY_MS=${DELAY_MS:-20000}
BAA=${BAA:-1}
SSH=tools/mxfs_sshpass.sh
MNT=/mnt/shared
PARM=/sys/module/mxfs/parameters
OUT=/mxfs/evidence/$(date -u +%Y%m%dT%H%M%SZ)_cawjoin_${LABEL}_$ARM
mkdir -p "$OUT"
fails=0
. "$(dirname "$0")/lib/rig.sh"
VIRSH="timeout 30 virsh -c qemu:///system"
MARK="CAWJOIN-MARK-$LABEL-$ARM-$(date -u +%H%M%S)"
echo "=== caw_join_slow_purge label=$LABEL arm=$ARM A=$A B(joiner)=$B delay_ms=$DELAY_MS config=$MXFS_CONFIG $(date -u +%FT%TZ) ==="
s0=$(date +%s)
el() { echo $(( $(date +%s) - s0 )); }
field(){ grep -aoE "(^| )$2=[^ ]*" "$1" | head -1 | cut -d= -f2; }

case "$ARM" in control) HB=0 ;; fix) HB=1 ;; *) echo "ABORT: unknown ARM=$ARM"; exit 2;; esac
case "$MXFS_CONFIG" in */caw/*) ;; *) echo "ABORT: the reclaim scan is CAW-only; $MXFS_CONFIG cannot reach it"; exit 2;; esac

for sym in P-INJ-PURGE-DELAY P-HB-AT-CLAIM P-HB-AT-CLAIM-MONITOR P-HB-GHOST-DEAD; do
    [ "$(strings -a mxfs.ko | grep -c "$sym")" != 0 ] || {
        echo "ABORT: mxfs.ko carries no $sym, so there is nothing here to measure"
        echo "RESULT: ABORT label=$LABEL stage=build evidence=$OUT"; exit 2; }
done
for knob in caw_inject_purge_delay_ms dl_hb_at_claim barrier_auth_abort; do
    modinfo mxfs.ko 2>/dev/null | grep -q "parm: *$knob" || {
        echo "ABORT: mxfs.ko has no $knob parameter"
        echo "RESULT: ABORT label=$LABEL stage=build evidence=$OUT"; exit 2; }
done

for n in "$A" "$B"; do
    st=$($VIRSH domstate "$n" 2>/dev/null | head -1)
    [ "$st" = running ] || { echo "STAGE $n was '$st' — starting it"; $VIRSH start "$n" >/dev/null 2>&1; }
done
w=0
for n in "$A" "$B"; do
    until [ "$(timeout 15 $SSH "$n" 'test -e /run/nologin && echo booting || echo ready' 2>/dev/null | grep -a 'booting\|ready' | tail -1)" = ready ] || [ $w -ge 40 ]; do
        w=$((w+1)); sleep 5
    done
done
echo "STAGE boot-wait polls=$w at +$(el)s"

MXFS_FORCE_PREP=1 timeout 300 ./run.sh "$MXFS_CONFIG" prep_cluster > "$OUT/prep.log" 2>&1
prc=$?
echo "STAGE prep rc=$prc wall=$(el)s  $(grep -am1 'prep_cluster OK\|FAIL' "$OUT/prep.log" | cut -c1-140)"
[ $prc = 0 ] || { echo "RESULT: ABORT label=$LABEL stage=prep evidence=$OUT"; exit 2; }
for n in "$A" "$B"; do
    rs 20 "$n" "cat /sys/module/mxfs/srcversion" > "$OUT/${n}_srcversion.txt"
done
echo "STAGE build on the fleet: $A=$(cat "$OUT/${A}_srcversion.txt") $B=$(cat "$OUT/${B}_srcversion.txt")"
mxfs_dev_resolve "$B"; MXFS_DEV=$MXFS_DEV_RESOLVED; export MXFS_DEV
echo "STAGE device on $B: $MXFS_DEV"

# ---- 1. B leaves cleanly, so its next mount is a fresh join to A
for n in "$A" "$B"; do rs 20 "$n" "echo $MARK > /dev/kmsg" >/dev/null; done
measure "$B" 30 "$OUT/B_umount.txt" '^UMOUNT rc=' "B's clean unmount before the join" \
    "timeout 25 umount $MNT; echo UMOUNT rc=\$? still=\$(grep -c ' $MNT ' /proc/mounts)"
ck "B left cleanly" "$(field "$OUT/B_umount.txt" rc)" 0
ck "B's mount is gone" "$(field "$OUT/B_umount.txt" still)" 0
[ $fails = 0 ] || { echo "RESULT: ABORT label=$LABEL stage=umount evidence=$OUT"; exit 2; }

# ---- 2. arm the slow reclaim and the arm's heartbeat order on B
measure "$B" 30 "$OUT/B_arm.txt" '^ARMED ' "the arming of $ARM on $B" \
    "echo $DELAY_MS > $PARM/caw_inject_purge_delay_ms; echo $HB > $PARM/dl_hb_at_claim; echo $BAA > $PARM/barrier_auth_abort; echo ARMED delay=\$(cat $PARM/caw_inject_purge_delay_ms) hb=\$(cat $PARM/dl_hb_at_claim) baa=\$(cat $PARM/barrier_auth_abort)"
echo "STAGE armed delay=$(field "$OUT/B_arm.txt" delay) hb_at_claim=$(field "$OUT/B_arm.txt" hb) barrier_auth_abort=$(field "$OUT/B_arm.txt" baa) at +$(el)s"
[ "$(field "$OUT/B_arm.txt" delay)" = "$DELAY_MS" ] && [ "$(field "$OUT/B_arm.txt" hb)" = "$HB" ] && [ "$(field "$OUT/B_arm.txt" baa)" = "$BAA" ] || {
    echo "RESULT: ABORT label=$LABEL stage=arm evidence=$OUT"; exit 2; }

# ---- 3. THE MEASUREMENT: B joins with its reclaim parked.  The mount runs
#         detached on B, so a control arm whose node is fenced and reset still
#         leaves A's side of the story to read.
MBOUND=${MOUNT_BOUND_S:-$(( DELAY_MS / 1000 + 30 ))}
rs 20 "$B" "echo $MARK-JOIN > /dev/kmsg; nohup sh -c 's=\$(date +%s); timeout $MBOUND mount -t mxfs $MXFS_DEV $MNT; echo MOUNT rc=\$? secs=\$(( \$(date +%s) - s ))' > /run/cawjoin_mount.log 2>&1 &
echo LAUNCHED" > "$OUT/B_launch.txt"
ck "the join was launched on B" "$(cnt "$OUT/B_launch.txt" '^LAUNCHED')" 1
t=0; B_UP=1
while [ $t -lt $(( MBOUND + 20 )) ]; do
    sleep 5; t=$((t+5))
    r=$(rs 10 "$B" "cat /run/cawjoin_mount.log 2>/dev/null")
    if [ -z "$r" ] && ! timeout 10 $SSH "$B" true >/dev/null 2>&1; then B_UP=0; fi
    printf '%s\n' "$r" | grep -aq '^MOUNT rc=' && break
    [ $B_UP = 0 ] && break
done
rs 20 "$B" "cat /run/cawjoin_mount.log" > "$OUT/B_mount.txt"
echo "STAGE join wait=${t}s b_reachable=$B_UP mount: $(grep -a '^MOUNT' "$OUT/B_mount.txt" | head -1) at +$(el)s"

# ---- 4. A's verdict on B's slot, read off A's own journal
measure "$A" 60 "$OUT/A_journal.txt" '^JOURNAL_END$' "A's journal from the mark" \
    "dmesg | sed -n '/$MARK/,\$p' | cut -c1-700; echo JOURNAL_END"
A_GHOST=$(cnt "$OUT/A_journal.txt" 'P-HB-GHOST-DEAD')
A_EXPIRE=$(cnt "$OUT/A_journal.txt" 'is no longer responding (heartbeat expired')
A_FENCE=$(cnt "$OUT/A_journal.txt" 'P-PR-FENCE')
echo "STAGE A: ghost_dead=$A_GHOST expired=$A_EXPIRE pr_fence=$A_FENCE"
grep -a 'P-HB-GHOST-DEAD\|no longer responding\|P-PR-FENCE' "$OUT/A_journal.txt" | sed 's/.*mxfs: /    /' | cut -c1-200 | head -4

if [ $B_UP = 1 ]; then
    measure "$B" 60 "$OUT/B_journal.txt" '^JOURNAL_END$' "B's journal from the mark" \
        "dmesg | sed -n '/$MARK/,\$p' | cut -c1-700; echo JOURNAL_END"
    grep -a 'P-HB-AT-CLAIM\|P-INJ-PURGE-DELAY\|P-H22-PURGE-MASK DONE\|heartbeat thread started\|P236-SELF-FENCE' "$OUT/B_journal.txt" | sed 's/.*mxfs: /    /' | cut -c1-200 | head -8
fi

case "$ARM" in
control)
    # The defect, reproduced on this build: B silent from its claim through
    # the parked reclaim, A's monitor declares the fresh slot dead.
    ckge "A declared the joiner's slot dead during its mount" "$(( A_GHOST + A_EXPIRE ))" 1
    # The fenced joiner's mount and the barrier.  Uptimes come from B's own
    # log: the closure, the barrier's first line after it, and its exit.
    if [ $B_UP = 1 ]; then
        up() { grep -a "$1" "$OUT/B_journal.txt" | head -1 | sed -n 's/^\[ *\([0-9.]*\)\].*/\1/p'; }
        T_CLOSE=$(up 'P290-AUTH-CLOSED')
        T_BAR=$(awk -v c="${T_CLOSE:-0}" '/MXFS mount barrier|P-BARRIER-/{ if (match($0, /^\[ *[0-9.]+\]/)) { t=substr($0, 2, RLENGTH-2)+0; if (c > 0 && t >= c) { print t; exit } } }' "$OUT/B_journal.txt")
        T_END=$(up 'mount ABORTED\|P-BARRIER-CLOCK')
        MRC=$(field "$OUT/B_mount.txt" rc); MSEC=$(field "$OUT/B_mount.txt" secs)
        if [ -z "$T_CLOSE" ] || [ -z "$T_BAR" ]; then
            echo "STAGE BARRIER=unreached closure=${T_CLOSE:-none} -- the mount ended before the barrier (rc=$MRC secs=$MSEC); not graded"
        else
            WAIT_S=$(awk -v a="$T_CLOSE" -v b="${T_END:-0}" 'BEGIN{ if (b > 0) printf "%.1f", b - a; else print "none" }')
            echo "STAGE BARRIER=reached closure=$T_CLOSE barrier_after=$T_BAR end=${T_END:-none} closure_to_end_s=$WAIT_S mount rc=$MRC secs=$MSEC baa=$BAA"
            grep -a 'P-BARRIER-AUTH-CLOSED\|P-BARRIER-CLOCK\|P-BARRIER-GHOST-EXTEND' "$OUT/B_journal.txt" | sed 's/.*MXFS /    /' | cut -c1-200 | head -4
            if [ "$BAA" = 1 ]; then
                ckge "the barrier failed the closed mount by its authority" "$(cnt "$OUT/B_journal.txt" 'P-BARRIER-AUTH-CLOSED')" 1
                ck "the fenced mount returned an error, not a timeout" "$([ -n "$MRC" ] && [ "$MRC" != 0 ] && [ "$MRC" != 124 ] && echo error || echo "rc=$MRC")" error
                ck "the barrier let go within 5 s of the closure" "$(awk -v w="$WAIT_S" 'BEGIN{ print (w != "none" && w + 0 <= 5) ? "yes" : "no" }')" yes
            else
                echo "    (control: barrier_auth_abort=0 -- the wait above is the defect's measure)"
            fi
        fi
    fi
    ;;
fix)
    ck "B stayed reachable through its join" "$B_UP" 1
    ck "B's mount succeeded" "$(field "$OUT/B_mount.txt" rc)" 0
    ckge "the reclaim was parked past the window" "$(cnt "$OUT/B_journal.txt" "P-INJ-PURGE-DELAY ms=$DELAY_MS")" 1
    ckge "B beat from its claim" "$(cnt "$OUT/B_journal.txt" 'P-HB-AT-CLAIM slot=[0-9]* rc=0')" 1
    ckge "B's monitor came on after step 6" "$(cnt "$OUT/B_journal.txt" 'P-HB-AT-CLAIM-MONITOR')" 1
    ck "B's claim beat preceded the parked reclaim" \
       "$(grep -an 'P-HB-AT-CLAIM slot\|P-INJ-PURGE-DELAY' "$OUT/B_journal.txt" | head -1 | grep -c 'P-HB-AT-CLAIM slot')" 1
    ck "A declared nothing dead" "$(( A_GHOST + A_EXPIRE ))" 0
    ck "A fenced nothing" "$A_FENCE" 0
    ck "B was not self-fenced" "$(cnt "$OUT/B_journal.txt" 'P236-SELF-FENCE')" 0
    ck "B: zero BUG / Oops" "$(cnt "$OUT/B_journal.txt" 'BUG:\|Oops')" 0
    # ---- 5. the joined pair serves: B writes, A reads it back
    measure "$B" 60 "$OUT/B_write.txt" '^W_END$' "B writes after the join" \
        "d=$MNT/cawjoin_$LABEL; mkdir -p \$d && printf 'joined-%s\n' $LABEL > \$d/f && sync -f $MNT && echo W_OK; echo W_END"
    ck "B accepts work after the join" "$(cnt "$OUT/B_write.txt" '^W_OK$')" 1
    measure "$A" 60 "$OUT/A_read.txt" '^R_END$' "A reads B's file" \
        "cat $MNT/cawjoin_$LABEL/f 2>&1; echo R_END"
    ck "A reads what B wrote" "$(cnt "$OUT/A_read.txt" "^joined-$LABEL\$")" 1
    ;;
esac
ck "A: zero BUG / Oops" "$(cnt "$OUT/A_journal.txt" 'BUG:\|Oops')" 0
measure "$A" 30 "$OUT/A_live.txt" '^A_END$' "A still serving" \
    "echo A_MOUNTED=\$(grep -c ' $MNT ' /proc/mounts); echo A_END"
ck "A is still mounted" "$(field "$OUT/A_live.txt" A_MOUNTED)" 1

# ---- 6. never leave an injection armed for the next lap
[ $B_UP = 1 ] && rs 20 "$B" "echo 0 > $PARM/caw_inject_purge_delay_ms 2>/dev/null; echo 1 > $PARM/dl_hb_at_claim 2>/dev/null; echo 1 > $PARM/barrier_auth_abort 2>/dev/null; true" >/dev/null 2>&1

echo "RESULT: $( [ $fails = 0 ] && echo PASS || echo FAIL ) label=$LABEL arm=$ARM fails=$fails wall=$(el)s evidence=$OUT"
[ $fails = 0 ]
