#!/bin/bash
# shutdown_sb_remount_lap.sh -- one lap of D-A-WITHDRAWN-MOUNT-LEAVES-ITS-DEVICE-HELD-AFTER-THE-UNMOUNT-
# REPORTS-SUCCESS (H-WH1), on a prepared rig of two or more nodes (both named nodes mounted at
# /mnt/shared: `./run.sh <config> --group <g> prep_cluster` first).
#
# H-WH1: a mount of a device whose superblock is already set up on the node is handed that
# superblock (get_tree_bdev), so a mount issued while a SHUT-DOWN instance of the device is still
# mounted returns 0 on the dead filesystem and stacks a second mount on it; one umount then reports
# success and the other keeps the device claimed.  The switch mount_refuse_shutdown_sb (MOUNT_REFUSE,
# set on A for the lap) is the fix: 1 refuses such a mount (EBUSY), 0 hands the superblock over.
#
# The lap, on A only (B stays mounted and is only watched):
#   1. fenced_rejoin_uevent=0 and mount_refuse_shutdown_sb=MOUNT_REFUSE on A, read back (no rejoin
#      service may act on A's mount during the lap);
#   2. A writes a file (the mount works), then tests/mxfs_shutdown.sh shuts A's /mnt/shared down
#      (XFS_IOC_GOINGDOWN, flags 2: a local shutdown, no fence); a write must then fail;
#   3. A runs `mount -t mxfs <dev> /mnt/shared` again: its rc and message, then the number of mxfs
#      mounts of the device on A (/proc/self/mountinfo by major:minor) and whether a write works;
#   4. one `umount /mnt/shared`: its rc, the mounts left, and whether the device is still claimed (an
#      O_EXCL open of it fails EBUSY while a superblock holds it);
#   5. cleanup: unmount until A has no mount of the device, the claim test again (must be free), and
#      A mounted again as a new incarnation (tests/remount_node.sh, up to 6 tries 5 s apart while the
#      peer finishes the old instance's recovery); the two knobs restored to what step 1 read.
#
#   RESULT: STACKED   MOUNT_REFUSE=0, the second mount returned 0, A then had 2 mounts of the
#                     device, A's kernel log has P-MOUNT-REUSE ... shutdown=1 refused=0 (the mount
#                     was handed the shut-down superblock), and after one umount 1 mount was left
#                     and the device was claimed: H-WH1
#   RESULT: REFUSED   MOUNT_REFUSE=1, the second mount failed, A kept 1 mount, A's kernel log has
#                     P-MOUNT-REUSE ... refused=1, and after one umount A had none and the device was
#                     free: the fix
#   RESULT: OTHER     anything else (the line says which step differed); with MOUNT_REFUSE=0 a second
#                     mount that fails, or one umount that frees the device, falsifies H-WH1
#   RESULT: ABORT ... a precondition or a step's command failed (not mounted, the knobs did not read
#                     back, the shutdown did not take, a node stopped answering)
# The line also carries rejoin= (PASS when A was mounted again as a new incarnation at the end) and
# fault_lines= (BUG, Oops, hung task, corruption lines in either node's kernel log since the mark).
#
# Usage: MOUNT_REFUSE=0|1 tests/shutdown_sb_remount_lap.sh <node-A> <node-B>
# Bound, derived: about 20 ssh calls at ~1 s, the shutdown (~1 s), the second mount (immediate:
# no fill_super runs), two umounts of a shut-down mount (each capped at 25 s; ~1-5 s), the claim
# tests, and the rejoin (85 s per tests/remount_node.sh try; the peer's recovery of the old instance
# took 8-11 s in GitHub #4's rejoin laps): ~60 s typical; a queue line bounds it at 240 s.
# Evidence: /mxfs/evidence/shutdown_sb_remount/<UTC stamp>_<A>/
# Exit: 0 REFUSED, 1 STACKED, 3 OTHER, 2 ABORT.
set -u
REPO=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
SSH="$REPO/tools/mxfs_sshpass.sh"
A=${1:?node A}
B=${2:?node B}
REFUSE=${MOUNT_REFUSE:?MOUNT_REFUSE=0 or 1}
MNT=/mnt/shared
P=/sys/module/mxfs/parameters
T=$(printf '%04x' $((RANDOM & 0xffff)))
MARK="SSBLAP-MARK-$(date -u +%Y%m%dT%H%M%SZ)-$T"
OUT="/mxfs/evidence/shutdown_sb_remount/$(date -u +%Y%m%dT%H%M%SZ)_$A"
mkdir -p "$OUT" || { echo "RESULT: ABORT no evidence directory"; exit 2; }

