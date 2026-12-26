#!/bin/bash
# rejoin_holder_lap.sh -- one lap of D-REJOIN-MOUNTS-AGAIN-WHILE-ANOTHER-MOUNT-HOLDS-THE-SHUT-DOWN-SUPERBLOCK:
# tools/mxfs_rejoin.sh itself, run on a node whose shut-down filesystem has a second holder, on a prepared
# rig of two or more nodes (both named nodes mounted at /mnt/shared: `./run.sh <config> --group <g>
# prep_cluster` first).
#
# lapq_shd1 measured the record's mechanism by hand: a mount of the device at the vacated mount point,
# while a second holder (a bind mount, or a mount in another mount namespace) keeps the shut-down
# superblock alive, returns 0 on that superblock and every write through it fails.  This lap measures the
# program: MXFS_REJOIN_UNMOUNT_ALL=ARM (1: every mount of the device off and the device free before any
# mount is made again; 0: one mount point at a time, as before).  mount_refuse_shutdown_sb stays 0 on A
# (its default), so the kernel hands a mount the dead superblock as it does today, and only the program
# differs between the arms.
#
# The lap, on A (B stays mounted and is only watched):
#   1. fenced_rejoin_uevent=0 on A (no udev-started rejoin races this one) and mount_refuse_shutdown_sb=0,
#      read back; the program's settings in /root/rejoin_lap.conf on A (UNMOUNT_ALL=ARM, MAX=100,
#      MOUNT_TRIES=3, HOLD_WAIT_S=60)
#   2. A writes a file; the holder: HOLDER=bind mounts a directory of /mnt/shared (made and synced first,
#      so it survives the shutdown) at /mnt/rjh<tag>; HOLDER=ns starts `unshare -m --propagation private
#      sleep`, whose namespace copies /mnt/shared's mount
#   3. tests/mxfs_shutdown.sh shuts /mnt/shared down (a local shutdown, no fence); a write must fail
#   4. tools/mxfs_rejoin.sh <device> on A, its output kept; with HOLDER=ns the namespace's process is
#      killed RELEASE_S (default 20) seconds after the program starts, as an operator stopping the
#      container would
#   5. what the program left: its rc, whether it logged 'a new incarnation', whether it named another
#      namespace's mount, A's mounts of the device, a write through /mnt/shared (and through the bind
#      mount point), A's P-MOUNT-REUSE lines since the mark (shutdown=1: a mount handed the dead
#      superblock)
#   6. cleanup: the holder released, every mount of the device off A, A mounted again
#      (tests/remount_node.sh) unless the program's mount already takes writes, the knobs restored
#
#   RESULT: REJOINED      the program returned 0, every mount it made takes writes, and no mount after the
#                         program started was handed the shut-down superblock (the fix's prediction)
#   RESULT: FALSE-REJOIN  the program logged 'a new incarnation' for /mnt/shared while a write through it
#                         failed (the record's defect; the control's prediction)
#   RESULT: HELD          the program gave up (rc 1) naming another namespace's mount, nothing remounted
#   RESULT: OTHER         anything else (the line says which); RESULT: ABORT a precondition or step failed
# The line also carries the program's rc and log tallies, reuse=, the mounts, rejoin= (the cleanup's) and
# fault_lines= (BUG, Oops, hung task, corruption lines in either node's kernel log since the mark).
#
# Usage: HOLDER=bind|ns ARM=0|1 [RELEASE_S=20] tests/rejoin_holder_lap.sh <node-A> <node-B>
# Bound, derived: ~25 ssh calls at ~1 s; the shutdown ~1 s; the program: its unmounts (~1-5 s each), with
# ARM=1 and HOLDER=ns the wait for the namespace (RELEASE_S), a mount (~5 s on the rig, a new
# incarnation's join) or with ARM=0 a bind mount's three refused tries (2+4+8 s); the cleanup's remount
# (85 s per tests/remount_node.sh try, ~5-10 s healthy): ~1-2 min typical; the program itself is bounded
# here at 150 s; a queue line bounds the lap at 300 s.
# Evidence: /mxfs/evidence/rejoin_holder/<UTC stamp>_<A>/
# Exit: 0 REJOINED, 1 FALSE-REJOIN, 4 HELD, 3 OTHER, 2 ABORT.
set -u
REPO=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
SSH="$REPO/tools/mxfs_sshpass.sh"
A=${1:?node A}
B=${2:?node B}
HOLDER=${HOLDER:?HOLDER=bind or ns}
ARM=${ARM:?ARM=0 (the program as before) or 1 (every mount first)}
RELEASE_S=${RELEASE_S:-20}
case "$HOLDER" in bind|ns) ;; *) echo "RESULT: ABORT stage=args HOLDER must be bind or ns"; exit 2 ;; esac
case "$ARM" in 0|1) ;; *) echo "RESULT: ABORT stage=args ARM must be 0 or 1"; exit 2 ;; esac
MNT=/mnt/shared
P=/sys/module/mxfs/parameters
T=$(printf '%04x' $((RANDOM & 0xffff)))
HOLD=/mnt/rjh$T
CONF=/root/rejoin_lap.conf
PROG=/src/mxfs/tools/mxfs_rejoin.sh
STAMP=$(date -u +%Y%m%dT%H%M%SZ)
MARK="RJHLAP-MARK-$STAMP-$T"
OUT="/mxfs/evidence/rejoin_holder/${STAMP}_$A"
mkdir -p "$OUT" || { echo "RESULT: ABORT stage=evidence no directory"; exit 2; }

