#!/bin/bash
# second_holder_lap.sh -- one lap of D-A-WITHDRAWN-MOUNT-LEAVES-ITS-DEVICE-HELD-AFTER-THE-UNMOUNT-REPORTS-SUCCESS
# (H-WH2) and D-REJOIN-MOUNTS-AGAIN-WHILE-ANOTHER-MOUNT-HOLDS-THE-SHUT-DOWN-SUPERBLOCK, on a prepared rig of two
# or more nodes (both named nodes mounted at /mnt/shared: `./run.sh <config> --group <g> prep_cluster` first).
#
# H-WH2: an unmount that reports success leaves the device claimed when a SECOND holder of the superblock
# outlives the unmounted mount -- a bind mount of one of its directories, or a mount in another mount
# namespace (a Proxmox container's mount point), which the host's /proc/self/mountinfo does not list.
# The superblock keeps get_tree_bdev's exclusive claim until its last mount goes.  And a mount of the
# device at the mount point just vacated is handed that superblock, shut down or not (lapq_ssb1's
# P-MOUNT-REUSE shutdown=1): the shape of tools/mxfs_rejoin.sh's per-mount-point remount, logged there
# as 'a new incarnation' while the node stays cut off.  mount_refuse_shutdown_sb (MOUNT_REFUSE) refuses
# such a mount with EBUSY.
#
# The lap, on A only (B stays mounted and is only watched):
#   1. fenced_rejoin_uevent=0 and mount_refuse_shutdown_sb=MOUNT_REFUSE on A, read back;
#   2. A writes a file, then makes the second holder (HOLDER): bind, `mount --bind` of a directory of
#      /mnt/shared at /mnt/shd<tag>; ns, an `unshare -m --propagation private sleep` started now, whose
#      namespace copies every mount of the moment, /mnt/shared's among them;
#   3. tests/mxfs_shutdown.sh shuts /mnt/shared down (XFS_IOC_GOINGDOWN, a local shutdown, no fence); a
#      write must then fail;
#   4. `umount /mnt/shared`: its rc, the device's mxfs mounts A's mountinfo still lists, and the claim
#      (an O_EXCL open of the device fails EBUSY while a superblock holds it);
#   5. `mount -t mxfs <dev> /mnt/shared` again: its rc, the mounts listed, whether a write works, and
#      A's P-MOUNT-REUSE line (shutdown=, refused=);
#   6. cleanup: the holder released (bind unmounted, or the namespace's process killed), every mount of
#      the device off A, the claim again (must be free), A mounted again as a new incarnation
#      (tests/remount_node.sh, up to 6 tries 5 s apart), the knobs restored.
#
#   RESULT: HELD-REUSED   MOUNT_REFUSE=0: the umount returned 0, the claim stayed busy (H-WH2), the
#                         remount returned 0 on the shut-down superblock (P-MOUNT-REUSE shutdown=1
#                         refused=0) and a write through it failed (the rejoin record's defect)
#   RESULT: HELD-REFUSED  MOUNT_REFUSE=1: the umount returned 0, the claim stayed busy, and the remount
#                         was refused (rc not 0, P-MOUNT-REUSE refused=1)
#   RESULT: FREE          the umount returned 0 and the claim was FREE while the holder lived: H-WH2
#                         falsified
#   RESULT: OTHER         anything else (the line says which step differed)
#   RESULT: ABORT ...     a precondition or a step's command failed
# The line also carries claim_after_release= (must be free), rejoin= and fault_lines= (BUG, Oops, hung
# task, corruption lines in either node's kernel log since the mark).
#
# Usage: HOLDER=bind|ns MOUNT_REFUSE=0|1 tests/second_holder_lap.sh <node-A> <node-B>
# Bound, derived: about 25 ssh calls at ~1 s, the shutdown (~1 s), the remount (immediate when handed
# the existing superblock), up to six umounts of a shut-down mount (each capped at 25 s; ~1-5 s), the
# claim tests, and the rejoin (85 s per tests/remount_node.sh try; 8-11 s for the peer's recovery):
# ~60 s typical, like tests/shutdown_sb_remount_lap.sh's; a queue line bounds it at 240 s.
# Evidence: /mxfs/evidence/second_holder/<UTC stamp>_<A>/
# Exit: 0 HELD-REFUSED, 1 HELD-REUSED, 4 FREE, 3 OTHER, 2 ABORT.
set -u
REPO=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
SSH="$REPO/tools/mxfs_sshpass.sh"
A=${1:?node A}
B=${2:?node B}
HOLDER=${HOLDER:?HOLDER=bind or ns}
REFUSE=${MOUNT_REFUSE:?MOUNT_REFUSE=0 or 1}
case "$HOLDER" in bind|ns) ;; *) echo "RESULT: ABORT HOLDER must be bind or ns"; exit 2 ;; esac
MNT=/mnt/shared
P=/sys/module/mxfs/parameters
T=$(printf '%04x' $((RANDOM & 0xffff)))
HOLD=/mnt/shd$T
MARK="SHDLAP-MARK-$(date -u +%Y%m%dT%H%M%SZ)-$T"
OUT="/mxfs/evidence/second_holder/$(date -u +%Y%m%dT%H%M%SZ)_$A"
mkdir -p "$OUT" || { echo "RESULT: ABORT no evidence directory"; exit 2; }

