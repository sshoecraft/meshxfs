#!/bin/bash
# scst_shared_image_write_loss.sh — does SCST's vdisk_fileio keep every write it acknowledges when
# the LUN's image shares its blocks with a cp --reflink copy?  No MXFS is involved: one VM, a raw
# LUN, stamped O_DIRECT writes (tests/scst_shared_image_io.py).
#
#   tests/scst_shared_image_write_loss.sh [seconds per arm, default 60]
#
# WHY.  On 2026-12-23 the benchmark LUN's image was such a file.  Reads failed with Hardware Error /
# Internal target failure, and a survivor replaying a dead node's journal found it ending about 2 MB
# before metadata that node had written (D-FOREIGN-REPLAY-ENDS-SHORT-AND-QUARANTINES-THE-VOLUME).
# HYPOTHESIS: the target also lost or misread journal blocks with no error.  Predicts lost > 0 on
# the shared arm and 0 on the plain arm.  FALSIFIED if the shared arm shows read or write errors
# (so the fault was reproduced) and lost = 0.  With no errors on the shared arm either, the lap
# did not reproduce the fault and says nothing.
#
# 2026-12-23 03:22Z: with 4 KiB writes only, 822 failed reads on the shared arm and nothing lost.
# HYPOTHESIS 2: the loss needs 512-byte journal records.  XFS sends an unaligned direct write into a
# shared block through the page cache; a later record in the same 4 KiB block goes to disk directly,
# and the flush of the cached page then puts the old bytes back over it.  Predicts JOURNAL lost > 0 on
# the shared arm, in blocks where two records meet, and 0 on the plain arm.  FALSIFIED by 0 on both.
#
# Arms, in order: plain (image written end to end, no copy), shared (the same image, copied with
# cp --reflink=always just before).  The image, its copy, the device and the target are this
# script's own and are removed at the end.  The host must be otherwise idle.
#
# budget per arm: write 2 GiB image ~8 s, target and login ~10 s, <seconds>, three reads of 2 GiB
# ~20 s, teardown ~10 s.
set -u
SECS=${1:-60}
cd "$(dirname "$0")/.." || exit 2
. tests/lib/vmpool.sh
OUT=/mxfs/evidence/scst_shared_image/$(date -u +%Y%m%dT%H%M%SZ)
IMG=/mxfs/cmpbench/shared_image_probe.img
TGT=iqn.2026-10.local.mxfs:shared-image-probe
PORTAL=192.168.121.1
export MXFS_SCST_PORTAL_IP=$PORTAL MXFS_SCST_IMG=$IMG MXFS_SCST_DEV=sharedprobe MXFS_SCST_TGT=$TGT
export MXFS_SCST_DEVPARAMS="filename=$IMG; blocksize=512; async=1; o_direct=1"
mkdir -p "$OUT"
say() { echo "$*" | tee -a "$OUT/lap.log"; }
[ -e .rig_halt ] && { say "ABORT the rig is halted"; exit 2; }
scripts/clyde_preflight.sh > "$OUT/preflight.log" 2>&1 || { say "ABORT host preflight failed"; exit 2; }
vmpool_take scst_shared_image 1 --role rig --wait 60 || { say "ABORT no free VM"; exit 2; }
VM=$VMPOOL_NODES
on() { timeout "$1" tools/mxfs_sshpass.sh "$VM" "$2" 2>&1 | grep -v 'Permanently added\|authorized\|^$'; }
cleanup() {
    on 30 "iscsiadm -m node -T $TGT -u; iscsiadm -m node -T $TGT -o delete" > /dev/null
    timeout 60 scripts/scst_setup.sh teardown > /dev/null 2>&1
    rm -f /mxfs/cmpbench/shared_image_probe.img /mxfs/cmpbench/shared_image_probe.img.copy
}
trap cleanup EXIT
timeout 180 tools/vm_pool.sh up "$VM" > "$OUT/up.log" 2>&1
timeout 60 tools/mxfs_sshpass.sh "$VM" SCP tests/scst_shared_image_io.py /root/ > /dev/null 2>&1 || { say "ABORT copy to $VM"; exit 2; }
say "vm=$VM seconds=$SECS image=$IMG"
for arm in plain shared; do
    dd if=/dev/zero of=$IMG bs=16M count=128 oflag=direct status=none || { say "ABORT write image"; exit 2; }
    [ $arm = shared ] && { cp --reflink=always $IMG $IMG.copy || { say "ABORT reflink"; exit 2; }; }
    timeout 60 scripts/scst_setup.sh setup > "$OUT/$arm.setup.log" 2>&1 || { say "ABORT target setup"; exit 2; }
    dev=$(on 60 "dmesg -C; iscsiadm -m node -o new -T $TGT -p $PORTAL:3260 > /dev/null; iscsiadm -m node -T $TGT -p $PORTAL:3260 --login > /dev/null; for i in \$(seq 20); do d=\$(readlink -f /dev/disk/by-path/*$TGT-lun-0); [ -b \"\$d\" ] && break; sleep 0.5; done; echo \$d" | tail -1)
    case $dev in /dev/sd*) ;; *) say "ABORT no LUN on $VM ($dev)"; exit 2 ;; esac
    on $((SECS + 120)) "python3 /root/scst_shared_image_io.py $dev $SECS; echo RC=\$?" > "$OUT/$arm.io.log"
    on 30 "dmesg" > "$OUT/$arm.dmesg"
    say "arm=$arm extents=$(filefrag $IMG | grep -oE '[0-9]+ extent') sense_errors=$(grep -c 'Internal target failure\|Write error' "$OUT/$arm.dmesg") $(grep -E '^JOURNAL |^RESULT|^RC=' "$OUT/$arm.io.log" | tr '\n' ' ')"
    on 30 "iscsiadm -m node -T $TGT -u; iscsiadm -m node -T $TGT -o delete" > /dev/null
    timeout 60 scripts/scst_setup.sh teardown > "$OUT/$arm.teardown.log" 2>&1
done
say "evidence=$OUT"