on() {  # <host> <timeout> <cmd>
    timeout "$2" "$SSH" "$1" "$3" < /dev/null 2>/dev/null | grep -avE '^Warning:|^Unauthorized|^If you'
    return "${PIPESTATUS[0]}"
}
nmounts() {  # mxfs mounts of the device A's own mountinfo lists
    on "$A" 20 "awk -v d=$devnum '\$3 == d { for (i = 7; i <= NF; i++) if (\$i == \"-\") break; if (\$(i + 1) == \"mxfs\") n++ } END { print n + 0 }' /proc/self/mountinfo"
}
writes() {  # <dir>: ok when a small file can be written and synced there
    on "$A" 20 "f=$1/rjh$T.\$\$; if echo x > \$f 2>/dev/null && sync -f $1 2>/dev/null; then rm -f \$f; echo ok; else echo fail; fi"
}

# 1. the precondition and the knobs
[ "$(on "$A" 20 "grep -c ' $MNT mxfs ' /proc/mounts")" = 1 ] || { echo "RESULT: ABORT stage=precondition $A does not have exactly one mxfs mount on $MNT evidence=$OUT"; exit 2; }
[ "$(on "$B" 20 "grep -c ' $MNT mxfs ' /proc/mounts")" = 1 ] || { echo "RESULT: ABORT stage=precondition $B does not have exactly one mxfs mount on $MNT evidence=$OUT"; exit 2; }
[ "$(on "$A" 20 "test -x $PROG && grep -c MXFS_REJOIN_UNMOUNT_ALL $PROG")" -ge 1 ] 2>/dev/null || { echo "RESULT: ABORT stage=precondition $A's $PROG lacks MXFS_REJOIN_UNMOUNT_ALL evidence=$OUT"; exit 2; }
dev=$(on "$A" 20 "awk '\$2 == \"$MNT\" && \$3 == \"mxfs\" {print \$1; exit}' /proc/mounts")
kname=$(on "$A" 20 "basename \$(readlink -f $dev)")
devnum=$(on "$A" 20 "cat /sys/class/block/$kname/dev 2>/dev/null")
[ -n "$dev" ] && [ -n "$kname" ] && [ -n "$devnum" ] || { echo "RESULT: ABORT stage=precondition no device for $A's mount (dev='$dev' kname='$kname' devnum='$devnum') evidence=$OUT"; exit 2; }
read -r uev0 ref0 <<<"$(on "$A" 20 "cat $P/fenced_rejoin_uevent $P/mount_refuse_shutdown_sb 2>/dev/null | tr '\n' ' '")"
[ -n "${ref0:-}" ] || { echo "RESULT: ABORT stage=precondition $A's module has no mount_refuse_shutdown_sb evidence=$OUT"; exit 2; }
on "$A" 20 "echo 0 > $P/fenced_rejoin_uevent && echo 0 > $P/mount_refuse_shutdown_sb && printf 'MXFS_REJOIN_UNMOUNT_ALL=$ARM\nMXFS_REJOIN_MAX=100\nMXFS_REJOIN_MOUNT_TRIES=3\nMXFS_REJOIN_HOLD_WAIT_S=60\n' > $CONF" > /dev/null
kn=$(on "$A" 20 "cat $P/fenced_rejoin_uevent $P/mount_refuse_shutdown_sb | tr '\n' ' '; grep -c . $CONF")
[ "$kn" = "0 0 4" ] || { echo "RESULT: ABORT stage=knobs A read back '$kn' evidence=$OUT"; exit 2; }
VA=$(on "$A" 20 "cat /sys/module/mxfs/srcversion")
echo "RJH_DEV A=$A B=$B srcversion=$VA holder=$HOLDER arm=$ARM release_s=$RELEASE_S dev=$dev kname=$kname devnum=$devnum knobs_before=[uevent=$uev0 refuse=$ref0]" | tee "$OUT/dev.txt"
for h in "$A" "$B"; do on "$h" 20 "echo '$MARK' > /dev/kmsg" > /dev/null; done

