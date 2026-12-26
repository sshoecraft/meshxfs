#!/bin/bash
# Node side of the comparison benchmark: bring one filesystem row up or down
# on THIS node (bench/README.md, "Filesystems").  Run as root on the node.
# Every action prints one terminal line, <ACTION>_OK ... or
# CMPBENCH_FS_FAIL: <reason>, and exits non-zero on failure.
#
#   fs.sh clean    <mnt> [keepmods]     keepmods: leave every module loaded (a guest restored
#                                       from its row's snapshot holds its row's modules already)
#   fs.sh modload  <row>                VM nodes: the row's modules into the hole mxfs left
#   fs.sh config   <row> <cluster-file> <dev>
#   fs.sh start    <row> <nodes>
#   fs.sh mkfs     <row> <dev> <nodes>
#   fs.sh mount    <row> <dev> <mnt> [fsid] [wwid] [ko-md5]
#   fs.sh umount   <mnt>
#   fs.sh check    <row> <dev>
#   fs.sh verdict  <row> <checker-output> <rc>   check's verdict on a saved checker output
#   fs.sh stop     <row>
#   fs.sh describe <row>
#   fs.sh restore  <dev> <mnt>        physical pair: mount MeshXFS back where the pair keeps it
#
# rows: xfs mxfs-caw mxfs-tcp gfs2 ocfs2 cetrafs
# <cluster-file> has one line per node: "<nodeid> <hostname> <lock-network ip>".
#
# Env:
#   CMPBENCH_REPO  the MeshXFS tree on this node (default /src/mxfs)
#   CMPBENCH_PHYS=1  a Proxmox node of the physical DRBD pair.  Its corosync
#       is the Proxmox cluster's own: never written, started or stopped here,
#       and GFS2's dlm_controld joins it fencing with fence_scsi on the LUN,
#       keyed by the Proxmox node ids.  Its mxfs module is never unloaded or
#       loaded: with DRBD
#       connected, the CPU a module load holds trips DRBD's ping timeout and
#       the peer is fenced.

set -u
REPO="${CMPBENCH_REPO:-/src/mxfs}"
PHYS="${CMPBENCH_PHYS:-0}"
# CMPBENCH_DRBD=1: the device is the pair's DRBD resource (no SCSI reservations
# to clear); 0 when the pair is attached over iSCSI.  Default: CMPBENCH_PHYS.
# On the pair force_transport is set per row at runtime (it is writable) and
# put back to the shipped 1 at stop.
DRBD="${CMPBENCH_DRBD:-$PHYS}"
CLUSTER=cmpbench
if [ "$PHYS" = 1 ]; then
    CLUSTER=$(corosync-cmapctl -g totem.cluster_name 2>/dev/null | sed 's/.*= //')
    [ -n "$CLUSTER" ] || { echo "CMPBENCH_FS_FAIL: no corosync cluster name"; exit 1; }
fi

fail() { echo "CMPBENCH_FS_FAIL: $*"; exit 1; }

# OCFS2 on the pair's DRBD resource runs on the user cluster stack (ocfs2_stack_user: the kernel
# DLM through dlm_controld on Proxmox's own corosync), as Proxmox users who run OCFS2 on DRBD set
# it up with Pacemaker; on o2cb, OCFS2's own stack, every guest's direct I/O to its qcow2 there
# failed with EIO.  DLM fencing is off on DRBD (no fence device for it here; the benchmark injects
# no failures, and the report says so).  Elsewhere OCFS2 keeps o2cb.
ocfs2_user() { [ "$PHYS" = 1 ] && [ "$DRBD" = 1 ]; }

# MeshXFS rows run the PACKAGE (the .deb built as for a release, installed and
# DKMS-built on the node as a user installs it), never the development tree:
# it is what users are told to run.
MXFS_RELEASE="${CMPBENCH_MXFS_RELEASE:-0.90.134}"
release_ok() {
    [ "$(dpkg-query -W -f='${Version}' mxfs 2>/dev/null)" = "$MXFS_RELEASE" ] &&
        [ "$(modinfo -F version mxfs 2>/dev/null)" = "$MXFS_RELEASE" ]
}

# CetraFS rows run its released packages (cetrafs-dkms + cetrafs-tools, the
# install its README documents), never a source build.
CETRA_RELEASE="${CMPBENCH_CETRAFS_RELEASE:-0.9.4}"
# CetraFS is a VMFS replacement: it runs only where its users run it, Proxmox
# VE 9 on a 7.x pve kernel (its README's supported kernels).
cetra_ok() {
    case "$(uname -r)" in 7.*-pve) ;; *) return 1 ;; esac
    [ "$(dpkg-query -W -f='${Version}' cetrafs-dkms 2>/dev/null)" = "$CETRA_RELEASE" ] &&
        [ "$(dpkg-query -W -f='${Version}' cetrafs-tools 2>/dev/null)" = "$CETRA_RELEASE" ] &&
        modinfo cetrafs >/dev/null 2>&1
}