on() {  # <host> <timeout> <cmd>
    timeout "$2" "$SSH" "$1" "$3" </dev/null 2>/dev/null | grep -avE '^Warning:|^Unauthorized|^If you'
    return "${PIPESTATUS[0]}"
}
nmounts() {  # mxfs mounts of the device (major:minor $devnum) on A
    on "$A" 20 "awk -v d=$devnum '\$3 == d { for (i = 7; i <= NF; i++) if (\$i == \"-\") break; if (\$(i + 1) == \"mxfs\") n++ } END { print n + 0 }' /proc/self/mountinfo"
}
claimed() {  # busy when an O_EXCL open of the device fails EBUSY, free when it opens
    on "$A" 20 "python3 -I -c 'import os,errno,sys
try:
    fd = os.open(sys.argv[1], os.O_RDONLY | os.O_EXCL); os.close(fd); print(\"free\")
except OSError as e:
    print(\"busy\" if e.errno == errno.EBUSY else \"error:%s\" % errno.errorcode.get(e.errno, e.errno))' $dev"
}
writes() {  # ok when a small file can be written and synced through the mount point
    on "$A" 20 "f=$MNT/ssb$T.\$\$; if echo x > \$f 2>/dev/null && sync -f $MNT 2>/dev/null; then rm -f \$f; echo ok; else echo fail; fi"
}

# 1. the precondition and the knobs
[ "$(on "$A" 20 "grep -c ' $MNT mxfs ' /proc/mounts")" = 1 ] || { echo "RESULT: ABORT $A does not have exactly one mxfs mount on $MNT evidence=$OUT"; exit 2; }
[ "$(on "$B" 20 "grep -c ' $MNT mxfs ' /proc/mounts")" = 1 ] || { echo "RESULT: ABORT $B does not have exactly one mxfs mount on $MNT evidence=$OUT"; exit 2; }
dev=$(on "$A" 20 "awk '\$2 == \"$MNT\" && \$3 == \"mxfs\" {print \$1; exit}' /proc/mounts")
devnum=$(on "$A" 20 "d=\$(readlink -f $dev); cat /sys/class/block/\$(basename \$d)/dev 2>/dev/null")
[ -n "$dev" ] && [ -n "$devnum" ] || { echo "RESULT: ABORT no device for $A's mount (dev='$dev' devnum='$devnum') evidence=$OUT"; exit 2; }
before=$(on "$A" 20 "cat $P/fenced_rejoin_uevent $P/mount_refuse_shutdown_sb 2>/dev/null | tr '\n' ' '")
read -r uev0 ref0 <<<"$before"
[ -n "${ref0:-}" ] || { echo "RESULT: ABORT $A's module has no mount_refuse_shutdown_sb (srcversion $(on "$A" 20 "cat /sys/module/mxfs/srcversion")) evidence=$OUT"; exit 2; }
on "$A" 20 "echo 0 > $P/fenced_rejoin_uevent && echo $REFUSE > $P/mount_refuse_shutdown_sb" > /dev/null
kn=$(on "$A" 20 "cat $P/fenced_rejoin_uevent $P/mount_refuse_shutdown_sb | tr '\n' ' '")
[ "$kn" = "0 $REFUSE " ] || { echo "RESULT: ABORT the knobs on $A read back '$kn' evidence=$OUT"; exit 2; }
VA=$(on "$A" 20 "cat /sys/module/mxfs/srcversion")
echo "SSB_DEV A=$A B=$B srcversion=$VA refuse=$REFUSE dev=$dev devnum=$devnum knobs_before=[uevent=$uev0 refuse=$ref0]" | tee "$OUT/dev.txt"
for h in "$A" "$B"; do on "$h" 20 "echo '$MARK' > /dev/kmsg" > /dev/null; done

restore() {
    on "$A" 20 "echo ${uev0:-1} > $P/fenced_rejoin_uevent; echo ${ref0:-0} > $P/mount_refuse_shutdown_sb" > /dev/null
}

# 2. a working mount, then shut it down
w0=$(writes)
[ "$w0" = ok ] || { restore; echo "RESULT: ABORT $A's mount did not take a write before the shutdown ($w0) evidence=$OUT"; exit 2; }
"$REPO/tests/mxfs_shutdown.sh" "$A" "$MNT" 2 > "$OUT/shutdown.txt" 2>&1
sleep 1
w1=$(writes)
[ "$w1" = fail ] || { restore; echo "RESULT: ABORT $A's mount still took a write after the shutdown ($(tail -2 "$OUT/shutdown.txt" | tr '\n' ' ')) evidence=$OUT"; exit 2; }
n0=$(nmounts)

# 3. the second mount
m=$(on "$A" 40 "mount -t mxfs $dev $MNT 2>&1; echo MRC=\$?")
echo "$m" > "$OUT/mount2.txt"
mrc=$(grep -ao '^MRC=[0-9]*' <<<"$m" | cut -d= -f2)
n1=$(nmounts)
w2=$(writes)

# 4. one umount
u=$(on "$A" 40 "timeout 25 umount $MNT 2>&1; echo URC=\$?")
echo "$u" > "$OUT/umount1.txt"
urc=$(grep -ao '^URC=[0-9]*' <<<"$u" | cut -d= -f2)
n2=$(nmounts)
c2=$(claimed)

# 5. cleanup: every mount of the device off A, the claim, A back in, the knobs as they were
k=0
while [ "$k" -lt 4 ] && [ "$(nmounts)" != 0 ]; do
    on "$A" 40 "timeout 25 umount $MNT" > /dev/null
    k=$((k + 1))
done
n3=$(nmounts)
c3=$(claimed)
restore
rejoin=FAIL
for i in 1 2 3 4 5 6; do
    MXFS_DEV=$dev MXFS_NODE_LIST="$A,$B" "$REPO/tests/remount_node.sh" "ssb$T" "$A" > "$OUT/rejoin_$i.txt" 2>&1
    grep -q '^RESULT: PASS' "$OUT/rejoin_$i.txt" && { rejoin="PASS(try $i)"; break; }
    sleep 5
done
for h in "$A" "$B"; do
    on "$h" 40 "dmesg | sed -n \"/$MARK/,\\\$p\"" > "$OUT/dmesg_$h.txt"
done
reuse=$(grep -a 'P-MOUNT-REUSE' "$OUT/dmesg_$A.txt" | head -1 | grep -ao 'shutdown=[01] refused=[01]' | tr ' ' ',')
faults=$(cat "$OUT/dmesg_$A.txt" "$OUT/dmesg_$B.txt" | grep -acE 'BUG:|Oops|hung_task|blocked for more than|Corruption of in-memory|stack guard page')

line="mount2_rc=${mrc:-none} mounts=[before=$n0 after_mount2=$n1 after_umount1=$n2 after_cleanup=$n3] write_after_mount2=$w2 umount1_rc=${urc:-none} claim=[after_umount1=$c2 after_cleanup=$c3] reuse=[${reuse:-none}] rejoin=$rejoin fault_lines=$faults"
echo "SSB_LAP refuse=$REFUSE $line" | tee "$OUT/lap.txt"
if [ "$REFUSE" = 0 ] && [ "$mrc" = 0 ] && [ "$n1" = 2 ] && [ "$reuse" = "shutdown=1,refused=0" ] \
     && [ "$n2" = 1 ] && [ "$c2" = busy ]; then
    verdict=STACKED; rc=1
elif [ "$REFUSE" = 1 ] && [ -n "$mrc" ] && [ "$mrc" != 0 ] && [ "$n1" = 1 ] && [ "$reuse" = "shutdown=1,refused=1" ] \
     && [ "$n2" = 0 ] && [ "$c2" = free ]; then
    verdict=REFUSED; rc=0
else
    verdict=OTHER; rc=3
fi
echo "RESULT: $verdict srcversion=$VA refuse=$REFUSE $line evidence=$OUT"
exit "$rc"