nspid=""
release_holder() {
    if [ "$HOLDER" = bind ]; then
        on "$A" 40 "timeout 25 umount $HOLD 2>/dev/null; rmdir $HOLD 2>/dev/null; true" > /dev/null
    elif [ -n "$nspid" ]; then
        on "$A" 20 "kill $nspid 2>/dev/null; true" > /dev/null
    fi
}
restore() {
    on "$A" 20 "echo ${uev0:-1} > $P/fenced_rejoin_uevent; echo ${ref0:-0} > $P/mount_refuse_shutdown_sb; rm -f $CONF" > /dev/null
}
abort() { release_holder; restore; echo "RESULT: ABORT stage=$1 $2 evidence=$OUT"; exit 2; }

# 2. a working mount and its second holder
[ "$(writes $MNT)" = ok ] || abort write0 "$A's mount did not take a write before the shutdown"
if [ "$HOLDER" = bind ]; then
    hb=$(on "$A" 30 "mkdir -p $MNT/rjh$T $HOLD && sync -f $MNT && mount --bind $MNT/rjh$T $HOLD && echo BOUND")
    [ "$hb" = BOUND ] || abort holder "the bind mount on $A failed: $hb"
else
    nspid=$(on "$A" 20 "setsid nohup unshare -m --propagation private sleep 600 > /dev/null 2>&1 < /dev/null & echo \$!")
    [ -n "$nspid" ] || abort holder "could not start the namespace holder on $A"
    nsm=""
    for i in 1 2 3 4 5; do
        nsm=$(on "$A" 20 "awk '\$5 == \"$MNT\"' /proc/$nspid/mountinfo 2>/dev/null | grep -c ' - mxfs '")
        [ "$nsm" = 1 ] && break
        sleep 1
    done
    [ "$nsm" = 1 ] || abort holder "the namespace holder (pid $nspid) does not list $MNT ($nsm)"
fi
nh=$(nmounts)

# 3. shut /mnt/shared down
"$REPO/tests/mxfs_shutdown.sh" "$A" "$MNT" 2 > "$OUT/shutdown.txt" 2>&1
sleep 1
[ "$(writes $MNT)" = fail ] || abort shutdown "$A's mount still took a write after the shutdown ($(tail -2 "$OUT/shutdown.txt" | tr '\n' ' '))"

# 4. the program
if [ "$HOLDER" = ns ]; then
    ( sleep "$RELEASE_S"; on "$A" 20 "kill $nspid 2>/dev/null; echo released" > "$OUT/release.txt" ) &
    relpid=$!