# Unmounts until nothing is mounted at <m>: a withdrawn MeshXFS mount has been
# seen stacked twice on one mountpoint, and stopping after the first umount
# left the device claimed for the next row.
# The kernel's mount table decides: mountpoint(1) stats the directory, and a
# dead mount (its device gone) fails that stat with EIO, which mountpoint
# reports as "not a mountpoint" -- two dead XFS mounts sat under every later
# row on pve1 that way.
mounted_at() { awk -v m="$1" '$2 == m {f = 1} END {exit !f}' /proc/mounts; }
umount_if() {
    local m="$1" i
    for i in 1 2 3 4 5 6 7 8; do
        mounted_at "$m" || return 0
        timeout 60 umount "$m" 2>/dev/null || sleep 2
    done
    mounted_at "$m" && return 1
    return 0
}

# Clear every SCSI persistent reservation on the LUN, so no row inherits a
# reservation or a registrant from the row before it.  APTPL is set on the
# registration: the target takes the LU's persistence setting from it.
# The driver runs it once from the first node before any node starts the row's
# stack (fs.sh prclear), and do_mkfs runs it again before every run's format,
# except on GFS2: dlm_controld registers each node's fence_scsi key when it
# starts (unfence), and a clear after that leaves GFS2 with nothing to fence.
# It did: a partitioned pair each "fenced" the other with no key to preempt,
# both replayed the other's journal while it was still writing, and fsck.gfs2
# then failed; a power-cut victim's rejoin unfenced into a fresh reservation
# that the unregistered survivor's writes then conflicted with.
# pr_keys <dev>: the registered keys, one per line in sg_persist's listing (never its
# "PR generation=0x.." header).
pr_keys() { sg_persist --in --read-keys "$1" 2>/dev/null | sed -n 's/^ *\(0x[0-9a-fA-F]*\) *$/\1/p' | tr '\n' ' '; }
pr_clear() {
    local dev="$1"
    [ "$DRBD" = 1 ] && return 0          # DRBD has no SCSI reservations
    command -v sg_persist >/dev/null || return 0
    sg_persist --out --register-ignore --param-sark=0x5eed --param-aptpl "$dev" >/dev/null 2>&1
    sg_persist --out --clear --param-rk=0x5eed "$dev" >/dev/null 2>&1
    sg_persist --in --read-keys "$dev" 2>/dev/null | grep -qi "no registered" \
        || echo "WARN: registrations remain on $dev: $(sg_persist --in --read-keys "$dev" 2>&1 | tr '\n' ' ')"
}

clean() {
    local mnt="$1" keep="${2:-}" m
    for m in "$mnt" /mnt/shared /mnt/cmpbench; do
        umount_if "$m" || fail "cannot unmount $m"
    done
    if [ "$PHYS" = 1 ]; then
        systemctl stop dlm 2>/dev/null
    else
        systemctl stop dlm corosync pacemaker 2>/dev/null
    fi
    [ -x /sbin/o2cb.init ] && /sbin/o2cb.init offline "$CLUSTER" >/dev/null 2>&1
    systemctl stop o2cb 2>/dev/null
    if [ "$keep" = keepmods ]; then
        echo "CLEAN_OK modules kept: $(sort -k6 /proc/modules | awk '{printf "%s%s", s, $1; s = ","}')"
        return 0
    fi
    for m in gfs2 ocfs2_stack_user ocfs2_stack_o2cb ocfs2 ocfs2_dlmfs ocfs2_stackglue dlm; do
        lsmod | grep -q "^$m " && modprobe -r "$m" 2>/dev/null
    done
    if [ "$PHYS" != 1 ]; then
        lsmod | grep -q '^cetrafs ' && { rmmod cetrafs 2>/dev/null || fail "cetrafs will not unload"; }
        for i in 1 2 3 4 5 6 7 8; do
            lsmod | grep -q '^mxfs ' || break
            rmmod mxfs 2>/dev/null && break
            sleep 2
        done
        lsmod | grep -q '^mxfs ' && fail "mxfs will not unload"
        # An xfs loaded before the row sits wherever it landed then (modload)
        lsmod | grep -q '^xfs ' && rmmod xfs 2>/dev/null
    fi
    echo "CLEAN_OK"
}

# The row's kernel modules, loaded on a VM node into the hole that unloading mxfs left at the
# bottom of the module area (node/kaslr.sh): one at a time, each once the one before it has freed
# its init sections (node/modload.sh), so each lands at the same address every boot.  The first
# one loaded must land exactly where the initramfs put mxfs; a module that something other than
# the initramfs loaded before the row sits wherever boot left it, and refuses the row.
row_modules() {
    case "$1" in
    xfs) echo xfs ;;
    gfs2) echo dlm gfs2 ;;
    ocfs2) echo ocfs2_stack_o2cb ocfs2_dlmfs ocfs2 ;;
    mxfs-caw|mxfs-tcp) echo mxfs ;;
    *) return 1 ;;
    esac
}
modload() {
    local row="$1" mods out boot=/run/cmpbench_modules_first.log hole first m
    [ "$PHYS" = 1 ] && fail "modload is for the VM nodes: the physical pair keeps its modules"
    mods=$(row_modules "$row") || fail "unknown row $row"
    grep -q '^MODLOAD_OK' "$boot" 2>/dev/null || fail "this boot's initramfs did not load the bench's first modules: $(tail -1 "$boot" 2>/dev/null) (harness/node/kaslr.sh)"
    hole=$(awk '$1 == "MODLOAD" && $2 == "mxfs" {sub("text=", "", $3); print $3}' "$boot")
    [ -n "$hole" ] || fail "$boot has no address for mxfs"
    lsmod | grep -q '^mxfs ' && fail "mxfs is still loaded: modload follows clean"
    # shellcheck disable=SC2086  # one argument per module
    out=$(sh "$REPO/harness/node/modload.sh" $mods) || fail "$(echo "$out" | tail -1)"
    echo "$out"
    for m in $(echo "$out" | awk '$1 == "MODLOAD" && $4 == "loaded=before" {print $2}'); do
        grep -q "^MODLOAD $m " "$boot" || fail "$m was loaded before the row by something other than the initramfs, so its address moves from boot to boot"
    done
    first=$(echo "$out" | awk '$1 == "MODLOAD" && $4 == "loaded=now" {sub("text=", "", $3); print $2 "@" $3; exit}')
    [ "${first#*@}" = "$hole" ] || fail "the row's first module landed at ${first:-nothing loaded}, not in the hole mxfs left at $hole"
    echo "MODLOAD_OK row=$row hole=$hole mods=$(echo "$out" | awk '$1 == "MODLOAD" {sub("text=", "", $3); printf "%s%s@%s", s, $2, $3; s = ","}')"
}

