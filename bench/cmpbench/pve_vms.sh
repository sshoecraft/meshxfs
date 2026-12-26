#!/bin/bash
# The physical pair's MeshXFS datastore `vms` (the QNAP LUN) around the pair's
# benchmark rows, which format that LUN for every row.
#
#   bench/cmpbench/pve_vms.sh offline   mxfs_admin offline on pve1, then pve2:
#                                       the plugin and the boot service leave
#                                       it alone until online
#   bench/cmpbench/pve_vms.sh online    log back in to the QNAP target, format
#                                       MeshXFS fresh (the rows left another
#                                       filesystem on it), mxfs_admin online
#                                       on both, and check `pvesm status`
#
# Exit 0 iff every step held on both nodes.
# Env: CMPBENCH_NODES (default 192.168.1.80,192.168.1.81)

set -u
CB="$(cd "$(dirname "$(readlink -f "$0")")" && pwd)"
REPO="$(cd "$CB/../.." && pwd)"
SSH="$REPO/tools/mxfs_sshpass.sh"
IFS=, read -r -a NODES <<<"${CMPBENCH_NODES:-192.168.1.80,192.168.1.81}"
DEV=/dev/disk/by-id/wwn-0x6e843b6b9e0e81bdb8e4d4dfddbf30dc
TGT=iqn.2004-04.com.qnap:ts-231p:iscsi.target-0.06b0e4
PORTAL=192.168.1.8
# mxfs_admin's own bounds: offline's unmount 170 s; online's modprobe 60 s and
# mount 300 s.  mkfs of the LUN takes seconds.
OFF_S=190
ON_S=380
r() { timeout "$1" "$SSH" "$2" "$3" < /dev/null 2>&1 | grep -av -E '^Warning:|Unauthorized|authorized user|^If you|^$'; }
die() { echo "pve_vms: $*"; exit 1; }

case "${1:-}" in
offline)
    for h in "${NODES[@]}"; do
        out=$(r $OFF_S "$h" "mxfs_admin offline $DEV 2>&1; echo ADMIN_RC=\$?; echo MARKERS \$(ls /var/lib/mxfs/offline 2>/dev/null | wc -l)")
        echo "$h: $(echo "$out" | tr '\n' ' ')"
        grep -q '^ADMIN_RC=0$' <<<"$out" && grep -q '^MARKERS 1$' <<<"$out" || die "offline failed on $h"
    done ;;
online)
    for h in "${NODES[@]}"; do
        out=$(r 90 "$h" "iscsiadm -m session 2>/dev/null | grep -q '$TGT' || { iscsiadm -m discovery -t st -p $PORTAL >/dev/null 2>&1; iscsiadm -m node -T $TGT -p $PORTAL --login 2>&1 | tail -1; }; for i in \$(seq 1 20); do [ -b $DEV ] && break; sleep 1; done; [ -b $DEV ] && echo DEV_OK; grep -E ' (mxfs|xfs|ocfs2|gfs2) ' /proc/mounts | grep -c \$(readlink -f $DEV)")
        echo "$h: $(echo "$out" | tr '\n' ' ')"
        grep -q '^DEV_OK$' <<<"$out" || die "$DEV did not appear on $h"
        [ "$(tail -1 <<<"$out")" = 0 ] || die "$DEV is still mounted on $h"
    done
    out=$(r 120 "${NODES[0]}" "mkfs.mxfs -f $DEV 2>&1 | tail -2; echo MKFS_RC=\${PIPESTATUS[0]}")
    echo "${NODES[0]} mkfs: $(echo "$out" | tr '\n' ' ')"
    grep -q '^MKFS_RC=0$' <<<"$out" || die "mkfs.mxfs failed"
    for h in "${NODES[@]}"; do
        out=$(r $ON_S "$h" "mxfs_admin online $DEV 2>&1; echo ADMIN_RC=\$?")
        echo "$h: $(echo "$out" | tr '\n' ' ')"
        grep -q '^ADMIN_RC=0$' <<<"$out" || die "online failed on $h"
    done
    for h in "${NODES[@]}"; do
        out=$(r 30 "$h" "pvesm status --storage vms 2>/dev/null | tail -1; echo MARKERS \$(ls /var/lib/mxfs/offline 2>/dev/null | wc -l)")
        echo "$h: $(echo "$out" | tr '\n' ' ')"
        grep -q ' active ' <<<"$out" && grep -q '^MARKERS 0$' <<<"$out" || die "vms is not active on $h"
    done ;;
*)
    echo "usage: pve_vms.sh offline|online"; exit 2 ;;
esac
echo "pve_vms: $1 ok"
