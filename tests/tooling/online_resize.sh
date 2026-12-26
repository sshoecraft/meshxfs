#!/bin/bash
# online_resize -- grow an MXFS after its device expands (resize_mxfs), on a self-contained SCRATCH device that does
# NOT touch the shared LUN.  Verifies the FS grows and prior data is preserved.
#
# THE SCRATCH DEVICE.  The module mounts a cluster volume only on a device it can fence a dead node off: SCSI-3
# persistent reservations (or DRBD dual-primary).  A bare loop device has none, and the module refuses it by design
# ('the device has no SCSI persistent reservations ... refusing a clustered mount'; 2026-11-09, 1/disk/caw/direct4k,
# D-ONLINE-RESIZE-ROW-MOUNTS-A-LOOP-SCRATCH-AS-A-CLUSTER-WITH-NO-SCSI-PR).  Asserting a single-node mode to get past
# that is a weaker mode than the row grades, so the row never does it.  Instead the scratch is a guest-local LIO target
# (director's ruling 2026-11-09 22:40Z): a loop device backed by a node-local file, exported as a target-core iblock
# device over the tcm_loop fabric.  Target core implements SPC-3 PR and COMPARE AND WRITE for it, and it shows up as an
# ordinary SCSI disk the row mounts with the module the run's prep loaded (its modargs untouched).  It touches nothing
# in the lab host's SCST.  To grow it: grow the file, losetup -c (the loop device takes the new size), rescan the SCSI
# disk (READ CAPACITY: iblock reports bdev_nr_bytes of the loop device live, drivers/target/target_core_iblock.c
# iblock_get_blocks), then resize_mxfs on the unmounted device and mount it again.  The loop device takes the logical
# block size of the run's own LUN (MXFS_DEV), so a 4K-native configuration grows a 4K scratch.
#
# If the module refuses the tcm_loop disk, the row FAILs with the module's own refusal from the kernel log.
SUITE_TEST_NAME=online_resize
NODES="${MXFS_NODES:-1}"
MODULE="${MXFS_MODULE:-/src/mxfs/mxfs.ko}"
MKFS="${MKFS_MXFS:-/src/mxfs/tools/mkfs_mxfs}"
RESIZE="${RESIZE_MXFS:-/src/mxfs/tools/resize_mxfs}"
IMG="/var/tmp/mxfs_resize.$$.img"; MP="/tmp/mxfs_resize.$$.mnt"; LOOP=""
SMALL=$((2*1024*1024*1024)); BIG=$((4*1024*1024*1024))
# native-XFS baseline (run.sh DLM=xfs, N=1 only): mkfs.xfs + xfs_growfs instead
# of mkfs_mxfs/resize_mxfs. xfs_growfs is an ONLINE grow (runs against the
# MOUNTPOINT, filesystem must be mounted) unlike resize_mxfs (runs against the
# device, offline) -- the two branches below are ordered differently to match
# each tool's actual contract, not just a command substitution.
FSTYPE="${MXFS_EXPECT_FSTYPE:-mxfs}"
emit(){ echo "RESULT: $1 | test=$SUITE_TEST_NAME | nodes=$NODES | measured=$2 | reason=${3:-}"; }

CFG=/sys/kernel/config/target
TAG="mxfsrs$$"
HBA="$CFG/core/iblock_$((40000 + $$ % 20000))"
DEVDIR="$HBA/$TAG"
WWN="naa.5001405$(printf '%09x' $(( ($$ * 2654435761) % 68719476736 )))"
IWWN="naa.5001405$(printf '%09x' $(( ($$ * 40503 + 12345) % 68719476736 )))"
TPG="$CFG/loopback/$WWN/tpgt_1"
SD=""
MARK="MXFS-RESIZE-SCRATCH-$$"