config() {
    local row="$1" cf="$2" dev="$3" n
    [ -f "$cf" ] || fail "cluster file $cf missing"
    n=$(wc -l < "$cf")
    case "$row" in
    gfs2)
        mkdir -p /etc/corosync /etc/dlm
        if [ "$PHYS" = 1 ]; then
            # GFS2 is run as its documentation sets it up: never unfenced.
            # DRBD has no SCSI reservations, so there it needs SBD.
            [ "$DRBD" = 1 ] && fail "GFS2 on the pair's DRBD resource needs SBD fencing, which this harness does not set up"
            command -v fence_scsi >/dev/null || fail "fence_scsi is not installed (fence-agents-scsi on Debian 13)"
            # Proxmox's own corosync: dlm names a node by its corosync node
            # id, so the connect lines come from the Proxmox nodelist.
            {
                echo "device scsi /usr/sbin/fence_scsi devices=$(readlink -f "$dev") aptpl=1"
                corosync-cmapctl -b nodelist.node | sed -n 's/^nodelist\.node\.[0-9]*\.nodeid ([a-z0-9]*) = //p' |
                    while read -r id; do echo "connect scsi node=$id key=$id"; done
                echo "unfence scsi"
            } > /etc/dlm/dlm.conf
            grep -q '^connect scsi' /etc/dlm/dlm.conf || fail "no corosync node ids for dlm.conf"
            echo "CONFIG_OK row=$row nodes=$n corosync=proxmox cluster=$CLUSTER fencing=fence_scsi"
            return 0
        fi
        {
            echo "totem {"
            echo "    version: 2"
            echo "    cluster_name: $CLUSTER"
            echo "    transport: knet"
            echo "    crypto_cipher: none"
            echo "    crypto_hash: none"
            echo "}"
            echo "nodelist {"
            while read -r id host ip; do
                echo "    node {"
                echo "        ring0_addr: $ip"
                echo "        name: $host"
                echo "        nodeid: $id"
                echo "    }"
            done < "$cf"
            echo "}"
            echo "quorum {"
            echo "    provider: corosync_votequorum"
            [ "$n" = 2 ] && echo "    two_node: 1"
            echo "}"
            echo "logging {"
            echo "    to_syslog: yes"
            echo "}"
        } > /etc/corosync/corosync.conf
        # Storage fencing with the node's own PR key; aptpl=1 so a fence
        # registration never turns the LU's persistence off.
        {
            echo "device scsi /usr/sbin/fence_scsi devices=$(readlink -f "$dev") aptpl=1"
            while read -r id host ip; do
                echo "connect scsi node=$id key=$id"
            done < "$cf"
            echo "unfence scsi"
        } > /etc/dlm/dlm.conf ;;
    ocfs2)
        if ocfs2_user; then
            mkdir -p /etc/dlm
            echo "enable_fencing=0" > /etc/dlm/dlm.conf
            echo "CONFIG_OK row=ocfs2 nodes=$n stack=user(dlm_controld on Proxmox corosync) cluster=$CLUSTER fencing=off"
            return 0
        fi
        mkdir -p /etc/ocfs2
        {
            echo "cluster:"
            printf '\tnode_count = %s\n' "$n"
            printf '\theartbeat_mode = local\n'
            printf '\tname = %s\n\n' "cmpbench"
            while read -r id host ip; do
                echo "node:"
                printf '\tip_port = 7777\n'
                printf '\tip_address = %s\n' "$ip"
                printf '\tnumber = %s\n' "$((id - 1))"
                printf '\tname = %s\n' "$host"
                printf '\tcluster = %s\n\n' "cmpbench"
            done < "$cf"
        } > /etc/ocfs2/cluster.conf
        {
            echo "O2CB_ENABLED=true"
            echo "O2CB_STACK=o2cb"
            echo "O2CB_BOOTCLUSTER=cmpbench"
        } > /etc/default/o2cb ;;
    # CetraFS coordinates through the LUN alone (COMPARE AND WRITE): no
    # cluster stack, and its stock module parameters.
    xfs|mxfs-caw|mxfs-tcp|cetrafs) ;;
    *) fail "unknown row $row" ;;
    esac
    echo "CONFIG_OK row=$row nodes=$n"
}

