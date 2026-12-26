#!/bin/bash
# Samples, once a second on clyde, what the host does to a running guest's memory behind its back:
# KSM's merge counters and each named guest's QEMU fault counts.  A host fault on guest RAM (a
# KSM copy-on-write break, a THP collapse or split) runs in the vCPU thread and the guest
# accounts it as its own system time, so a guest workload's sys time can move with no change
# inside the guest.  Reads /proc/<pid>/stat and status only: never maps, smaps or cmdline, which
# take the process's mmap_lock.
#
#   tests/guest_host_fault_probe.sh <out-file> <seconds> <guest>...
#
# One line per sample:
#   <epoch> ksm_sharing=<n> ksm_shared=<n> ksm_scans=<n> thp_collapsed=<n> numa_hint_faults=<n>
#     numa_pages_migrated=<n> <guest>=<minflt>/<majflt>/<rss_kib>/N0:<MiB>M/N1:<MiB>M ...
# A guest that is not running shows as <guest>=-.

set -u
OUT="$1"; DUR="$2"; shift 2
GUESTS=("$@")
K=/sys/kernel/mm/ksm
end=$(( $(date +%s) + DUR ))
while [ "$(date +%s)" -lt "$end" ]; do
    line="$(date +%s.%N) ksm_sharing=$(cat $K/pages_sharing) ksm_shared=$(cat $K/pages_shared) ksm_scans=$(cat $K/full_scans)"
    line="$line thp_collapsed=$(cat /sys/kernel/mm/transparent_hugepage/khugepaged/pages_collapsed)"
    # automatic NUMA balancing, host-wide: sampling faults and the pages it moved
    line="$line $(awk '$1=="numa_hint_faults" || $1=="numa_pages_migrated" {printf "%s=%s ", $1, $2}' /proc/vmstat)"
    for g in "${GUESTS[@]}"; do
        pid=$(sudo -n cat "/run/libvirt/qemu/$g.pid" 2>/dev/null)
        if [ -n "$pid" ] && [ -r "/proc/$pid/stat" ]; then
            # fields after the ")" of comm: minflt is the 8th, majflt the 10th
            read -r -a f <<<"$(sed 's/.*) //' "/proc/$pid/stat")"
            rss=$(awk '/^VmRSS:/ {print $2}' "/proc/$pid/status")
            # the guest's anonymous memory on each host NUMA node, from its cgroup
            nodes=$(cat /sys/fs/cgroup/machine.slice/machine-qemu*"$g".scope/memory.numa_stat 2>/dev/null \
                | awk '$1=="anon" {for (i=2; i<=NF; i++) {split($i, a, "="); printf "/%s:%dM", a[1], a[2]/1048576}}')
            line="$line $g=${f[7]}/${f[9]}/$rss$nodes"
        else
            line="$line $g=-"
        fi
    done
    echo "$line" >> "$OUT"
    sleep 1
done
