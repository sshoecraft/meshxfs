#!/bin/bash
# hoststate.sh — what the host is doing with each bench guest's memory right now, one line per
# guest per kind, for config.txt (once per row) and host.txt (before and after every run).
#
#   bench/cmpbench/hoststate.sh <tag> <vm>...
#
#   HOSTMEM <tag> <vm> anon_mib=<n> anon_thp_mib=<n> thp_pct=<p>
#       how much of the guest's RAM the host backs with 2 MiB pages (the VM's cgroup
#       memory.stat): decided when the guest boots, by how fragmented node 0's memory is then;
#       khugepaged may collapse more of it later.
#   KVM <tag> <vm> pages_4k=<n> pages_2m=<n> pages_1g=<n> nx_lpage_splits=<n> exits=<n> ...
#       how KVM maps the guest's memory in the EPT now, and its exit and halt counters
#       (bench/cmpbench/kvmstat.py once): a 2 MiB host page reaches the guest as one 2 MiB EPT
#       mapping, or as 512 4 KiB ones when the guest has executed from it while KVM's
#       iTLB-multihit mitigation (kvm.nx_huge_pages) is on.
#
# Reads only the VMs' cgroup files and KVM's debugfs; no process's /proc files beyond its
# cgroup path (which takes no mmap_lock).
set -u
TAG="${1:?usage: hoststate.sh <tag> <vm>...}"; shift
CB="$(cd "$(dirname "$(readlink -f "$0")")" && pwd)"
kvm=$(sudo -n python3 "$CB/kvmstat.py" once 2>/dev/null)
for vm in "$@"; do
    q=$(sudo -n cat "/run/libvirt/qemu/$vm.pid" 2>/dev/null)
    cg=$(sed -n 's#^0::##p' "/proc/$q/cgroup" 2>/dev/null | sed 's#/libvirt.*##')
    echo "HOSTMEM $TAG $vm $(awk '$1 == "anon" {a = $2} $1 == "anon_thp" {t = $2} END {printf "anon_mib=%d anon_thp_mib=%d thp_pct=%.1f", a / 1048576, t / 1048576, a ? 100 * t / a : 0}' "/sys/fs/cgroup$cg/memory.stat" 2>/dev/null)"
    echo "KVM $TAG $(awk -v vm="$vm" '$2 == vm {$1 = ""; sub(/^ /, ""); print; exit}' <<<"$kvm")"
done