start() {
    local row="$1" nodes="$2" i
    case "$row" in
    gfs2)
        [ "$PHYS" = 1 ] || systemctl start corosync || fail "corosync start"
        for i in $(seq 60); do
            corosync-quorumtool -s 2>/dev/null | grep -q "Quorate: *Yes" && break
            sleep 1
        done
        corosync-quorumtool -s 2>/dev/null | grep -q "Quorate: *Yes" || fail "corosync not quorate after 60 s: $(corosync-quorumtool -s 2>&1 | tr '\n' ' ')"
        systemctl start dlm || fail "dlm_controld start"
        for i in $(seq 30); do dlm_tool status >/dev/null 2>&1 && break; sleep 1; done
        dlm_tool status >/dev/null 2>&1 || fail "dlm_controld not answering"
        echo "START_OK row=gfs2 cluster=$CLUSTER $(corosync-quorumtool -s 2>/dev/null | grep -E 'Nodes:' | tr -s ' ')" ;;
    ocfs2)
        if ocfs2_user; then
            for i in $(seq 60); do
                corosync-quorumtool -s 2>/dev/null | grep -q "Quorate: *Yes" && break
                sleep 1
            done
            corosync-quorumtool -s 2>/dev/null | grep -q "Quorate: *Yes" || fail "corosync not quorate after 60 s"
            systemctl start dlm || fail "dlm_controld start"
            for i in $(seq 30); do dlm_tool status >/dev/null 2>&1 && break; sleep 1; done
            dlm_tool status >/dev/null 2>&1 || fail "dlm_controld not answering"
            modprobe ocfs2_stack_user || fail "modprobe ocfs2_stack_user"
            modprobe ocfs2 || fail "modprobe ocfs2"
            echo pcmk > /sys/fs/ocfs2/cluster_stack 2>/dev/null
            [ "$(cat /sys/fs/ocfs2/cluster_stack)" = pcmk ] || fail "ocfs2 cluster stack is $(cat /sys/fs/ocfs2/cluster_stack), not pcmk (an o2cb cluster still active?)"
            echo "START_OK row=ocfs2 stack=pcmk cluster=$CLUSTER $(corosync-quorumtool -s 2>/dev/null | grep -E 'Nodes:' | tr -s ' ')"
            return 0
        fi
        modprobe ocfs2_stack_o2cb 2>/dev/null
        if [ -x /sbin/o2cb.init ]; then
            /sbin/o2cb.init online cmpbench >/tmp/cmpbench_o2cb.log 2>&1 || fail "o2cb online: $(tail -3 /tmp/cmpbench_o2cb.log | tr '\n' ' ')"
        else
            systemctl start o2cb || fail "o2cb start"
        fi
        [ -d "/sys/kernel/config/cluster/cmpbench/node" ] || fail "o2cb cluster cmpbench not registered"
        echo "START_OK row=ocfs2 nodes=$(ls /sys/kernel/config/cluster/cmpbench/node | wc -l)" ;;
    *) echo "START_OK row=$row (no stack)" ;;
    esac
}

do_mkfs() {
    local row="$1" dev="$2" nodes="$3" slices out
    [ -b "$(readlink -f "$dev")" ] || fail "no block device $dev"
    [ "$row" = gfs2 ] || pr_clear "$dev"
    case "$row" in
    xfs)
        mkfs.xfs -f "$dev" > /tmp/cmpbench_mkfs.log 2>&1 || fail "mkfs.xfs: $(tail -3 /tmp/cmpbench_mkfs.log | tr '\n' ' ')"
        echo "MKFS_CMD mkfs.xfs -f $dev" ;;
    mxfs-caw|mxfs-tcp)
        # The released package's own mkfs, as a user runs it: defaults (the
        # log slice count is auto-sized), -f because the device holds the
        # previous row's filesystem.
        release_ok || fail "MeshXFS $MXFS_RELEASE package is not what this node has installed"
        dd if=/dev/zero of="$dev" bs=1M count=64 oflag=direct status=none
        mkfs.mxfs -f "$dev" > /tmp/cmpbench_mkfs.log 2>&1 || fail "mkfs.mxfs: $(tail -3 /tmp/cmpbench_mkfs.log | tr '\n' ' ')"
        echo "MKFS_CMD mkfs.mxfs -f $dev ($(mkfs.mxfs -V 2>&1 | head -1))" ;;
    gfs2)
        dd if=/dev/zero of="$dev" bs=1M count=64 oflag=direct status=none
        mkfs.gfs2 -O -p lock_dlm -t "$CLUSTER:cmpbench" -j "$nodes" "$dev" > /tmp/cmpbench_mkfs.log 2>&1 \
            || fail "mkfs.gfs2: $(tail -3 /tmp/cmpbench_mkfs.log | tr '\n' ' ')"
        echo "MKFS_CMD mkfs.gfs2 -O -p lock_dlm -t $CLUSTER:cmpbench -j $nodes $dev" ;;
    ocfs2)
        dd if=/dev/zero of="$dev" bs=1M count=64 oflag=direct status=none
        if ocfs2_user; then
            mkfs.ocfs2 -N "$nodes" --cluster-stack=pcmk --cluster-name="$CLUSTER" "$dev" > /tmp/cmpbench_mkfs.log 2>&1 \
                || fail "mkfs.ocfs2: $(tail -3 /tmp/cmpbench_mkfs.log | tr '\n' ' ')"
            echo "MKFS_CMD mkfs.ocfs2 -N $nodes --cluster-stack=pcmk --cluster-name=$CLUSTER $dev"
        else
            mkfs.ocfs2 -N "$nodes" --cluster-stack=o2cb --cluster-name=cmpbench "$dev" > /tmp/cmpbench_mkfs.log 2>&1 \
                || fail "mkfs.ocfs2: $(tail -3 /tmp/cmpbench_mkfs.log | tr '\n' ' ')"
            echo "MKFS_CMD mkfs.ocfs2 -N $nodes --cluster-stack=o2cb --cluster-name=cmpbench $dev"
        fi ;;
    cetrafs)
        # Its own defaults, as the README's quickstart formats a volume; -f
        # because the device holds the previous row's filesystem.
        cetra_ok || fail "CetraFS $CETRA_RELEASE runs only on a Proxmox VE 9 7.x pve kernel with its packages installed (kernel $(uname -r))"
        dd if=/dev/zero of="$dev" bs=1M count=64 oflag=direct status=none
        mkfs.cetra "$dev" -f > /tmp/cmpbench_mkfs.log 2>&1 || fail "mkfs.cetra: $(tail -3 /tmp/cmpbench_mkfs.log | tr '\n' ' ')"
        echo "MKFS_CMD mkfs.cetra $dev -f" ;;
    *) fail "unknown row $row" ;;
    esac
    echo "MKFS_OK row=$row"
}

