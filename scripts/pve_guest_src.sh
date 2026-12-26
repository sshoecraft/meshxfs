#!/bin/bash
# pve_guest_src.sh — the source guest for the Proxmox VM tests
# (tests/pve_live_migrate.sh, tests/pve_storage_ops.sh, tests/pve_ha_failover.sh)
# and the comparison benchmark's guests: a VM installed by osimager's proxmox
# platform from an osimager spec, the same way every lab node is built, never
# booted after its build.  Each test clones it.
#
# osimager's build already gives the guest what the tests drive it by:
#   - root's password is the lab nodes' password (osimager's images/linux
#     secret, kept in sync with the lab secrets store), and root password ssh
#     is on, so tools/mxfs_sshpass.sh reaches it as it reaches a test node;
#   - qemu-guest-agent is installed and enabled (the proxmox platform's
#     pre-task), which the tests use for the guest's address and liveness.
#
# The disk goes on the host's own storage (STORE, default local-lvm), never on
# the shared volume under test: that volume is formatted again by
# scripts/pve_mxfs_san_disk.sh up and by every benchmark row, and a source on
# it would be lost each time.
#
# osimager names the build VM but picks its VMID, so the build is cloned to
# VMID and then destroyed.  osimager builds with cpu type host; VMID gets CPU
# (x86-64-v2), which every host of a mixed pair runs, so a clone can migrate.
#
# Usage: scripts/pve_guest_src.sh
# Env:   PVE_HOST     address of the Proxmox host to build on (default
#                     192.168.1.80, pve1)
#        OSI_LOCATION the osimager location for that host (default pve1; its
#                     proxmox/<location> secret holds the API login)
#        SPEC         osimager spec (default ubuntu-24-latest-x86_64, the
#                     test fleet's)
#        VMID (9000)  STORE (local-lvm)  MEM_MB (1024)  CORES (2)
#        DISK_MB (16384)  CPU (x86-64-v2)
#        ADOPT        VMID of a finished osimager build already on PVE_HOST:
#                     no build is run; it is shut down, cloned to VMID and
#                     left in place
#        IMPORT       a qcow2 image on this machine, installed by osimager from
#                     SPEC on this host (lab/README.md, "Building a platform's
#                     verification set" step 2) with qemu-guest-agent added and
#                     the guest shut down: no build is run on PVE_HOST, the image
#                     becomes VMID's disk.  For a nested PVE_HOST, where an
#                     install inside the guest of a guest overran its bound twice
#                     (2026-12-20, pve9-5).  The build gives its guest the fixed
#                     address it had while building: before the shutdown, rewrite
#                     the guest's /etc/netplan file to `dhcp4: true` and
#                     `dhcp-identifier: mac` on eth0, or every clone comes up on
#                     that one address.  The libvirt domain osimager defines has
#                     no ACPI, so the guest's poweroff halts it without ending
#                     the domain: add <acpi/> to its <features> first.
#        BUILD_MEM_MB the installer's memory (default 2048: the Ubuntu live
#                     installer does not run in 1 GiB); VMID gets MEM_MB
#        BUILD_BUDGET seconds for the osimager build (default 2160: twice an
#                     unattended install of ~900 s and the post-install tasks
#                     of ~180 s; no build measured yet)
#
# The build boots the ISO already on the host's iso storage (--local): it
# never downloads one.
# Prints PVE_GUEST_SRC_OK vmid=<id> on success.
set -u
REPO=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
SSHP="$REPO/tools/mxfs_sshpass.sh"
H=${PVE_HOST:-192.168.1.80}; LOC=${OSI_LOCATION:-pve1}
SPEC=${SPEC:-ubuntu-24-latest-x86_64}
VMID=${VMID:-9000}; STORE=${STORE:-local-lvm}; MEM_MB=${MEM_MB:-1024}; CORES=${CORES:-2}
DISK_MB=${DISK_MB:-16384}; CPU=${CPU:-x86-64-v2}
BUILD_MEM_MB=${BUILD_MEM_MB:-2048}; BUILD_BUDGET=${BUILD_BUDGET:-2160}
NAME=mxfs-guest-src; BUILD_NAME=$NAME-build
TAG="mxfs source guest, osimager $SPEC (scripts/pve_guest_src.sh)"
die() { echo "pve_guest_src: $*" >&2; exit 1; }
on() { timeout "${3:-60}" "$SSHP" "$1" "$2" </dev/null 2>&1 | grep -avE '^Warning:|^$'; return "${PIPESTATUS[0]}"; }
vmid_named() {  # <name> -> the VMID of the one VM on H with that name
    on "$H" "qm list | awk -v n='$1' '\$2 == n {print \$1}'" 30
}

