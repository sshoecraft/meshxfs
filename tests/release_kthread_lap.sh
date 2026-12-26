#!/bin/bash
# tests/release_kthread_lap.sh <label> -- while a file's lock is on its way to the other node, can a kernel thread of the
# node that is giving it up start a new write to the file?  On a prepared 2-node rig (a '#@pool 2' lap queue's prep_cluster
# first).
#
# A loop device over a file (a container's disk image) and an NFS server write through kernel threads.  A release of the file
# lets kernel threads work under the outgoing grant, because its own page writeback needs them; mxfs.rel_late_run bit 128
# (xfs/xfs_mxfs_ilock.c, mxfs_rel_admits_kthread) lets in only those the release waits for.  Without it a loop write that was
# let in and is then delayed goes on after the unlock, beside the node that has the file now.
#
# What this lap shows is that: who is let in, and that the thread goes on with the grant gone.  It does not show damage.  The
# held admission is that of the write's I/O lock; the write then takes the inode lock, finds the node without a grant, asks for
# one of its own and reads the inode again, so a loop write puts itself right (6 of 6 control rounds, build 1779CB26).  A thread
# whose first lock is the inode lock (an NFS server changing a file's attributes) has no such second request.
#
# Node V has a loop device over the sparse file F and holds F exclusive; node P writes block J of F, which is the recall.  V's
# release is held 0.6 s where its pages are home and the threads are still let in (dbg_rel_pause_stage 7), and in that time a
# 4 KiB write to block K goes through the loop device.  A thread that is let in is held 1.5 s (dbg_rel_kthread_hold_ms), as one
# that waits for the inode's rwsem would be.  Then both nodes sync, drop their caches and read both blocks.  Two arms, the
# fixed one first, because the control can damage the file:
#   fix   rel_late_run as loaded (the default)    the loop's thread waits for the release and asks for a grant of its own
#   ctl   127                                     it is let in and writes after the unlock
# A round is EXPOSED when the lever fired and, in fix, a kernel thread was made to wait (rel_kthread_waits_n rose), in ctl, one
# was let in, held, and went on when the release was over and the node had no grant (P-DBG-REL-KTHREAD-HOLD-END open=0
# mode=0).  Both writes had returned success; LOST counts the rounds in which one of the two blocks is missing on either node.
#
# RESULT (one line):  PASS     every round exposed, every fixed round kept both blocks on both nodes with no fault line
#                     FAIL     a fixed round lost a block or logged a fault, or a step failed in one
#                     VACUOUS  a round was not exposed
# Usage (inside a '#@pool 2' queue): [ROUNDS=3] tests/release_kthread_lap.sh <label>
# Bound (derived): a round is the 2.1 s of the two holds, two syncs and four ssh round trips: ~6 s; six rounds 36 s, logs and
# knobs 15 s.  A queue line bounds it at 110.
# Evidence: /mxfs/evidence/release_kthread/<UTC stamp>_<label>/
set -u
LABEL=${1:?usage: [ROUNDS=<n>] tests/release_kthread_lap.sh <label>}
cd "$(dirname "$0")/.." || exit 2
NL=${MXFS_NODE_LIST:?MXFS_NODE_LIST: the two pool nodes, from a lap queue with '#@pool 2' (tests/lap_queue.sh)}
case $NL in *,*) ;; *) echo "RESULT: FAIL label=$LABEL MXFS_NODE_LIST=[$NL] names one node; this lap needs two"; exit 2 ;; esac
V=${NL%%,*} PEER=${NL#*,} PEER=${PEER%%,*} ROUNDS=${ROUNDS:-3}
MNT=/mnt/shared TOP=/mnt/shared/rkl_$LABEL P=/sys/module/mxfs/parameters K=100 J=300
EVID=/mxfs/evidence/release_kthread/$(date -u +%Y%m%dT%H%M%SZ)_$LABEL
mkdir -p "$EVID" || exit 2
on() {  # <host> <seconds> <command>
    timeout "$2" tools/mxfs_sshpass.sh "$1" "timeout -k 2 $(($2 - 2)) bash -c $(printf '%q' "$3")" < /dev/null 2>&1 | grep --line-buffered -avE '^Warning:|^Unauthorized|^If you|^$'
    return "${PIPESTATUS[0]}"
}
say() { echo "[$(date -u +%H:%M:%S)] $*" | tee -a "$EVID/log"; }
die() { say "RESULT: FAIL label=$LABEL $* evidence=$EVID"; exit 2; }
fld() { sed -nE "s/.*(^| )$1=([0-9-]+).*/\2/p" <<<"$2" | tail -1; }   # <field> <line>: its number, or nothing
disarm="echo 0 > $P/dbg_rel_pause_ms; echo 0 > $P/dbg_rel_pause_stage; echo 0 > $P/dbg_rel_pause_trample; echo 0 > $P/dbg_rel_kthread_hold_ms; echo 0 > $P/dbg_rel_pause_ino"
trap 'on "$V" 15 "$disarm; ${DEF:+echo $DEF > $P/rel_late_run;} for l in \$(losetup -n -O NAME,BACK-FILE | grep -a rkl_ | cut -d\" \" -f1); do losetup -d \$l; done" > /dev/null' EXIT

for h in "$V" "$PEER"; do
    [ "$(on "$h" 12 "grep -c ' $MNT mxfs ' /proc/mounts")" = 1 ] || die "$h has no mxfs mount on $MNT; prepare the rig first"
done
DEF=$(on "$V" 12 "[ -w $P/dbg_rel_kthread_hold_ms ] && [ -r $P/rel_kthread_waits_n ] && cat $P/rel_late_run" | grep -aoE '^[0-9]+$')
[ $((${DEF:-0} & 192)) = 192 ] || die "rel_late_run=[$DEF] on $V: the fixed arm runs the module's own setting, which must have bits 64 and 128, and the module its lever"
say "label=$LABEL holder=$V peer=$PEER rounds=$ROUNDS rel_late_run=$DEF srcversion=$(on "$V" 12 'cat /sys/module/mxfs/srcversion') evidence=$EVID"
on "$V" 20 "modprobe loop; rm -rf $TOP; mkdir -p $TOP && sync && echo OK" | grep -q OK || die "could not make $TOP on $V"
for h in "$V" "$PEER"; do on "$h" 12 "echo RKL-START-$LABEL > /dev/kmsg"; done
cnt="echo CNT waits=\$(cat $P/rel_kthread_waits_n) lostgrant=\$(cat $P/rel_lost_grant_n) modeleft=\$(cat $P/rel_mode_left_n)"
block() { printf "'%s'" "yes $1 | head -c 4096"; }   # one 4 KiB block of a text, as a shell word

round() {  # <arm> <rel_late_run> <round>
    local arm=$1 late=$2 f=$TOP/$1$3 log=$EVID/$1$3 wv wp h k tl="loop-$1-$3" tp="peer-$1-$3"
    # V takes F exclusive through the loop device, then the levers are armed on F
    on "$V" 45 "F=$f; truncate -s 8M \$F && L=\$(losetup -f --show \$F) || exit 9
        eval $(block prime) | dd of=\$L bs=4096 seek=1 count=1 iflag=fullblock oflag=direct conv=notrunc status=none; sync \$F; i=\$(stat -c %i \$F)
        echo $late > $P/rel_late_run; $cnt; echo \$i > $P/dbg_rel_pause_ino; echo 7 > $P/dbg_rel_pause_stage; echo 600 > $P/dbg_rel_pause_ms
        echo 1500 > $P/dbg_rel_kthread_hold_ms; echo 3 > $P/dbg_rel_pause_trample; echo ARMED ino=\$i
        for k in \$(seq 1 1000); do [ \$(cat $P/dbg_rel_pause_trample) = 0 ] && break; sleep 0.01; done
        t0=\$(date +%s%N); eval $(block "$tl") | dd of=\$L bs=4096 seek=$K count=1 iflag=fullblock oflag=direct conv=notrunc status=none; rc=\$?
        echo HOLDER fired=\$((k < 1000 ? 1 : 0)) rc=\$rc took_ms=\$(((\$(date +%s%N) - t0) / 1000000)); $cnt; $disarm; sync; losetup -d \$L
        dmesg | grep -aE \"P-DBG-REL-(ONCE|KTHREAD-HOLD|KTHREAD-HOLD-END) ino=\$i \" | tail -3" > "$log.v" 2>&1 & wv=$!
    for k in $(seq 1 200); do grep -aq '^ARMED ' "$log.v" && break; sleep 0.1; done
    # P's write is the recall; what it then reads of block K says whether it was served the loop's write
    on "$PEER" 40 "F=$f; t0=\$(date +%s%N); eval $(block "$tp") | dd of=\$F bs=4096 seek=$J count=1 iflag=fullblock conv=notrunc,fsync status=none; echo PEER rc=\$? took_ms=\$(((\$(date +%s%N) - t0) / 1000000))
        echo SEES \$(dd if=\$F bs=4096 skip=$K count=1 status=none | tr -d '\\0' | head -1)" > "$log.p" 2>&1 & wp=$!
    wait "$wv"; wait "$wp"
    BAD=""
    for h in "$V" "$PEER"; do
        on "$h" 20 "sync; echo 3 > /proc/sys/vm/drop_caches; for b in $K $J; do dd if=$f bs=4096 skip=\$b count=1 status=none | md5sum | sed s/^/BLOCK\ \$b\ /; done" > "$log.read_$h"
        grep -q "^BLOCK $K $(yes "$tl" | head -c 4096 | md5sum | cut -d' ' -f1)" "$log.read_$h" || BAD="$BAD $h:loop-block"
        grep -q "^BLOCK $J $(yes "$tp" | head -c 4096 | md5sum | cut -d' ' -f1)" "$log.read_$h" || BAD="$BAD $h:peer-block"
    done
    A=$(grep -a '^CNT' "$log.v" | head -1) Z=$(grep -a '^CNT' "$log.v" | tail -1) H=$(grep -a '^HOLDER' "$log.v" | tail -1)
    PE=$(grep -a '^PEER' "$log.p" | tail -1) SEES=$(grep -a '^SEES' "$log.p" | tail -1 | cut -d' ' -f2) E=$(grep -a 'KTHREAD-HOLD-END' "$log.v" | tail -1)
}

declare -A exposed lost
for spec in "fix $DEF" "ctl 127"; do
    read -r arm late <<<"$spec"
    exposed[$arm]=0 lost[$arm]=0
    [ "$arm" = ctl ] && for h in "$V" "$PEER"; do on "$h" 12 "echo RKL-CTL-$LABEL > /dev/kmsg"; done
    for r in $(seq 1 "$ROUNDS"); do
        round "$arm" "$late" "$r"
        [ -n "$A" ] && [ -n "$Z" ] && [ -n "$H" ] && [ -n "$PE" ] || die "$arm round $r did not finish: arm=[$A] end=[$Z] holder=[$H] peer=[$PE]"
        [ "$(fld rc "$H")" = 0 ] && [ "$(fld rc "$PE")" = 0 ] || die "$arm round $r: a write failed: holder=[$H] peer=[$PE]"
        w=$(( $(fld waits "$Z") - $(fld waits "$A") )) ok=0
        if [ "$(fld fired "$H")" = 1 ]; then
            if [ "$arm" = fix ]; then [ "$w" -gt 0 ] && ok=1; else [ "$(fld open "$E")" = 0 ] && [ "$(fld mode "$E")" = 0 ] && ok=1; fi
        fi
        exposed[$arm]=$((exposed[$arm] + ok))
        [ -n "$BAD" ] && lost[$arm]=$((lost[$arm] + 1))
        say "$arm $r rel_late_run=$late exposed=$ok kthread_waits=$w loop_write_ms=$(fld took_ms "$H") peer_write_ms=$(fld took_ms "$PE") peer_saw=${SEES:-nothing} went_on_open=$(fld open "$E") went_on_mode=$(fld mode "$E") missing=${BAD:-none}"
    done
done
for h in "$V" "$PEER"; do on "$h" 40 "dmesg | tac | sed '/RKL-START-$LABEL/q' | tac" > "$EVID/kmsg_$h.txt"; done
F='BUG:|Oops|blocked for more than|Filesystem has been shut down|Corruption of in-memory|P-ACQ-MODE-LOWERED|P-REL-LOST-GRANT|P247-AUTH-PHANTOM-LOSS'
faults=0
for h in "$V" "$PEER"; do
    grep -q "RKL-CTL-$LABEL" "$EVID/kmsg_$h.txt" || die "the kernel log of $h does not reach back to the fixed arm"
    faults=$((faults + $(sed "/RKL-CTL-$LABEL/q" "$EVID/kmsg_$h.txt" | grep -cE "$F")))
done
res=PASS rc=0
[ "${exposed[fix]}" = "$ROUNDS" ] && [ "${exposed[ctl]}" = "$ROUNDS" ] || { res=VACUOUS; rc=1; }
[ "${lost[fix]}" = 0 ] && [ "$faults" = 0 ] || { res=FAIL; rc=1; }
say "RESULT: $res label=$LABEL rounds=$ROUNDS exposed_fix=${exposed[fix]} exposed_ctl=${exposed[ctl]} lost_fix=${lost[fix]} lost_ctl=${lost[ctl]} faults_fix=$faults evidence=$EVID"
exit $rc
