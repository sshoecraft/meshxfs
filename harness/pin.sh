#!/bin/bash
# pin.sh — keep a bench's guests and the storage path under them on the storage's NUMA node.
#
# Unpinned, a guest's vCPUs, its QEMU emulator and vhost-net threads, and SCST's vdisk threads
# for the LUN wander over all 56 CPUs of both sockets, while the drive's controller (sda and the
# NVMe alike) hangs off node 0.  Whether that is a source of run-to-run variance is what the
# platform qualification measures (platform_qual.sh lun); this is the switch it measures.
#
#   bench/cmpbench/pin.sh apply <scstdev> <vm>...   pin as below
#   bench/cmpbench/pin.sh undo  <scstdev> <vm>...   every one of them back to all CPUs
#   bench/cmpbench/pin.sh show  <scstdev> <vm>...   where each one is allowed to run now
#
# The guests' memory is bound to node 0 in their definitions (it has to be in place at boot);
# apply refuses a guest whose memory is not.
#
# Layout on node 0 (physical cores 0-13; their hyperthread siblings 28-41 are left alone so no
# pinned thread shares a core with another): core 0 stays for the host; each vCPU gets a core of
# its own from core 2 up; every VM's emulator and vhost threads share the next two cores; of the
# cores left, the first half takes the LUN's vdisk threads and the second half SCST's iSCSI
# receive/transmit pool (iscsird*, iscsiwr*).  That pool serves every SCST target on clyde, the
# rig's pool LUNs included, which is one more reason a clyde bench has clyde to itself; `undo`
# gives it back all CPUs.  Unpinned, the pool ran on the far socket and moved between CPUs
# second to second (tests/iscsi_path_cpu_probe.sh).  SCST's scstd threads are per-CPU.

set -u
ACTION="${1:-}"; SCSTDEV="${2:-}"; shift 2 2>/dev/null
VMS=("$@")
case "$ACTION" in apply|undo|show) ;; *) echo "usage: pin.sh apply|undo|show <scstdev> <vm>..."; exit 2 ;; esac
[ -n "$SCSTDEV" ] && [ "${#VMS[@]}" -gt 0 ] || { echo "usage: pin.sh apply|undo|show <scstdev> <vm>..."; exit 2; }
VIRSH="virsh -c qemu:///system"
ALL="0-$(( $(nproc --all) - 1 ))"
fail() { echo "PIN_FAIL: $*"; exit 1; }

