#!/bin/bash
# The comparison benchmark's LUNs on clyde (bench/README.md), SCST vdisk_fileio images:
#   sata  the VM test: the test fleet logs in on the storage network.  On the
#         Samsung 870 EVO that is /mxfs (sda), which gives the same number every
#         run (bench/cmpbench/platform_qual.sh host: every fio-own phase within 0.8%)
#   nvme  the old VM test on clyde's Samsung 990 EVO Plus NVMe (the /home/steve ext4
#         root).  Its write cache exhausts after ~80 GB and its speed then wanders
#         (seq_write 1894 / 676 / 750 / 744 / 518 MiB/s back to back), so cmpbench.sh
#         no longer runs on it
#   pve   the Proxmox test: pve1/pve2 log in over the LAN (on the NVMe)
# /mxfs also holds the rig's pool LUNs, the VM images and the evidence: the sata
# image is the only file this script makes or serves there.
#
# Both are o_direct (no host page cache between the initiators and the disk)
# with SCST's default write-back handling (write_through=0, nv_cache=0): a write
# is acknowledged once the device has it, and every flush and FUA write a
# filesystem sends goes through to the device, as on a data-centre array with
# a protected write cache.  Each image is written end to end at create (not
# fallocated, which leaves its extents unwritten), so no row pays for first
# allocation or extent conversion in the backing filesystem.  With o_direct the
# host's RAM caches nothing, so the size is set by the largest workload, not by
# clyde's memory.
#
# The bring-up of the target itself (modules, daemon, trace mask, portal) is
# scripts/scst_setup.sh; this only names the device, target and image for it.
#
# Usage:
#   bench/cmpbench/cmpbench_luns.sh setup    [sata|nvme|pve|all]
#   bench/cmpbench/cmpbench_luns.sh status   [sata|nvme|pve|all]
#   bench/cmpbench/cmpbench_luns.sh teardown [sata|nvme|pve|all]   # leaves the images
#   bench/cmpbench/cmpbench_luns.sh fill     sata|nvme|pve         # write an image end to end
#                                                                 # (destroys its contents)

set -u

HERE="$(dirname "$(readlink -f "$0")")"
SIZE_GIB="${CMPBENCH_LUN_GIB:-64}"
NVME_IMG="${CMPBENCH_NVME_IMG:-/home/steve/cmpbench/cmpbench_nvme.img}"
PVE_IMG="${CMPBENCH_PVE_IMG:-/home/steve/cmpbench/cmpbench_pve.img}"
SATA_IMG="${CMPBENCH_SATA_IMG:-/mxfs/cmpbench/cmpbench_sata.img}"
SATA_DISK="sda"
# The VM test's portal is on the isolated storage network mxfs-san-a, not br0:
# every lock stack under test (MeshXFS's TCP lock network, corosync, o2net)
# talks on the nodes' br0 address, so iSCSI and lock traffic never share a
# link.  pve1/pve2 have one NIC each, so theirs is clyde's LAN address.
NVME_PORTAL="${CMPBENCH_PORTAL:-192.168.121.1}"
PVE_PORTAL="${CMPBENCH_PVE_PORTAL:-192.168.0.26}"
NVME_DISK="nvme0n1"

fail() { echo "CMPBENCH_LUNS_FAIL: $*" >&2; exit 1; }

# The image must sit on the disk its track is named for; a symlinked path
# (/home/steve/disks resolves onto /mxfs) would silently put both tracks on
# one disk.
check_disk() {
    local img="$1" disk="$2" src
    src="$(findmnt -no SOURCE -T "$(dirname "$img")")" || fail "no mount for $img"
    case "$(lsblk -no PKNAME "$src" 2>/dev/null)$src" in
        *"$disk"*) ;;
        *) fail "$img is on $src, not on $disk" ;;
    esac
}

# An image is written end to end, never fallocated: fallocate leaves every extent unwritten, and
# the first write into one makes the backing filesystem convert it (a transaction of its own) at
# I/O completion.  The sata image, fallocated, still had 538 unwritten extents (2.9 GiB) after
# days of benches, and GFS2 puts each fresh filesystem's top directories in a random resource
# group, so how many conversions a run paid was luck: integrity's copy ran 5.7-6.6 s.
write_img() {
    local img="$1" bytes
    bytes=$(stat -c %s "$img") || fail "no $img"
    dd if=/dev/zero of="$img" bs=16M count=$(( bytes / 16777216 )) conv=notrunc oflag=direct status=none \
        || fail "write $img"
    check_written "$img"
}