lio_down() {
    [ -L "$TPG/lun/lun_0/$TAG" ] && rm -f "$TPG/lun/lun_0/$TAG"
    [ -d "$TPG/lun/lun_0" ] && rmdir "$TPG/lun/lun_0" 2>/dev/null
    [ -d "$TPG" ] && rmdir "$TPG" 2>/dev/null
    [ -d "$CFG/loopback/$WWN" ] && rmdir "$CFG/loopback/$WWN" 2>/dev/null
    [ -d "$DEVDIR" ] && rmdir "$DEVDIR" 2>/dev/null
    [ -d "$HBA" ] && rmdir "$HBA" 2>/dev/null
}
cleanup(){
    mountpoint -q "$MP" 2>/dev/null && umount "$MP"
    lio_down
    [ -n "$LOOP" ] && losetup -d "$LOOP" 2>/dev/null
    rm -f "$IMG"; rmdir "$MP" 2>/dev/null
}
trap cleanup EXIT
mkdir -p "$MP"

# the module's own words when it refuses the scratch (kernel lines since this row's mark)
refusal() { dmesg | sed -n "/$MARK/,\$p" | grep -a -i -E 'mxfs.*(refus|fail|cannot|abort)' | head -3 | tr '\n' ' '; }

if [ "$FSTYPE" = xfs ]; then
    truncate -s "$SMALL" "$IMG"
    LOOP=$(losetup --find --show "$IMG") || { emit FAIL setup losetup; exit 1; }
    mkfs.xfs -f "$LOOP" >/dev/null 2>&1 || { emit FAIL mkfs "mkfs.xfs on scratch loop failed"; exit 1; }
    mount "$LOOP" "$MP" || { emit FAIL mount "mount scratch failed"; exit 1; }
    pre_kb=$(df -P "$MP" | awk 'NR==2{print $2}')
    head -c $((64*1024*1024)) /dev/urandom > "$MP/data"
    sum=$(md5sum < "$MP/data" | awk '{print $1}')

    truncate -s "$BIG" "$IMG"
    losetup -c "$LOOP"
    xfs_growfs "$MP" >/dev/null 2>&1 || { emit FAIL resize "xfs_growfs failed"; exit 1; }

    post_kb=$(df -P "$MP" | awk 'NR==2{print $2}')
    sum2=$(md5sum < "$MP/data" | awk '{print $1}')
    umount "$MP"
else
[ -x "$RESIZE" ] || { emit FAIL setup "resize_mxfs missing"; exit 1; }
modprobe libcrc32c 2>/dev/null || true; lsmod | grep -q '^mxfs' || insmod "$MODULE" dyndbg=+p force_transport=1 2>/dev/null
echo "$MARK" > /dev/kmsg 2>/dev/null

# the scratch's logical block size: the run's own LUN's (4096 on a 4K-native configuration), else 512
LBS=512
if [ -n "${MXFS_DEV:-}" ] && [ -b "$MXFS_DEV" ]; then
    b=$(basename "$(readlink -f "$MXFS_DEV")")
    [ -r "/sys/block/$b/queue/logical_block_size" ] && LBS=$(cat "/sys/block/$b/queue/logical_block_size")
fi

truncate -s "$SMALL" "$IMG"
LOOP=$(losetup --find --show -b "$LBS" "$IMG") || { emit FAIL setup "losetup -b $LBS failed"; exit 1; }