# The physical pair remounts MeshXFS only with the module it already has
# loaded, and only if that is the installed one (loaded srcversion equals the
# installed module's): anything else would mean a reload.
phys_keep_ok() {
    lsmod | grep -q '^mxfs ' || return 1
    [ "$(cat /sys/module/mxfs/srcversion 2>/dev/null)" = "$(modinfo -F srcversion mxfs 2>/dev/null)" ]
}

do_mount() {
    local row="$1" dev="$2" mnt="$3" fsid="${4:-}" wwid="${5:-}" komd5="${6:-}" out t
    mkdir -p "$mnt"
    blockdev --flushbufs "$dev" 2>/dev/null
    case "$row" in
    xfs)   mount -t xfs "$dev" "$mnt"   || fail "mount xfs" ;;
    gfs2)  mount -t gfs2 "$dev" "$mnt"  || fail "mount gfs2" ;;
    ocfs2) mount -t ocfs2 "$dev" "$mnt" || fail "mount ocfs2" ;;
    cetrafs)
        # The installed module, loaded by mount's fs-cetrafs alias; a LUN
        # without atomic COMPARE AND WRITE is refused for a second mounter by
        # CetraFS's own mount gate.
        cetra_ok || fail "CetraFS $CETRA_RELEASE runs only on a Proxmox VE 9 7.x pve kernel with its packages installed (kernel $(uname -r))"
        # nofilelock on every node, as CetraFS's Proxmox plugin mounts it (cetrafs.com/docs/how-tos/
        # live-migration): by default CetraFS takes a cross-node exclusive lock on a file opened for
        # writing, and a live migration's target QEMU then fails to open the image (ETXTBSY, seen on
        # 0.9.1).  The first node to mount sets the mode for the cluster; it also turns the online
        # defragmenter off.
        # the module first, as the plugin does: 'mount -t cetrafs' has no fs alias to load it
        modprobe cetrafs || fail "modprobe cetrafs"
        mount -t cetrafs -o nofilelock "$dev" "$mnt" || fail "mount -t cetrafs -o nofilelock $dev $mnt: $(dmesg | grep -i cetrafs | tail -2 | tr '\n' ' ')"
        grep -h file_lock /proc/fs/cetrafs/*/info 2>/dev/null | grep -q 'file_lock: *off' \
            || fail "cetrafs mounted without nofilelock taking effect: $(grep -h file_lock /proc/fs/cetrafs/*/info 2>/dev/null | tr '\n' ' ')"
        echo "CETRAFS_FILE_LOCK off" ;;
    mxfs-caw|mxfs-tcp)
        # The released module, configured as the release's own
        # /etc/modprobe.d/mxfs.conf documents: force_transport=0 for CAW,
        # 1 (the shipped default) for TCP; target_cache_protected=1 as shipped.
        release_ok || fail "MeshXFS $MXFS_RELEASE package is not what this node has installed"
        t=1; [ "$row" = mxfs-caw ] && t=0
        if [ "$PHYS" = 1 ]; then
            [ "$(cat /sys/module/mxfs/version 2>/dev/null)" = "$MXFS_RELEASE" ] \
                || fail "the pair's loaded mxfs is $(cat /sys/module/mxfs/version 2>/dev/null), not $MXFS_RELEASE: it is never reloaded with DRBD connected"
            if [ "$(cat /sys/module/mxfs/parameters/force_transport)" != "$t" ]; then
                echo "$t" > /sys/module/mxfs/parameters/force_transport || fail "cannot set force_transport=$t at runtime"
            fi
            [ "$(cat /sys/module/mxfs/parameters/force_transport)" = "$t" ] || fail "the pair's module runs force_transport=$(cat /sys/module/mxfs/parameters/force_transport), row needs $t"
        else
            sed -i "s/^options mxfs force_transport=.*/options mxfs force_transport=$t/" /etc/modprobe.d/mxfs.conf
            # The loaded module keeps its pages: the transport is set at runtime, as on the pair.
            # Reloaded at every mount, mxfs's code went onto other physical pages for every run,
            # and a CPU-bound run's rate moves with those (bench/cmpbench/vmsnap.sh).  A
            # diagnostic run's extra module arguments still need a load of their own.
            if lsmod | grep -q '^mxfs ' && [ -z "${CMPBENCH_MXFS_MODARGS:-}" ]; then
                if [ "$(cat /sys/module/mxfs/parameters/force_transport)" != "$t" ]; then
                    echo "$t" > /sys/module/mxfs/parameters/force_transport || fail "cannot set force_transport=$t at runtime"
                fi
                [ "$(cat /sys/module/mxfs/parameters/force_transport)" = "$t" ] || fail "mxfs runs force_transport=$(cat /sys/module/mxfs/parameters/force_transport), row needs $t"
            else
                lsmod | grep -q '^mxfs ' && { rmmod mxfs || fail "rmmod mxfs"; }
                # shellcheck disable=SC2086  # word-split: one argument per option
                modprobe mxfs ${CMPBENCH_MXFS_MODARGS:-} || fail "modprobe mxfs ${CMPBENCH_MXFS_MODARGS:-}"
            fi
            [ "$(cat /sys/module/mxfs/version)" = "$MXFS_RELEASE" ] || fail "loaded mxfs is $(cat /sys/module/mxfs/version), not $MXFS_RELEASE"
        fi
        # Logging only, no change to how the filesystem runs: the module's
        # probes are pr_debug and silent by default, so a create or write
        # refused for space, or a create that cancels a dirty transaction,
        # would leave no cause in the kernel log.  These fire only on errors.
        out=""
        for t in P-ENOSPC P-CR3-CANCEL P-CREATE-ERR; do
            echo "module mxfs format \"$t\" +p" > /proc/dynamic_debug/control 2>/dev/null && out="$out $t"
        done
        echo "MXFS_ERROR_PROBES enabled:${out:- none}"
        # A diagnostic run names more probes to turn on (CMPBENCH_MXFS_PROBES, comma-separated
        # format prefixes, e.g. P87-OPEN,P90-OPEN-PUBLISH): what a guard read when it decided.
        # Such a run is a variant and belongs under its own results directory.
        if [ -n "${CMPBENCH_MXFS_PROBES:-}" ]; then
            out=""
            for t in $(echo "$CMPBENCH_MXFS_PROBES" | tr ',' ' '); do
                echo "module mxfs format \"$t\" +p" > /proc/dynamic_debug/control 2>/dev/null && out="$out $t"
            done
            echo "MXFS_DIAG_PROBES enabled:${out:- none} asked=[$CMPBENCH_MXFS_PROBES]"
        fi
        mount -t mxfs "$dev" "$mnt" || fail "mount -t mxfs $dev $mnt"
        echo "MXFS_MODULE version=$(cat /sys/module/mxfs/version) srcversion=$(cat /sys/module/mxfs/srcversion) force_transport=$(cat /sys/module/mxfs/parameters/force_transport) target_cache_protected=$(cat /sys/module/mxfs/parameters/target_cache_protected) text=$(awk '$1 == "mxfs" {print $6}' /proc/modules)$(for q in cluster_plock cluster_flock; do [ -r /sys/module/mxfs/parameters/$q ] && printf ' %s=%s' $q "$(cat /sys/module/mxfs/parameters/$q)"; done) modargs=[${CMPBENCH_MXFS_MODARGS:-}]" ;;
    *) fail "unknown row $row" ;;
    esac
    mountpoint -q "$mnt" || fail "$mnt not mounted"
    echo "MOUNT_OK row=$row $(grep " $mnt " /proc/mounts)"
}