existing=$(on "$H" "qm config $VMID 2>/dev/null | sed -n 's/^description: //p'" 30)
if [ -n "$existing" ]; then
    [[ "$existing" == *pve_guest_src* ]] || die "VM $VMID exists and was not made by this script ($existing)"
    disk=$(on "$H" "p=\$(pvesm path \$(qm config $VMID | sed -n 's/^virtio0: \\([^,]*\\).*/\\1/p') 2>/dev/null) && [ -e \"\$p\" ] && echo DISK_PRESENT" 30)
    if [[ "$disk" == *DISK_PRESENT* ]]; then
        echo "VM $VMID already exists (made by this script); leaving it"
        echo "PVE_GUEST_SRC_OK vmid=$VMID"; exit 0
    fi
    echo "VM $VMID exists but its disk is gone; destroying the config and building it again"
    on "$H" "qm destroy $VMID --purge 1 --skiplock 1 >/dev/null 2>&1; qm config $VMID >/dev/null 2>&1 && echo STILL_THERE || echo DESTROYED" 60 | grep -q DESTROYED \
        || die "could not destroy the diskless VM $VMID"
fi
if [ -n "${IMPORT:-}" ]; then
    [ -r "$IMPORT" ] || die "no image to import: $IMPORT"
    keep=0; bid=$(on "$H" "pvesh get /cluster/nextid" 30 | tail -1)
    [[ "$bid" =~ ^[0-9]+$ ]] || die "no free VMID from $H: $bid"
    echo "importing $IMPORT ($(du -h "$IMPORT" | cut -f1)) to $H as VM $bid"
    timeout 900 "$SSHP" "$H" "cat > /var/tmp/$BUILD_NAME.qcow2" < "$IMPORT" || die "could not copy $IMPORT to $H"
    out=$(on "$H" "set -e
        qm create $bid --name $BUILD_NAME --ostype l26 --scsihw virtio-scsi-single --net0 virtio,bridge=vmbr0 --agent enabled=1 --memory $MEM_MB --cores $CORES --cpu $CPU >/dev/null
        qm set $bid --virtio0 $STORE:0,import-from=/var/tmp/$BUILD_NAME.qcow2,cache=none --boot order=virtio0 >/dev/null
        rm -f /var/tmp/$BUILD_NAME.qcow2
        echo IMPORTED" 900)
    grep -q IMPORTED <<<"$out" || die "could not import the image on $H: $(tail -2 <<<"$out")"
elif [ -n "${ADOPT:-}" ]; then
    bid=$ADOPT; keep=1
    on "$H" "qm config $bid" 30 | grep -q '^virtio0:' || die "VM $bid on $H has no virtio0 disk; not an osimager proxmox build"
    echo "adopting the finished build VM $bid on $H"
else
    keep=0
    [ -z "$(vmid_named "$BUILD_NAME")" ] || die "a VM named $BUILD_NAME already exists on $H (a build left over); remove it first"
    echo "building $SPEC on $H ($LOC) with osimager, bound ${BUILD_BUDGET}s"
    t=$(date +%s)
    timeout "$BUILD_BUDGET" mkosimage --local \
        -D "vm_storage_pool=$STORE,boot_disk_size=$DISK_MB,memory=$BUILD_MEM_MB,cpu_cores=$CORES" \
        "proxmox/$LOC/$SPEC" "$BUILD_NAME" </dev/null
    rc=$?
    echo "mkosimage rc=$rc after $(( $(date +%s) - t ))s"
    [ "$rc" = 0 ] || die "the osimager build failed or exceeded ${BUILD_BUDGET}s (rc=$rc)"
    bid=$(vmid_named "$BUILD_NAME")
    [ -n "$bid" ] || die "the build finished but no VM named $BUILD_NAME is on $H"
fi

out=$(on "$H" "set -e
    qm status $bid | grep -q 'status: stopped' || qm shutdown $bid --timeout 120
    qm clone $bid $VMID --full 1 --storage $STORE --name $NAME >/dev/null
    qm set $VMID --description '$TAG' --memory $MEM_MB --cores $CORES --cpu $CPU --onboot 0 >/dev/null
    [ $keep = 1 ] || qm destroy $bid --purge 1 >/dev/null
    qm config $VMID | grep -E '^(virtio0|cpu|cores|memory|agent):'
    echo CREATED" 600)
echo "$out"
grep -q CREATED <<<"$out" || die "could not clone the build $bid to VM $VMID on $H"
echo "PVE_GUEST_SRC_OK vmid=$VMID"
