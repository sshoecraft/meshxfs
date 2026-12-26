#!/bin/bash
# node_evidence_mount.sh — mount the rig's evidence store at /mxfs/evidence on a node.
# Run ON the node, as root, after /src is mounted.
#
# The store lives on the rig host's data disk at /mxfs/evidence and is exported over NFS on its
# own.  Every node mounts it at that same path, so a harness names one path, /mxfs/evidence, on
# the host and on a node alike, and a capture written from a node lands on the host's data disk.
#
# The mount goes into /etc/fstab as a systemd automount, so it survives a reboot of the node and
# comes back on first access without a harness having to mount it again.  The server is the host
# this node mounts /src from (the lab subnet and the physical Proxmox pair reach the rig host by
# different addresses); MXFS_EVIDENCE_SERVER overrides it.
#
# Prints EVIDENCE_OK when the store is mounted and this node can write to it; otherwise
# EVIDENCE_FAIL with the reason, exit 1.  Idempotent.
set -u
MNT=/mxfs/evidence
UNIT=mxfs-evidence.automount

fail() { echo "EVIDENCE_FAIL: $*"; exit 1; }

[ "$(id -u)" = 0 ] || fail "run as root"
# Where /src is a systemd automount (the nested Proxmox hosts), findmnt prints two sources for it, the
# autofs placeholder 'systemd-1' and the NFS 'server:/src' behind it, or only 'systemd-1' before first
# access.  Taking the whole answer made the server 'systemd-1<newline>192.168.120.1': the fstab got a bare
# 'systemd-1' line and EVIDENCE_OK split across two lines, so a caller reading the last line saw no
# EVIDENCE_OK (lapq_pvd2, 2026-11-10).  So: touch /src to mount it, then take the one line naming a server.
timeout 30 stat -f /src/. >/dev/null 2>&1
src=$(findmnt -n -o SOURCE /src 2>/dev/null | grep -m1 ':')
SERVER=${MXFS_EVIDENCE_SERVER:-${src%%:*}}
[ -n "$SERVER" ] || SERVER=192.168.120.1
case "$SERVER" in *[[:space:]]*) fail "the server derived from /src's mount is not one address: '$SERVER'" ;; esac
OPTS="rw,vers=4.1,hard,timeo=600,retrans=2,tcp,_netdev,nofail,x-systemd.automount,x-systemd.mount-timeout=30"

mkdir -p "$MNT" || fail "mkdir $MNT"
if ! grep -qE "^[^#]*[[:space:]]$MNT[[:space:]]" /etc/fstab; then
    echo "$SERVER:$MNT $MNT nfs $OPTS 0 0" >> /etc/fstab || fail "cannot append to /etc/fstab"
    systemctl daemon-reload || fail "systemctl daemon-reload"
fi
timeout 30 systemctl start "$UNIT" || fail "cannot start $UNIT"

# First access triggers the NFS mount behind the automount point.
timeout 30 stat -f "$MNT" >/dev/null 2>&1 || fail "$MNT did not mount from $SERVER within 30s"
fstype=$(findmnt -n -o FSTYPE -T "$MNT/." 2>/dev/null | tail -1)
case "$fstype" in nfs|nfs4) ;; *) fail "$MNT is $fstype, not the NFS store from $SERVER" ;; esac

probe="$MNT/.write_probe.$(hostname -s)"
timeout 30 touch "$probe" || fail "$MNT is mounted but not writable from $(hostname -s)"
rm -f "$probe"
echo "EVIDENCE_OK server=$SERVER mount=$MNT"
