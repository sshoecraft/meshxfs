#!/bin/bash
# storage_vcpu.sh — give a bench guest's storage NIC a vCPU of its own.  Run ON the node.
#
#   storage_vcpu.sh <storage-net-prefix> <vcpu>      e.g. storage_vcpu.sh 192.168.121. 2
#
# The NIC that carries the iSCSI LUN takes every receive interrupt on one vCPU.  A workload the
# guest scheduler puts on that same vCPU serializes with the iSCSI receive path, so its rate
# depended on where the scheduler happened to put it: 4 KiB random write through the LUN ran
# 29.9k IOPS on the interrupt vCPU, 48.6k on the other, and swung between the two second by
# second when left alone (bench/cmpbench/platform_qual.sh lun, 2026-10-30).  So the NIC's
# receive and transmit interrupts go to <vcpu>, and every process slice (user, system, init)
# is held to vCPUs 0..<vcpu>-1.  Kernel work for the storage path still runs where it lands.
# With it, the same job ran 50.7k-51.4k IOPS across five runs (1.4%).
#
# Runtime settings only: a reboot clears them, so whoever boots the node runs this again.
# Prints: STORAGE_VCPU dev=<nic> vio=<virtio dev> irqs=<irq>:<cpus>... user=<cpus> system=<cpus>

set -eu
NET="${1:?storage network prefix}"; SV="${2:?vcpu}"
[ "$(nproc --all)" -gt "$SV" ] || { echo "STORAGE_VCPU_FAIL: $(nproc --all) vCPUs, vCPU $SV needs at least $((SV + 1))"; exit 1; }
dev=$(ip -o -4 addr show | awk -v n=" inet $NET" 'index($0, n) {print $2; exit}')
[ -n "$dev" ] || { echo "STORAGE_VCPU_FAIL: no interface on $NET"; exit 1; }
vio=$(basename "$(readlink -f "/sys/class/net/$dev/device")")
irqs=$(grep -E " $vio-(input|output)" /proc/interrupts | cut -d: -f1 | tr -d ' ')
[ -n "$irqs" ] || { echo "STORAGE_VCPU_FAIL: no interrupts for $dev ($vio)"; exit 1; }
for i in $irqs; do echo "$SV" > "/proc/irq/$i/smp_affinity_list"; done
for s in user.slice system.slice init.scope; do
    systemctl set-property --runtime "$s" AllowedCPUs="0-$((SV - 1))"
done
echo "STORAGE_VCPU dev=$dev vio=$vio irqs=$(for i in $irqs; do echo -n "$i:$(cat /proc/irq/$i/smp_affinity_list) "; done)user=$(cat /sys/fs/cgroup/user.slice/cpuset.cpus.effective) system=$(cat /sys/fs/cgroup/system.slice/cpuset.cpus.effective)"