fi
t0=$SECONDS
on "$A" 160 "MXFS_REJOIN_CONF=$CONF timeout 150 $PROG $kname 2>&1; echo PRC=\$?" > "$OUT/program.txt"
prog_s=$((SECONDS - t0))
[ "$HOLDER" = ns ] && wait "$relpid"
prc=$(grep -ao '^PRC=[0-9]*' "$OUT/program.txt" | tail -1 | cut -d= -f2)
incarn=$(grep -ac 'a new incarnation' "$OUT/program.txt")
named=$(grep -ac 'other namespaces\|held by:' "$OUT/program.txt")
gaveup=$(grep -ac 'gave up' "$OUT/program.txt")

# 5. what it left
n1=$(nmounts)
w1=$(writes $MNT)
wb=na
[ "$HOLDER" = bind ] && wb=$(writes $HOLD)
on "$A" 40 "dmesg | sed -n \"/$MARK/,\\\$p\"" > "$OUT/dmesg_after_program_$A.txt"
reuse=$(grep -a 'P-MOUNT-REUSE' "$OUT/dmesg_after_program_$A.txt" | grep -ao 'shutdown=[01] refused=[01]' | sort | uniq -c | tr -s ' ' | tr '\n' ',' | sed 's/,$//')
dead_reuse=$(grep -a 'P-MOUNT-REUSE' "$OUT/dmesg_after_program_$A.txt" | grep -ac 'shutdown=1')

# 6. cleanup
release_holder
k=0
if [ "$w1" != ok ]; then
    while [ "$k" -lt 4 ] && [ "$(nmounts)" != 0 ]; do
        on "$A" 40 "timeout 25 umount -R $HOLD 2>/dev/null; timeout 25 umount $MNT" > /dev/null
        k=$((k + 1))
    done
fi
restore
rejoin=skipped
if [ "$w1" != ok ]; then
    rejoin=FAIL
    for i in 1 2 3 4 5 6; do
        MXFS_DEV=$dev MXFS_NODE_LIST="$A,$B" "$REPO/tests/remount_node.sh" "rjh$T" "$A" > "$OUT/rejoin_$i.txt" 2>&1
        grep -q '^RESULT: PASS' "$OUT/rejoin_$i.txt" && { rejoin="PASS(try $i)"; break; }
        sleep 5
    done
elif [ "$HOLDER" = bind ]; then
    on "$A" 40 "timeout 25 umount $HOLD 2>/dev/null; rmdir $HOLD 2>/dev/null; true" > /dev/null
fi
on "$A" 20 "rmdir $MNT/rjh$T 2>/dev/null; true" > /dev/null
for h in "$A" "$B"; do
    on "$h" 40 "dmesg | sed -n \"/$MARK/,\\\$p\"" > "$OUT/dmesg_$h.txt"
done
faults=$(cat "$OUT/dmesg_$A.txt" "$OUT/dmesg_$B.txt" | grep -acE 'BUG:|Oops|hung_task|blocked for more than|Corruption of in-memory|stack guard page')

line="program=[rc=${prc:-none} s=$prog_s new_incarnation_lines=$incarn named_other_ns=$named gave_up=$gaveup] mounts=[with_holder=$nh after_program=$n1] write_after=$w1 write_bind=$wb reuse=[${reuse:-none}] rejoin=$rejoin fault_lines=$faults"
echo "RJH_LAP holder=$HOLDER arm=$ARM $line" | tee "$OUT/lap.txt"
if [ "${prc:-}" = 0 ] && [ "$w1" = ok ] && { [ "$HOLDER" != bind ] || [ "$wb" = ok ]; } && [ "$dead_reuse" = 0 ]; then
    verdict=REJOINED; rc=0
elif [ "$incarn" -ge 1 ] && [ "$w1" = fail ]; then
    verdict=FALSE-REJOIN; rc=1
elif [ "${prc:-}" = 1 ] && [ "$named" -ge 1 ] && [ "$n1" = 0 ]; then
    verdict=HELD; rc=4
else
    verdict=OTHER; rc=3
fi
echo "RESULT: $verdict srcversion=$VA holder=$HOLDER arm=$ARM $line evidence=$OUT"
exit "$rc"
