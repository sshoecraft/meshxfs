#!/bin/bash
# tests/guest_root_io_sampler.sh <out> <interval_s> <duration_s> [stopfile]
#
# Runs ON a rig guest; tests/guest_root_io_lap.sh ships it to /root and starts it.  For
# D-8NETMESH-SUSTAINED-IO-GUEST-ROOT-JBD2-BLOCKED-30S-WITH-THE-HOST-NVME-IDLE: the guest's root
# journal thread (jbd2 on the root LV) has waited more than 30 s on a journal buffer write to its
# virtio disk during sustained_io, and nothing recorded whether that write sat in the guest or was
# held below it.  This samples, once an interval, the guest's side of that write:
#   S <epoch.ns> <uptime> disk=[<the root disk's /sys/block/<d>/stat, 17 fields>]
#     disk_if=[<reads writes in flight>] root=[<the root dm device's stat>] root_if=[...]
#     mem=[Dirty_kB Writeback_kB] jbd2=[<state> <wchan>]
# The root device is found, not assumed: the dm device under / (findmnt), the disk under it (its
# slaves), and the jbd2 thread named for it, found from /proc/*/comm (never cmdline).  One GRS_START
# line names them, with the console log level and the hung-task timeout; GRS_END closes the file.
# It stops at the duration or when the stop file appears, whichever comes first.
#
# Latency probes (sustained-io-rig-sda-scheduling: the rig's own floor, measured with and without
# MeshXFS), each a background loop of its own writing <out>.probe, so a probe that stalls never stops
# the sampler above and a 30 s stall shows as one line with a 30 s latency:
#   GRS_ROOT_PROBE=1      every interval, a new 4 KiB file on the root filesystem written and fsynced
#                         (a journal commit, the path the root jbd2 thread stalled on), the previous
#                         one removed:  PR <epoch.ns of the start> root_us=<microseconds>
#   GRS_LUN_PROBE_DEV=<dev> GRS_LUN_PROBE_OFF_MIB=<offset>
#                         every interval, one 4 KiB O_DIRECT|O_DSYNC write to the raw device at that
#                         offset (the raw arm only: a device with a filesystem on it is never written):
#                         PL <epoch.ns of the start> lun_us=<microseconds>
set -u
OUT=${1:?the output file}
INT=${2:-1}
DUR=${3:-300}
STOP=${4:-}
src=$(findmnt -n -o SOURCE / 2>/dev/null)
rdev=$(basename "$(readlink -f "$src" 2>/dev/null)" 2>/dev/null)
[ -n "$rdev" ] && [ -e "/sys/block/$rdev/stat" ] || rdev=-
disk=-
if [ "$rdev" != - ]; then
    for s in /sys/block/"$rdev"/slaves/*; do
        [ -e "$s" ] || continue
        p=$(basename "$s")
        # a partition's parent is its sysfs directory's parent; a whole disk is itself
        if [ -e "/sys/class/block/$p/partition" ]; then
            disk=$(basename "$(dirname "$(readlink -f "/sys/class/block/$p")")")
        else
            disk=$p
        fi
        break
    done
fi
[ "$disk" != - ] || { [ -e /sys/block/vda/stat ] && disk=vda; }
jpid=-
if [ "$rdev" != - ]; then
    for c in /proc/[0-9]*/comm; do
        read -r name < "$c" 2>/dev/null || continue
        case $name in
            "jbd2/$rdev-"*) jpid=${c#/proc/}; jpid=${jpid%/comm}; break ;;
        esac
    done
fi
rd() { [ -r "$1" ] && tr -s ' ' < "$1" | sed 's/^ //; s/ $//' || echo -; }
memline() { awk '/^Dirty:/ {d=$2} /^Writeback:/ {w=$2} END {print d+0, w+0}' /proc/meminfo; }
jline() {
    [ "$jpid" != - ] || { echo "- -"; return; }
    local st wc
    st=$(awk '{print $3}' "/proc/$jpid/stat" 2>/dev/null)
    wc=$(cat "/proc/$jpid/wchan" 2>/dev/null)
    echo "${st:--} ${wc:--}"
}
probe_end=$(( $(date +%s) + DUR ))
probing() { [ "$(date +%s)" -lt "$probe_end" ] && { [ -z "$STOP" ] || [ ! -e "$STOP" ]; }; }
if [ "${GRS_ROOT_PROBE:-0}" = 1 ]; then
    (
        i=0
        while probing; do
            t0=$(date +%s%N)
            dd if=/dev/zero of=/root/grs_probe.$i bs=4k count=1 conv=fsync 2>/dev/null
            t1=$(date +%s%N)
            rm -f /root/grs_probe.$((i - 1))
            echo "PR ${t0:0:10}.${t0:10} root_us=$(( (t1 - t0) / 1000 ))"
            i=$((i + 1))
            sleep "$INT"
        done
        rm -f /root/grs_probe.*
        echo "PR_END probes=$i"
    ) >> "$OUT.probe" 2>&1 &
fi
if [ -n "${GRS_LUN_PROBE_DEV:-}" ] && [ -b "${GRS_LUN_PROBE_DEV}" ]; then
    (
        i=0
        seek=$(( ${GRS_LUN_PROBE_OFF_MIB:-4096} * 256 ))
        while probing; do
            t0=$(date +%s%N)
            dd if=/dev/zero of="$GRS_LUN_PROBE_DEV" bs=4k count=1 seek="$seek" oflag=direct,dsync 2>/dev/null
            t1=$(date +%s%N)
            echo "PL ${t0:0:10}.${t0:10} lun_us=$(( (t1 - t0) / 1000 ))"
            i=$((i + 1))
            sleep "$INT"
        done
        echo "PL_END probes=$i dev=$GRS_LUN_PROBE_DEV off_mib=${GRS_LUN_PROBE_OFF_MIB:-4096}"
    ) >> "$OUT.probe" 2>&1 &
fi
{
    echo "GRS_START host=$(hostname) root_src=${src:--} root_dev=$rdev disk=$disk jbd2_pid=$jpid" \
         "printk=[$(tr -s '\t ' ' ' < /proc/sys/kernel/printk)]" \
         "hung_task_timeout_s=$(cat /proc/sys/kernel/hung_task_timeout_secs 2>/dev/null || echo -)" \
         "epoch=$(date +%s.%N) uptime=$(cut -d' ' -f1 /proc/uptime) interval_s=$INT duration_s=$DUR"
    end=$(( $(date +%s) + DUR ))
    n=0
    while [ "$(date +%s)" -lt "$end" ]; do
        [ -n "$STOP" ] && [ -e "$STOP" ] && break
        echo "S $(date +%s.%N) $(cut -d' ' -f1 /proc/uptime)" \
             "disk=[$(rd "/sys/block/$disk/stat")] disk_if=[$(rd "/sys/block/$disk/inflight")]" \
             "root=[$(rd "/sys/block/$rdev/stat")] root_if=[$(rd "/sys/block/$rdev/inflight")]" \
             "mem=[$(memline)] jbd2=[$(jline)]"
        n=$((n + 1))
        sleep "$INT"
    done
    echo "GRS_END samples=$n epoch=$(date +%s.%N) uptime=$(cut -d' ' -f1 /proc/uptime)"
} >> "$OUT" 2>&1