qemu_pid() { sudo -n cat "/run/libvirt/qemu/$1.pid" 2>/dev/null; }
# threads by comm: /proc/<pid>/comm is safe to read on this host (cmdline is not)
by_comm() {  # <prefix> -> pids whose comm starts with it
    local f c
    for f in /proc/[0-9]*/comm; do
        c=$(cat "$f" 2>/dev/null) || continue
        case "$c" in "$1"*) basename "$(dirname "$f")" ;; esac
    done
}
# vhost-net's workers are threads of the QEMU process itself (vhost_task), so they are found
# among its tasks, not among the processes: a scan of /proc/<pid> alone never sees them.
vhost_pids() {
    local q t
    q=$(qemu_pid "$1"); [ -n "$q" ] || return 0
    for t in /proc/"$q"/task/*; do
        case "$(cat "$t/comm" 2>/dev/null)" in "vhost-$q"*) basename "$t" ;; esac
    done
}
dev_pids() { by_comm "$SCSTDEV"; }
iscsi_pids() { by_comm iscsird; by_comm iscsiwr; }
vcpus() { $VIRSH vcpucount "$1" --live --active 2>/dev/null; }
# pin <cpus> <pid> <what>: a thread listed a moment ago may have exited since (a rejoin's iSCSI
# login replaces the device's per-session threads: "failed to get pid 1047551's affinity: No such
# process" failed a 4-node power cut's rejoin).  One that is gone has nothing left to pin; any
# other failure is still a failure.
pin() {
    sudo -n taskset -pc "$1" "$2" > /dev/null 2>&1 && return 0
    [ -d "/proc/$2" ] || return 0
    fail "taskset $3 $2"
}

case "$ACTION" in
show)
    for vm in "${VMS[@]}"; do
        echo "== $vm"
        $VIRSH vcpupin "$vm" 2>&1 | awk 'NR>2 && NF'
        echo "emulator: $($VIRSH emulatorpin "$vm" 2>&1 | awk 'NR>2 && NF {print $2}')"
        for p in $(vhost_pids "$vm"); do echo "vhost $p: $(sudo -n taskset -pc "$p" 2>&1 | sed 's/.*: //')"; done
    done
    for p in $(dev_pids); do echo "$SCSTDEV $p ($(cat /proc/$p/comm)): $(sudo -n taskset -pc "$p" 2>&1 | sed 's/.*: //')"; done
    echo "iscsi rd/wr pool: $(for p in $(iscsi_pids); do sudo -n taskset -pc "$p" 2>&1 | sed 's/.*: //'; done | sort | uniq -c | tr -s ' ' | tr '\n' ';')"
    ;;
undo)
    for vm in "${VMS[@]}"; do
        # a VM already off has nothing pinned; the shared iSCSI pool below must still be released
        [ -n "$(qemu_pid "$vm")" ] || continue
        for ((v = 0; v < $(vcpus "$vm"); v++)); do $VIRSH vcpupin "$vm" "$v" "$ALL" --live > /dev/null || fail "vcpupin $vm $v"; done
        $VIRSH emulatorpin "$vm" "$ALL" --live > /dev/null || fail "emulatorpin $vm"
        for p in $(vhost_pids "$vm"); do pin "$ALL" "$p" vhost; done
    done
    for p in $(dev_pids); do pin "$ALL" "$p" "$SCSTDEV"; done
    for p in $(iscsi_pids); do pin "$ALL" "$p" iscsi; done
    echo "PIN_UNDONE"
    ;;
apply)
    # A guest's NUMA node is where its definition binds its memory (numatune strict).  Node 0
    # carries the drive's controller and SCST, so the storage path's threads stay there; a row
    # of more guests than node 0 has cores for (4 nodes: 12 vCPU cores, and node 0 has 12 with
    # nothing left for the storage path) puts the rest on node 1, each with its memory there,
    # its vCPUs on node 1 (below).  A row whose guests are all on node 0 is laid out exactly as
    # before.
    N0=(); N1=()
    for vm in "${VMS[@]}"; do
        [ -n "$(qemu_pid "$vm")" ] || fail "$vm is not running"
        # Its memory must be on its node from boot (numatune strict, immediate allocation in its
        # definition: harness/vmxml/).  Unbound, test11 booted with 400 MiB on node 1 and
        # automatic NUMA balancing moved 10,881 pages during one integrity copy (7.6 s against
        # 5.9 s): pinning alone cannot fix where memory already is.
        case "$($VIRSH numatune "$vm" 2>/dev/null | awk '$1=="numa_mode" {m=$3} $1=="numa_nodeset" {n=$3} END {print m "/" n}')" in
            strict/0) N0+=("$vm") ;;
            strict/1) N1+=("$vm") ;;
            *) fail "$vm's memory is not bound to one NUMA node (virsh numatune $vm --mode strict --nodeset 0 --config, then boot it)" ;;
        esac
    done
    [ "${#N0[@]}" -gt 0 ] || fail "no guest on node 0"
    core=2
    for vm in "${N0[@]}"; do
        n=$(vcpus "$vm"); [ -n "$n" ] || fail "vcpucount $vm"
        for ((v = 0; v < n; v++)); do
            [ "$core" -le 13 ] || fail "node 0 has no core left for $vm vCPU $v"
            $VIRSH vcpupin "$vm" "$v" "$core" --live > /dev/null || fail "vcpupin $vm $v $core"
            core=$((core + 1))
        done
    done
    vset="2-$((core - 1))"
    io="$core-$((core + 1))"; core=$((core + 2))
    [ "$core" -le 13 ] || fail "node 0 has no cores left for the LUN's threads"
    for vm in "${N0[@]}"; do
        $VIRSH emulatorpin "$vm" "$io" --live > /dev/null || fail "emulatorpin $vm $io"
        for p in $(vhost_pids "$vm"); do pin "$io" "$p" vhost; done
    done
    left=$((14 - core)); [ "$left" -ge 2 ] || fail "node 0 has no cores left for the LUN's and iSCSI's threads"
    devset="$core-$((core + left / 2 - 1))"; iscsiset="$((core + left / 2))-13"
    pids=$(dev_pids); [ -n "$pids" ] || fail "no $SCSTDEV threads"
    for p in $pids; do pin "$devset" "$p" "$SCSTDEV"; done
    pids=$(iscsi_pids); [ -n "$pids" ] || fail "no iscsird/iscsiwr threads"
    for p in $pids; do pin "$iscsiset" "$p" iscsi; done
    node1=""
    if [ "${#N1[@]}" -gt 0 ]; then
        # Node 1's guests: their emulator and vhost threads on its last two cores (26-27), their
        # vCPUs on its other physical cores from 15 up, one each, then on those cores'
        # hyperthread siblings from 43 up once the cores run out (an 8-node row puts six guests
        # here: 18 vCPUs on 11 cores and 7 siblings).  A row that fits on the cores never touches
        # a sibling.
        io1="26-27"
        cpus1=($(seq 15 25) $(seq 43 55))
        k=0
        for vm in "${N1[@]}"; do
            n=$(vcpus "$vm"); [ -n "$n" ] || fail "vcpucount $vm"
            for ((v = 0; v < n; v++)); do
                [ "$k" -lt "${#cpus1[@]}" ] || fail "node 1 has no CPU left for $vm vCPU $v"
                $VIRSH vcpupin "$vm" "$v" "${cpus1[$k]}" --live > /dev/null || fail "vcpupin $vm $v ${cpus1[$k]}"
                k=$((k + 1))
            done
        done
        last=${cpus1[$((k - 1))]}
        if [ "$last" -le 25 ]; then vset1="15-$last"; else vset1="15-25,43-$last"; fi
        for vm in "${N1[@]}"; do
            $VIRSH emulatorpin "$vm" "$io1" --live > /dev/null || fail "emulatorpin $vm $io1"
            for p in $(vhost_pids "$vm"); do pin "$io1" "$p" vhost; done
        done
        node1=" node1=[${N1[*]}] vcpus1=$vset1 io1=$io1 mem1=node1"
    fi
    echo "PIN_APPLIED vcpus=$vset io=$io $SCSTDEV=$devset iscsi=$iscsiset mem=node0$node1"
    ;;
esac
