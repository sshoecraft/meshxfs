#!/bin/bash
# pve_offline_admin.sh — a module upgrade on a Proxmox pair, one host at a
# time, the way a user does it: the release packages installed, MXFS added as
# a Proxmox storage (the plugin mounts it on every host), then one host runs
# `mxfs_admin offline`, reloads the module and runs `mxfs_admin online` while
# the other serves VM-like loads on the same storage.
#
# On the nested Proxmox VMs of a platform's verification set (the lab file's
# `nodes <platform>=` line), never on the physical hosts:
#   1. a pool LUN for the set, and the platform's lab file written from it, as
#      tests/full_verify.sh does (pool_lab);
#   2. tests/packaged_round.sh: the packages from dist/<version>/ installed as
#      a user installs them, the LUN formatted and every check the platform's
#      round runs; it leaves the hosts unmounted;
#   3. the storage added with pvesm (type mxfs), and every host mounting it
#      through the plugin within MOUNT_S;
#   4. tests/offline_admin_test.sh <second host> <first host> modprobe.
# What a DRBD resource on the hosts does to step 4 is the test's to report:
# mxfs_admin offline refuses to clear a reload while a DRBD link is up.
#
# Usage: tests/pve_offline_admin.sh <platform> [version]
#   e.g. tests/pve_offline_admin.sh pve9
# Env: SKIP_ROUND=1 skips step 2 (packages already installed and the LUN
#      formatted by an earlier round on this allocation)
set -u
REPO=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
cd "$REPO" || exit 2
. "$REPO/tools/mxfs_lab.sh"
PLAT=${1:?usage: pve_offline_admin.sh <platform> [version]}
V=${2:-$(cat VERSION)}
SSH="$REPO/tools/mxfs_sshpass.sh"
STORE=offadm
MOUNT_S=60   # an idle 2-node TCP mount ~5 s, x2 plus the peer wait (tests/packaged_round.sh)
say() { echo "[$(date +%H:%M:%S)] $*"; }
die() { say "FAIL: $*"; exit 1; }
on() {  # <node> <cmd> [timeout]
    timeout "${3:-60}" "$SSH" "$(lab_addr "$1")" "$2" </dev/null 2>&1 | grep -avE '^Warning:|^Unauthorized|^If you|^$'
    return "${PIPESTATUS[0]}"
}

SET=$(lab_nodes "$PLAT") || die "no verification set for $PLAT in the lab file"
set -- $SET
[ "$#" = 2 ] || die "$PLAT's verification set is $# hosts ($SET); this runs on two"
A=$1; B=$2
case "$A" in pve*) ;; *) die "$PLAT is not a Proxmox platform ($SET)" ;; esac

tools/vm_pool.sh up $SET || die "$SET did not come up"
LAB="$HOME/.config/mxfslab/lab.$PLAT"
PORTAL=$(lab_need storage portal) || exit 2
LINE=$(tools/lun_pool.sh alloc --owner "$BASHPID" --what "pve_offline_admin $V $PLAT" $SET) || die "no pool LUN for $SET"
LUN=$(sed -n 's/.* dev=\([^ ]*\).*/\1/p' <<<"$LINE")
{ grep -E '^#|^addr|^dns|^qemu|^paths' "${MXFS_LAB:-$HOME/.config/mxfslab/lab}"
  echo "storage portal=$PORTAL target=$(sed -n 's/.* target=\([^ ]*\).*/\1/p' <<<"$LINE") lun=$LUN"
  echo "nodes $PLAT=$(echo $SET | tr ' ' ',')"; } > "$LAB"
export MXFS_LAB=$LAB
say "pool LUN for $SET: $LINE"

if [ "${SKIP_ROUND:-0}" != 1 ]; then
    CONFIG=2/net/mesh/direct tests/packaged_round.sh "$PLAT" "$V" || die "the packaged round failed (/mxfs/evidence/packaged_round/)"
fi

for n in $A $B; do
    say "  $n: $(on "$n" "echo mxfs=\$(dpkg-query -W -f='\${Version}' mxfs) plugin=\$(dpkg-query -W -f='\${Version}' pve-storage-mxfs) module=\$(cat /sys/module/mxfs/version 2>/dev/null) kernel=\$(uname -r); drbdadm status 2>/dev/null | tr -s ' \n' ' '" 30)"
done
# (not tee /dev/stderr: that reopens this script's log and truncates it)
out=$(on "$A" "pvesm status --storage $STORE >/dev/null 2>&1 && pvesm remove $STORE; pvesm add mxfs $STORE --blockdevice $LUN --path /mnt/pve/$STORE --shared 1 --content images; echo ADD_RC=\$?" 60)
echo "$out"
grep -q '^ADD_RC=0' <<<"$out" || die "pvesm add mxfs $STORE on $A failed"
for n in $A $B; do
    out=$(on "$n" "for i in \$(seq 1 $MOUNT_S); do grep -q ' /mnt/pve/$STORE mxfs ' /proc/mounts && { echo MOUNTED \$i; exit 0; }; pvesm status --storage $STORE >/dev/null 2>&1; sleep 1; done; echo NOT_MOUNTED" $((MOUNT_S + 20)))
    grep -q '^MOUNTED' <<<"$out" || die "the plugin did not mount $STORE on $n within ${MOUNT_S}s"
    say "  the plugin mounted $STORE on $n (${out#MOUNTED } s)"
done

tests/offline_admin_test.sh "$B" "$A" modprobe
rc=$?
on "$A" "pvesm remove $STORE; echo REMOVE_RC=\$?" 60 >/dev/null
for n in $A $B; do on "$n" "grep -q ' /mnt/pve/$STORE ' /proc/mounts && timeout 60 umount /mnt/pve/$STORE; echo" 70 >/dev/null; done
say "pve_offline_admin $PLAT: offline_admin_test rc=$rc; storage $STORE removed and unmounted"
exit "$rc"