# Who holds a device, read at the moment chk_mxfs refused it as held open
# exclusively after the row's unmount had reported success
# (D-A-WITHDRAWN-MOUNT-LEAVES-ITS-DEVICE-HELD-AFTER-THE-UNMOUNT-REPORTS-SUCCESS):
# every mount namespace whose mount table lists it (a bind mount, or a copy in
# a service's private namespace, outlives an unmount of the visible mount
# point), every process with the device node open, the block layer's holders
# and the module's reference count.  Reads /proc/<pid>/ns/mnt, mountinfo, comm
# and fd links only: none of them takes a process's memory lock.
dev_holders() {
    local dev="$1" real num kname me p ns seen="" fd line
    real=$(readlink -f "$dev") || return 0
    num=$(stat -L -c '%t:%T' "$real" 2>/dev/null) || return 0
    num="$((16#${num%%:*})):$((16#${num##*:}))"
    kname=${real##*/}
    me=$(readlink /proc/self/ns/mnt)
    for p in /proc/[0-9]*; do
        ns=$(readlink "$p/ns/mnt" 2>/dev/null) || continue
        case " $seen " in *" $ns "*) continue ;; esac
        seen="$seen $ns"
        while read -r line; do
            echo "CHECK_HOLDER mount ns=$ns$([ "$ns" = "$me" ] && echo '(this)') pid=${p#/proc/} comm=$(cat "$p/comm" 2>/dev/null) mountinfo=[$line]"
        done < <(awk -v n="$num" '$3 == n' "$p/mountinfo" 2>/dev/null)
    done
    for p in /proc/[0-9]*; do
        for fd in "$p"/fd/*; do
            [ "$(readlink "$fd" 2>/dev/null)" = "$real" ] \
                && echo "CHECK_HOLDER open pid=${p#/proc/} comm=$(cat "$p/comm" 2>/dev/null) fd=${fd##*/}"
        done
    done
    echo "CHECK_HOLDER device=$real dev=$num namespaces_read=$(wc -w <<<"$seen") block_holders=[$(ls "/sys/class/block/$kname/holders" 2>/dev/null | tr '\n' ' ')] mxfs_refcnt=$(cat /sys/module/mxfs/refcnt 2>/dev/null)"
}