# the guest-local LIO target: iblock on the loop device, exported over tcm_loop
modprobe target_core_mod 2>/dev/null; modprobe target_core_iblock 2>/dev/null; modprobe tcm_loop 2>/dev/null
mountpoint -q /sys/kernel/config || mount -t configfs configfs /sys/kernel/config 2>/dev/null
[ -d "$CFG/core" ] || { emit FAIL setup "no LIO target core in configfs (target_core_mod not loaded)"; exit 1; }
[ -d "$CFG/loopback" ] || mkdir -p "$CFG/loopback" 2>/dev/null
[ -d "$CFG/loopback" ] || { emit FAIL setup "no tcm_loop fabric in configfs (tcm_loop not loaded)"; exit 1; }
before=$(ls /sys/block | grep -E '^sd' | sort)
mkdir -p "$DEVDIR" || { emit FAIL setup "cannot create the iblock device $DEVDIR"; exit 1; }
echo "udev_path=$LOOP" > "$DEVDIR/control" || { emit FAIL setup "iblock udev_path=$LOOP refused"; exit 1; }
echo "$TAG" > "$DEVDIR/wwn/vpd_unit_serial" 2>/dev/null
echo 1 > "$DEVDIR/enable" || { emit FAIL setup "iblock device enable failed"; exit 1; }
mkdir -p "$TPG/lun/lun_0" || { emit FAIL setup "cannot create the tcm_loop target $WWN"; exit 1; }
echo "$IWWN" > "$TPG/nexus" || { emit FAIL setup "tcm_loop nexus $IWWN refused"; exit 1; }
ln -s "$DEVDIR" "$TPG/lun/lun_0/$TAG" || { emit FAIL setup "cannot map the iblock device to lun_0"; exit 1; }
for t in $(seq 20); do
    SD=$(comm -13 <(echo "$before") <(ls /sys/block | grep -E '^sd' | sort) | head -1)
    [ -n "$SD" ] && [ -b "/dev/$SD" ] && break
    SD=""; sleep 0.5
done
[ -n "$SD" ] || { emit FAIL setup "the tcm_loop disk did not appear within 10 s"; exit 1; }
DEV=/dev/$SD

"$MKFS" -f "$DEV" >/dev/null 2>&1 || { emit FAIL mkfs "mkfs on the tcm_loop scratch ($DEV, ${LBS}-byte blocks) failed"; exit 1; }
mount -t mxfs "$DEV" "$MP" || { emit FAIL mount "the module refused the tcm_loop scratch $DEV: $(refusal)"; exit 1; }
pre_kb=$(df -P "$MP" | awk 'NR==2{print $2}')
head -c $((64*1024*1024)) /dev/urandom > "$MP/data"
sum=$(md5sum < "$MP/data" | awk '{print $1}')
umount "$MP" || { emit FAIL umount "unmount of the scratch before the resize failed"; exit 1; }

truncate -s "$BIG" "$IMG"
losetup -c "$LOOP" || { emit FAIL grow "losetup -c $LOOP failed"; exit 1; }
echo 1 > "/sys/block/$SD/device/rescan" 2>/dev/null
grown=$(( $(cat "/sys/block/$SD/size") * 512 ))
[ "$grown" -ge "$BIG" ] || { emit FAIL grow "the scratch disk did not take the new size after rescan (${grown} bytes < $BIG)"; exit 1; }
"$RESIZE" "$DEV" >/dev/null 2>&1 || { emit FAIL resize "resize_mxfs failed"; exit 1; }

mount -t mxfs "$DEV" "$MP" || { emit FAIL remount "remount after resize failed: $(refusal)"; exit 1; }
post_kb=$(df -P "$MP" | awk 'NR==2{print $2}')
sum2=$(md5sum < "$MP/data" | awk '{print $1}')
umount "$MP"
fi
# grow must recover >= 90% of the ADDED space (port of tests/criteria threshold),
# not merely "got bigger".
added_mb=$(( (BIG - SMALL) / 1048576 ))
delta_mb=$(( (post_kb - pre_kb) / 1024 ))
need_mb=$(( added_mb * 90 / 100 ))
intact=$([ "$sum" = "$sum2" ] && echo yes || echo no)
measured="pre=$((pre_kb/1024))MB post=$((post_kb/1024))MB delta=${delta_mb}MB/+${added_mb}MB data_intact=$intact${SD:+ scratch=tcm_loop:$SD lbs=$LBS}"
{ [ "$delta_mb" -ge "$need_mb" ] && [ "$intact" = yes ]; } \
    && emit PASS "$measured" \
    || emit FAIL "$measured" "grow recovered <90% of added space ($delta_mb<$need_mb) or data lost"