on() {  # <host> <timeout> <cmd>
    timeout "$2" "$SSH" "$1" "$3" </dev/null 2>/dev/null | grep -avE '^Warning:|^Unauthorized|^If you'
    return "${PIPESTATUS[0]}"
}
nmounts() {  # mxfs mounts of the device (major:minor $devnum) A's own mountinfo lists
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
    on "$A" 20 "f=$MNT/shd$T.\$\$; if echo x > \$f 2>/dev/null && sync -f $MNT 2>/dev/null; then rm -f \$f; echo ok; else echo fail; fi"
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
echo "SHD_DEV A=$A B=$B srcversion=$VA holder=$HOLDER refuse=$REFUSE dev=$dev devnum=$devnum knobs_before=[uevent=$uev0 refuse=$ref0]" | tee "$OUT/dev.txt"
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
    on "$A" 20 "echo ${uev0:-1} > $P/fenced_rejoin_uevent; echo ${ref0:-0} > $P/mount_refuse_shutdown_sb" > /dev/null
}
abort() { release_holder; restore; echo "RESULT: ABORT $* evidence=$OUT"; exit 2; }

# 2. a working mount and its second holder
w0=$(writes)
[ "$w0" = ok ] || abort "$A's mount did not take a write before the shutdown ($w0)"
if [ "$HOLDER" = bind ]; then
    hb=$(on "$A" 30 "mkdir -p $MNT/shd$T $HOLD && mount --bind $MNT/shd$T $HOLD && echo BOUND")
    [ "$hb" = BOUND ] || abort "the bind mount on $A failed: $hb"
else
    nspid=$(on "$A" 20 "setsid nohup unshare -m --propagation private sleep 600 > /dev/null 2>&1 < /dev/null & echo \$!")
    [ -n "$nspid" ] || abort "could not start the namespace holder on $A"
    # its namespace must hold a copy of /mnt/shared's mount before the shutdown
    nsm=""
    for i in 1 2 3 4 5; do
        nsm=$(on "$A" 20 "awk '\$5 == \"$MNT\"' /proc/$nspid/mountinfo 2>/dev/null | grep -c ' - mxfs '")
        [ "$nsm" = 1 ] && break
        sleep 1
    done
    [ "$nsm" = 1 ] || abort "the namespace holder (pid $nspid) does not list $MNT ($nsm)"
fi
nh=$(nmounts)