check() {
    local row="$1" dev="$2" rc
    case "$row" in
    xfs)            xfs_repair -n "$dev" > /tmp/cmpbench_check.log 2>&1; rc=$? ;;
    mxfs-caw|mxfs-tcp) chk_mxfs -v "$dev" > /tmp/cmpbench_check.log 2>&1; rc=$?
                    grep -q 'held open exclusively' /tmp/cmpbench_check.log && dev_holders "$dev" ;;
    gfs2)           fsck.gfs2 -n "$dev" > /tmp/cmpbench_check.log 2>&1; rc=$? ;;
    ocfs2)          fsck.ocfs2 -fn "$dev" > /tmp/cmpbench_check.log 2>&1; rc=$? ;;
    cetrafs)        fsck.cetra "$dev" > /tmp/cmpbench_check.log 2>&1; rc=$? ;;   # no -r: read-only
    *) fail "unknown row $row" ;;
    esac
    check_verdict "$row" /tmp/cmpbench_check.log "$rc"
}

# The verdict on one checker run: its output file and exit code.  Kept apart
# from check() so it can be run on a saved checker output.
check_verdict() {
    local row="$1" log="$2" rc="$3" n
    # Every finding the checker printed, wherever it falls in the output: the
    # last five lines alone once left a leaked-block warning out of the evidence
    # whenever the output ran longer.
    # chk_mxfs indents its findings ("  ERROR: AG 0: ..."): a pattern anchored at
    # column 0 found none, and a failed check's reason sat 175 lines into its log.
    n=$(grep -c -E '^ *(WARN|WARNING|ERR|ERROR)[: ]' "$log")
    [ "$n" -gt 0 ] && echo "CHECK_FINDINGS n=$n (first 40 below)"
    grep -E '^ *(WARN|WARNING|ERR|ERROR)[: ]' "$log" | head -40 | sed 's/^/CHECK_FINDING /'
    # A failed check keeps its whole output (to 2000 lines): chk_mxfs reports some findings (e.g. its
    # free-over-live audit, "inobt-FREE ... has a LIVE core") on lines neither prefixed WARN/ERR
    # nor among the last five, so a failing row kept its exit code but not the reason.
    if [ "$rc" = 0 ]; then tail -5 "$log" | sed 's/^/CHECK_LOG /'
    else head -2000 "$log" | sed 's/^/CHECK_LOG /'; fi
    [ "$rc" = 0 ] || fail "check rc=$rc"
    # fsck.cetra exits 0 on what it classes as WARN ("exit: 0 clean, 1 problems
    # found"), and leaked data blocks are a WARN: a run whose fsck reported
    # 659,099 leaked blocks passed as clean.  This check runs only after every
    # node has unmounted cleanly, so each WARN it can print -- leaked blocks, a
    # dirty or unreplayed journal, a node that did not depart, an orphaned zone
    # group or inode -- is lost space or lost state, never a transient.
    if [ "$row" = cetrafs ] && grep -q '^WARN:' "$log"; then
        fail "fsck.cetra exited 0 with $(grep -c '^WARN:' "$log") WARN finding(s), first: $(grep -m1 '^WARN:' "$log")"
    fi
    echo "CHECK_OK row=$row"
}

stop() {
    local row="$1"
    case "$row" in
    gfs2)  if [ "$PHYS" = 1 ]; then systemctl stop dlm 2>/dev/null; else systemctl stop dlm corosync 2>/dev/null; fi ;;
    ocfs2) if ocfs2_user; then systemctl stop dlm 2>/dev/null; else [ -x /sbin/o2cb.init ] && /sbin/o2cb.init offline cmpbench >/dev/null 2>&1; systemctl stop o2cb 2>/dev/null; fi ;;
    mxfs-*) [ "$PHYS" = 1 ] && [ -w /sys/module/mxfs/parameters/force_transport ] && echo 1 > /sys/module/mxfs/parameters/force_transport ;;
    esac
    echo "STOP_OK row=$row"
}

