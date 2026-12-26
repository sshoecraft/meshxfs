#!/bin/bash
# Move the physical DRBD pair (pve1 192.168.1.80, pve2 192.168.1.81) to a
# released MeshXFS package without either node fencing the other.
#
# The DRBD fence handler runs only on a node that is Primary when it loses its
# peer, and loading the module holds a CPU long enough to drop a connected DRBD
# link.  So the module is reloaded only with DRBD down on both nodes, and DRBD
# is taken down only after both nodes are Secondary:
#
#   1. install the release package on both (DKMS builds; nothing is loaded)
#   2. unmount every MeshXFS and benchmark mount on both
#   3. demote both to Secondary, then take the resource down on both
#   4. stop the package's daemons, rmmod mxfs, modprobe mxfs; check the version
#   5. bring the resource up on both, wait for UpToDate/UpToDate, promote both
#
# Every step is checked on both nodes before the next; a failure stops the
# script with the pair in that step's state, reported.  Nothing is rebooted.
#
#   bench/cmpbench/pve_upgrade.sh <package.deb> <version>

set -u
DEB="$1"; VER="$2"
HERE="$(cd "$(dirname "$(readlink -f "$0")")" && pwd)"
SSH="$HERE/../../tools/mxfs_sshpass.sh"
NODES=(192.168.1.80 192.168.1.81)
RES=mxfs

die() { echo "PVE_UPGRADE_FAIL: $*"; exit 1; }
on() { local t="$1" h="$2"; shift 2; timeout "$t" "$SSH" "$h" "$*" < /dev/null 2>&1 | grep -vE '^Warning:|^Unauthorized|^If you|^$'; return "${PIPESTATUS[0]}"; }
both() { local t="$1" n rc=0; shift; for n in "${NODES[@]}"; do echo "[$n] $*"; on "$t" "$n" "$*" | sed "s/^/[$n] /"; [ "${PIPESTATUS[0]}" = 0 ] || rc=1; done; return $rc; }
step() { echo "=== $(date -u +%H:%M:%S) $*"; }

[ -f "$DEB" ] || die "no package $DEB"

step "1. install $DEB on both (DKMS build; the running module is untouched)"
for n in "${NODES[@]}"; do
    timeout 120 "$SSH" "$n" SCP "$DEB" "/root/$(basename "$DEB")" < /dev/null > /dev/null 2>&1 || die "copy package to $n"
done
both 1800 "DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends /root/$(basename "$DEB") 2>&1 | tail -3; rm -f /root/$(basename "$DEB")" || die "package install"
both 30 "[ \"\$(dpkg-query -W -f='\${Version}' mxfs)\" = $VER ] && [ \"\$(modinfo -F version mxfs)\" = $VER ] && echo INSTALLED_OK" | tee /dev/stderr | grep -c "^\[[0-9.]*\] INSTALLED_OK$" | grep -qx 2 \
    || die "the package or its DKMS module is not $VER on both nodes"

step "2. unmount on both"
both 120 "for m in /mnt/shared /mnt/cmpbench; do mountpoint -q \$m && umount \$m; done; grep -c ' mxfs \| drbd0 ' /proc/mounts" | grep -E '^\[.*\] [0-9]+$' | grep -qv ' 0$' && die "something is still mounted"

step "3. both Secondary, then the resource down on both"
both 60 "drbdadm secondary $RES && drbdadm status $RES | head -1" || die "demote"
both 30 "drbdadm status $RES" | grep -q 'role:Primary' && die "a node is still Primary"
both 60 "drbdadm down $RES && echo DOWN_OK" || die "drbdadm down"

step "4. reload the module with DRBD down"
both 120 "systemctl stop mxfs-quorumd mxfs-drbd-guard; rmmod mxfs && modprobe mxfs && cat /sys/module/mxfs/version" || die "module reload"
both 30 "[ \"\$(cat /sys/module/mxfs/version)\" = $VER ] && echo LOADED_OK force_transport=\$(cat /sys/module/mxfs/parameters/force_transport)" | tee /dev/stderr | grep -c "^\[[0-9.]*\] LOADED_OK " | grep -qx 2 \
    || die "the loaded module is not $VER on both"
both 30 "systemctl start mxfs-drbd-guard mxfs-quorumd; systemctl is-active mxfs-drbd-guard mxfs-quorumd | tr '\n' ' '"

step "5. resource up on both, UpToDate, both Primary"
both 60 "drbdadm up $RES && echo UP_OK" || die "drbdadm up"
for i in $(seq 120); do
    s=$(on 30 "${NODES[0]}" "drbdadm status $RES")
    echo "$s" | grep -q 'replication:Established' && echo "$s" | grep -q 'peer-disk:UpToDate' \
        && echo "$s" | grep -q ' disk:UpToDate' && break
    sleep 5
done
echo "$s"
echo "$s" | grep -q 'peer-disk:UpToDate' || die "DRBD did not reach UpToDate/UpToDate in 10 minutes"
both 60 "drbdadm primary $RES && drbdadm status $RES | tr -s ' \n' ' '" || die "promote"
both 30 "drbdadm status $RES" | grep -c 'role:Primary' >/dev/null
step "PVE_UPGRADE_OK: both nodes run mxfs $VER, DRBD $RES dual-primary and connected"