check_written() {
    local img="$1" map n
    map=$(filefrag -v "$img") && grep -q 'extents\? found' <<<"$map" || fail "cannot read the extent map of $img"
    n=$(grep -c unwritten <<<"$map")
    [ "$n" = 0 ] || fail "$img still has $n unwritten extents"
    echo "image written: $img ($(stat -c %s "$img") bytes, no unwritten extents)"
}

# An image whose blocks another file shares (cp --reflink) is not served: every write to a shared
# extent goes to a new place, the image breaks into tens of thousands of extents, and SCST's no-wait
# direct reads that span two of them end in Hardware Error / Internal target failure at the nodes.
# On 2026-12-23 a kept copy of the sata image did that: 49,626 extents, and three of 16 nodes shut
# down on failed metadata reads.
check_unshared() {
    local img="$1" n
    n=$(filefrag -v "$img" 2>/dev/null | grep -c shared)
    [ "$n" = 0 ] || fail "$img shares $n extents with a copy of it (cp --reflink): remove the copy, or move the copy back over it if the image has been written since"
}

make_img() {
    local img="$1"
    [ -f "$img" ] && return 0
    mkdir -p "$(dirname "$img")" || fail "cannot create $(dirname "$img")"
    truncate -s "${SIZE_GIB}G" "$img" || fail "size ${SIZE_GIB}G $img"
    write_img "$img"
}

# fill <img> <tgt>: write an existing image end to end.  It destroys the LUN's contents, so it
# refuses while any initiator is logged in, and holds the bench lock so no bench starts under it.
fill_img() {
    local img="$1" tgt="$2" s
    s=$(ls "/sys/kernel/scst_tgt/targets/iscsi/$tgt/sessions/" 2>/dev/null)
    [ -z "$s" ] || fail "initiators are logged in on $tgt: $(echo $s)"
    . "$HERE/../tests/lib/runlock.sh"
    runlock_take /tmp/mxfs_res.clyde.lock exclusive "cmpbench_luns fill $img" 0 \
        || fail "a bench is running: $(runlock_holder /tmp/mxfs_res.clyde.lock)"
    write_img "$img"
}

one() {
    local action="$1" track="$2" img portal disk="$NVME_DISK"
    case "$track" in
        sata) img="$SATA_IMG"; portal="$NVME_PORTAL"; disk="$SATA_DISK" ;;
        nvme) img="$NVME_IMG"; portal="$NVME_PORTAL" ;;
        # lane LUNs for cmpbench.sh's CMPBENCH_LANE=<letter>: same disk and
        # portal as nvme, one image each
        nvme[b-z]) img="$(dirname "$NVME_IMG")/cmpbench_$track.img"; portal="$NVME_PORTAL" ;;
        pve)  img="$PVE_IMG";  portal="$PVE_PORTAL" ;;
        *) fail "track is sata, nvme, nvme<lane letter> or pve, not $track" ;;
    esac
    if [ "$action" = fill ]; then
        check_disk "$img" "$disk"
        fill_img "$img" "iqn.2026-10.local.mxfs:cmpbench-$track"
        return
    fi
    if [ "$action" = setup ]; then
        make_img "$img"
        check_disk "$img" "$disk"
        check_unshared "$img"
    fi
    MXFS_SCST_PORTAL_IP="$portal" \
    MXFS_SCST_IMG="$img" \
    MXFS_SCST_DEV="cmp$track" \
    MXFS_SCST_TGT="iqn.2026-10.local.mxfs:cmpbench-$track" \
    MXFS_SCST_DEVPARAMS="filename=$img; blocksize=512; async=1; o_direct=1" \
        "$HERE/../scripts/scst_setup.sh" "$action"
}

action="${1:-}"
case "$action" in setup|status|teardown) ;; fill) [ -n "${2:-}" ] && [ "$2" != all ] || fail "fill takes one track" ;; *)
    echo "usage: $0 {setup|status|teardown|fill} [sata|nvme|pve|all]" >&2; exit 2 ;;
esac
case "${2:-all}" in
    all) one "$action" sata && one "$action" nvme && one "$action" pve ;;
    *)   one "$action" "$2" ;;
esac
