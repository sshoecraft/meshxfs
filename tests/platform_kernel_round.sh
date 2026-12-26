#!/bin/bash
# platform_kernel_round.sh — a Proxmox platform's packaged rounds on one kernel no release claims yet,
# outside tests/full_verify.sh and its graded logs (a kernel is tried here before it is claimed).
#
#   tests/platform_kernel_round.sh <platform> <kernel> [configuration...]
#     e.g. tests/platform_kernel_round.sh pve92 7.3.9-1-pve 2/net/mesh/direct 2/disk/caw/direct
#
# As full_verify.sh does for a claimed kernel: the platform's first two nodes held in the VM pool and
# started, a LUN borrowed from the pool, a lab file of its own (never the one full_verify writes), then
# tests/packaged_round.sh with KERNEL=<kernel> for each configuration (default: the two above), which
# installs the kernel, pins it, boots into it and unpins it at the end.  Afterwards the nodes are booted
# back into their own kernel and the kernel tried here is purged with its headers: left installed, every
# later package install on the set would build the module for it too, inside the claimed rounds' budgets.
#
# Prints "KERNEL_ROUND <configuration> rc=<n>" per round and last "KERNEL_ROUNDS PASS|FAIL".  Each
# round's own evidence is the /mxfs/evidence/packaged_round/ directory its log names.
set -u
PLAT=${1:?platform} K=${2:?kernel release}
shift 2
[ $# -gt 0 ] || set -- 2/net/mesh/direct 2/disk/caw/direct
case $PLAT in pve*) ;; *) echo "only a Proxmox platform's round takes KERNEL=" >&2; exit 2 ;; esac
cd "$(dirname "$(readlink -f "$0")")/.." || exit 2
V=$(cat VERSION)
. tools/mxfs_lab.sh
. tests/lib/runlock.sh
SSH=tools/mxfs_sshpass.sh
read -r -a SET <<<"$(lab_nodes "$PLAT" | tr ' ' '\n' | awk 'NF' | head -2 | tr '\n' ' ')"
[ ${#SET[@]} = 2 ] || { echo "$PLAT: no set of two nodes in the lab file" >&2; exit 2; }
vmhold_take "platform_kernel_round $PLAT $K" "${SET[@]}" || exit 2
tools/vm_pool.sh up "${SET[@]}" || exit 2
( setsid tools/vm_pool.sh release --after $$ --grace 0 "${SET[@]}" </dev/null >/dev/null 2>&1 & )
W=$(mktemp -d) || exit 2
trap 'rm -rf -- "$W"' EXIT
portal=$(lab_need storage portal) || exit 2
line=$(tools/lun_pool.sh alloc --owner $$ --what "kernel_round $PLAT $K" "${SET[@]}") || exit 2
{ grep -E '^#|^addr|^dns|^qemu|^paths' "$MXFS_LAB"
  echo "storage portal=$portal target=$(sed -n 's/.* target=\([^ ]*\).*/\1/p' <<<"$line") lun=$(sed -n 's/.* dev=\([^ ]*\).*/\1/p' <<<"$line")"
  echo "nodes $PLAT=${SET[0]},${SET[1]}"; } > "$W/lab"
# This release's module package goes on before the kernel.  A kernel package builds every DKMS module as
# it installs, and one that fails leaves the kernel unconfigured, with no initramfs: a node carrying a
# MeshXFS too old for the kernel then boots into "Unable to mount root fs" (pve92-1, 2026-12-21, 7.3.9).
# On a node already in that state this install also finishes the kernel's.  PREP_S: the module's build
# (660 s, packaged_round.sh INSTALL_S) for each of the node's kernels is apt's own work here, so one bound.
DEB=mxfs_${V}_amd64.deb
for n in "${SET[@]}"; do
    (
        h=$(lab_addr "$n")
        timeout 60 "$SSH" "$h" SCP "dist/$V/$DEB" /root/ >/dev/null 2>&1
        timeout 660 "$SSH" "$h" "export DEBIAN_FRONTEND=noninteractive; { apt-get update; apt-get install -y --reinstall --allow-downgrades /root/$DEB; } >/root/kernel_round_prep.log 2>&1; echo rc=\$? unconfigured=\$(dpkg -l | grep -c '^i[^i]') initrd=\$(ls /boot | grep -c 'initrd.img-$K')" 2>/dev/null | grep rc= | sed "s/^/KERNEL_PREP $n /"
    ) &
done
wait
bad=0
for cfg in "$@"; do
    MXFS_LAB="$W/lab" KERNEL="$K" CONFIG="$cfg" tests/packaged_round.sh "$PLAT" "$V"
    rc=$?
    echo "KERNEL_ROUND $cfg rc=$rc"
    [ $rc = 0 ] || bad=1
done
# back to the set's own kernel, then the tried one off, both nodes at once
for n in "${SET[@]}"; do
    (
        h=$(lab_addr "$n")
        timeout 60 "$SSH" "$h" "proxmox-boot-tool kernel unpin >/dev/null 2>&1; systemctl reboot" >/dev/null 2>&1
        sleep 20
        for i in $(seq 40); do
            r=$(timeout 10 "$SSH" "$h" 'uname -r' 2>/dev/null | tail -1)
            [ -n "$r" ] && break
            sleep 5
        done
        if [ "$r" = "$K" ]; then      # no pin, and the newest kernel boots: the set's own, once
            timeout 60 "$SSH" "$h" "o=\$(proxmox-boot-tool kernel list | grep -E '^[0-9]' | grep -vx '$K' | sort -V | tail -1); proxmox-boot-tool kernel pin \$o --next-boot && systemctl reboot" >/dev/null 2>&1
            sleep 20
            for i in $(seq 40); do
                r=$(timeout 10 "$SSH" "$h" 'uname -r' 2>/dev/null | tail -1)
                [ -n "$r" ] && [ "$r" != "$K" ] && break
                sleep 5
            done
        fi
        [ -n "$r" ] && [ "$r" != "$K" ] || { echo "KERNEL_PURGE $n FAILED: runs '${r:-nothing}'"; exit 1; }
        timeout 200 "$SSH" "$h" "DEBIAN_FRONTEND=noninteractive apt-get purge -y proxmox-kernel-$K-signed proxmox-headers-$K >/root/kernel_purge.log 2>&1; echo purge_rc=\$? kernels=\$(ls /lib/modules | paste -sd,)" 2>/dev/null | grep purge_rc | sed "s/^/KERNEL_PURGE $n runs=$r /"
    ) &
done
wait
[ $bad = 0 ] && echo "KERNEL_ROUNDS PASS $PLAT $K" || echo "KERNEL_ROUNDS FAIL $PLAT $K"
exit $bad