describe() {
    local row="$1"
    echo "KERNEL $(uname -r)"
    case "$row" in
    xfs)   echo "TOOLS $(mkfs.xfs -V 2>&1 | head -1)" ;;
    mxfs-*) echo "PACKAGE $(dpkg-query -W -f='${Package}=${Version}' mxfs 2>/dev/null) dkms: $(dkms status mxfs 2>/dev/null | tr '\n' ' ')"
            echo "MODULE srcversion=$(cat /sys/module/mxfs/srcversion 2>/dev/null) version=$(cat /sys/module/mxfs/version 2>/dev/null)"
            # dir_room_trylock_first and dir_force_evict_tenure: a run without module arguments
            # still records which setting of each switch it ran, as the loaded module reads it
            echo "PARAMS $(for p in force_transport target_cache_protected fua_disable log_repeat_limit dir_room_trylock_first dir_force_evict_tenure; do printf '%s=%s ' $p "$(cat /sys/module/mxfs/parameters/$p 2>/dev/null)"; done)"
            # a diagnostic run's extra arguments, each read back from the loaded module, so
            # the row's record says which arm ran (a name the module lacks reads as absent)
            if [ -n "${CMPBENCH_MXFS_MODARGS:-}" ]; then
                echo "MODARGS $(for a in $CMPBENCH_MXFS_MODARGS; do p=${a%%=*}; printf '%s=%s ' "$p" "$(cat "/sys/module/mxfs/parameters/$p" 2>/dev/null || echo absent)"; done)"
            fi ;;
    gfs2)  echo "TOOLS $(dpkg-query -W -f='${Package}=${Version} ' gfs2-utils dlm-controld corosync fence-agents-base fence-agents-scsi 2>/dev/null)"
           # what fencing has to work with: every node's fence_scsi key and the reservation
           if [ "$DRBD" != 1 ]; then
               d=$(awk '$1 == "device" {sub("devices=", "", $4); print $4}' /etc/dlm/dlm.conf)
               echo "FENCE_PR dev=$d keys=[$(pr_keys "$d")] reservation=[$(sg_persist --in --read-reservation "$d" 2>&1 | grep -iE 'type|Key=' | tr -s ' \n' ' ')]"
           fi ;;
    ocfs2) echo "TOOLS $(dpkg-query -W -f='${Package}=${Version} ' ocfs2-tools dlm-controld 2>/dev/null) stack=$(cat /sys/fs/ocfs2/cluster_stack 2>/dev/null)" ;;
    cetrafs) echo "PACKAGE $(dpkg-query -W -f='${Package}=${Version} ' cetrafs-dkms cetrafs-tools 2>/dev/null) dkms: $(dkms status cetrafs 2>/dev/null | tr '\n' ' ')"
             echo "MODULE version=$(cat /sys/module/cetrafs/version 2>/dev/null || modinfo -F version cetrafs 2>/dev/null)"
             echo "PARAMS $(for p in stale_secs hb_interval_secs scrub auto_defrag; do printf '%s=%s ' $p "$(cat /sys/module/cetrafs/parameters/$p 2>/dev/null)"; done)" ;;
    esac
    [ "$PHYS" = 1 ] && echo "DRBD $(drbdadm status 2>/dev/null | tr -s ' \n' ' ')"
    echo "DESCRIBE_OK"
}

# What the cluster stack decided about fencing, read right after a fault (integrity/wl/integ.sh
# calls it after a partition and after each power cut): the PR keys and reservation on the fence
# device, and dlm_controld's own account, its status, its debug dump and the dlm and corosync
# journal since the given time.  A GFS2 partition once had each node's DLM remove the other and
# recover the other's journal within a second with neither node fenced, and nothing kept what
# dlm_controld did (D-CMPBENCH-GFS2-PARTITION-NEITHER-SIDE-FENCED-BOTH-RECOVER-EACH-OTHERS-JOURNAL).
fencestate() {
    local row="$1" since="${2:-15 min ago}" d
    case "$row" in
    gfs2|ocfs2)
        d=$(awk '$1 == "device" {sub("devices=", "", $4); print $4}' /etc/dlm/dlm.conf 2>/dev/null)
        [ -n "$d" ] && echo "FENCE_PR dev=$d keys=[$(pr_keys "$d")] reservation=[$(sg_persist --in --read-reservation "$d" 2>&1 | grep -iE 'type|Key=' | tr -s ' \n' ' ')]"
        echo "DLM_CONF $(grep -v '^#' /etc/dlm/dlm.conf 2>/dev/null | tr -s ' \n' ' ')"
        echo "DLM_STATUS $(dlm_tool status 2>&1 | tr -s ' \n' ' ' | cut -c1-3000)"
        dlm_tool dump 2>/dev/null | tail -n 300 | sed 's/^/DLM_DUMP /'
        journalctl -u dlm -u corosync --since "$since" --no-pager -o short-precise 2>/dev/null | tail -n 400 | sed 's/^/JOURNAL /' ;;
    esac
    echo "FENCESTATE_OK row=$row"
}

restore() {
    local dev="$1" mnt="$2"
    [ "$PHYS" = 1 ] || fail "restore is for the physical pair"
    phys_keep_ok || fail "the loaded mxfs module is not the installed one"
    mkdir -p "$mnt"
    mount -t mxfs "$dev" "$mnt" || fail "mount -t mxfs $dev $mnt"
    echo "RESTORE_OK $(grep " $mnt " /proc/mounts)"
}

action="${1:-}"; shift || true
case "$action" in
    clean)    clean "$@" ;;
    modload)  modload "$@" ;;
    config)   config "$@" ;;
    start)    start "$@" ;;
    mkfs)     do_mkfs "$@" ;;
    mount)    do_mount "$@" ;;
    umount)   umount_if "$1" || fail "cannot unmount $1"; echo "UMOUNT_OK" ;;
    prclear)  pr_clear "$1"; echo "PRCLEAR_OK keys=[$(pr_keys "$1")]" ;;
    check)    check "$@" ;;
    verdict)  check_verdict "$@" ;;
    stop)     stop "$@" ;;
    describe) describe "$@" ;;
    fencestate) fencestate "$@" ;;
    restore)  restore "$@" ;;
    *) fail "unknown action '$action'" ;;
esac