# 3. shut /mnt/shared down
"$REPO/tests/mxfs_shutdown.sh" "$A" "$MNT" 2 > "$OUT/shutdown.txt" 2>&1
sleep 1
w1=$(writes)
[ "$w1" = fail ] || abort "$A's mount still took a write after the shutdown ($(tail -2 "$OUT/shutdown.txt" | tr '\n' ' '))"

# 4. the visible unmount and the claim
u=$(on "$A" 40 "timeout 25 umount $MNT 2>&1; echo URC=\$?")
echo "$u" > "$OUT/umount1.txt"
urc=$(grep -ao '^URC=[0-9]*' <<<"$u" | cut -d= -f2)
n1=$(nmounts)
c1=$(claimed)

# 5. the remount at the vacated mount point
m=$(on "$A" 40 "mount -t mxfs $dev $MNT 2>&1; echo MRC=\$?")
echo "$m" > "$OUT/mount2.txt"
mrc=$(grep -ao '^MRC=[0-9]*' <<<"$m" | cut -d= -f2)
n2=$(nmounts)
w2=$(writes)

# 6. cleanup
release_holder
k=0
while [ "$k" -lt 4 ] && [ "$(nmounts)" != 0 ]; do
    on "$A" 40 "timeout 25 umount $MNT" > /dev/null
    k=$((k + 1))
done
n3=$(nmounts)
sleep 1
c3=$(claimed)
restore
rejoin=FAIL
for i in 1 2 3 4 5 6; do
    MXFS_DEV=$dev MXFS_NODE_LIST="$A,$B" "$REPO/tests/remount_node.sh" "shd$T" "$A" > "$OUT/rejoin_$i.txt" 2>&1
    grep -q '^RESULT: PASS' "$OUT/rejoin_$i.txt" && { rejoin="PASS(try $i)"; break; }
    sleep 5
done
on "$A" 20 "rmdir $MNT/shd$T 2>/dev/null; true" > /dev/null
for h in "$A" "$B"; do
    on "$h" 40 "dmesg | sed -n \"/$MARK/,\\\$p\"" > "$OUT/dmesg_$h.txt"
done
reuse=$(grep -a 'P-MOUNT-REUSE' "$OUT/dmesg_$A.txt" | head -1 | grep -ao 'shutdown=[01] refused=[01]' | tr ' ' ',')
faults=$(cat "$OUT/dmesg_$A.txt" "$OUT/dmesg_$B.txt" | grep -acE 'BUG:|Oops|hung_task|blocked for more than|Corruption of in-memory|stack guard page')

line="umount_rc=${urc:-none} mounts=[with_holder=$nh after_umount=$n1 after_remount=$n2 after_cleanup=$n3] claim=[after_umount=$c1 after_release=$c3] remount_rc=${mrc:-none} write_after_remount=$w2 reuse=[${reuse:-none}] rejoin=$rejoin fault_lines=$faults"
echo "SHD_LAP holder=$HOLDER refuse=$REFUSE $line" | tee "$OUT/lap.txt"
if [ "$urc" = 0 ] && [ "$c1" = free ]; then
    verdict=FREE; rc=4
elif [ "$REFUSE" = 0 ] && [ "$urc" = 0 ] && [ "$c1" = busy ] && [ "$mrc" = 0 ] \
     && [ "$reuse" = "shutdown=1,refused=0" ] && [ "$w2" = fail ]; then
    verdict=HELD-REUSED; rc=1
elif [ "$REFUSE" = 1 ] && [ "$urc" = 0 ] && [ "$c1" = busy ] && [ -n "$mrc" ] && [ "$mrc" != 0 ] \
     && [ "$reuse" = "shutdown=1,refused=1" ]; then
    verdict=HELD-REFUSED; rc=0
else
    verdict=OTHER; rc=3
fi
echo "RESULT: $verdict srcversion=$VA holder=$HOLDER refuse=$REFUSE $line evidence=$OUT"
exit "$rc"
