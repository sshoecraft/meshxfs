#!/bin/bash
# tests/guest_root_io_host_sampler.sh <out> <interval_s> <duration_s> <stopfile> <host-disk> <domain>...
#
# Runs on the lab host beside tests/guest_root_io_sampler.sh in every guest, for
# D-8NETMESH-SUSTAINED-IO-GUEST-ROOT-JBD2-BLOCKED-30S-WITH-THE-HOST-NVME-IDLE: the host's side of a
# guest's root-disk write.  The guests' images and every pool LUN's backing file share one host
# disk (<host-disk>, sda on clyde), so a guest write can wait in the guest, in QEMU's write-back of
# the image, or in that disk's queue behind the LUN writes.  Once an interval:
#   H <epoch.ns> disk=[<host disk /sys/block stat>] disk_if=[<in flight>] psi=[<io some/full>]
#     mem=[Dirty_kB Writeback_kB] ddq=[<rt be idle>] ddo=[<rt be idle>]
#     (ddq/ddo: mq-deadline's requests queued in the scheduler / owned by the driver, per priority
#     class, from debugfs; '-' when the disk is not on mq-deadline.  With tools/rig_sda_io.sh's
#     guests-rt applied the guests' root requests show in the rt column, the LUNs' in be.)
#     wbt=[<enabled wb_normal wb_background inflight0 inflight1 inflight2>]: blk-wbt's state on the
#     disk (debugfs rqos/wbt).  wbt throttles buffered and fsync write-back -- QEMU's flush of a
#     guest image -- but not O_DIRECT (SCST's LUN I/O), and scales its depth down when the disk's
#     latency exceeds wbt_lat_usec; wb_normal near 1 under a full LUN queue is that throttle.
#     dtasks=[<host threads in uninterruptible sleep>] (from /proc/*/task/*/stat, which never takes a
#     task's mmap lock)
#   HP <epoch.ns> host_us=<microseconds>: the host's own write on the shared disk -- a 4 KiB
#     create+fsync in <out>'s directory (on /mxfs) every interval, from a loop of its own, so a
#     setting that clears the guests by starving the host's writes on sda shows here
#   GRH_START also records machine.slice's io.prio.class, nr_requests and wbt_lat_usec, so each lap
#   names the sda sharing setting it ran under.
#   B <epoch.ns> <domain> rd_reqs= rd_times= wr_reqs= wr_bytes= wr_times= fl_reqs= fl_times=
#     (virsh domstats --block, the domain's first disk: QEMU's own count of the guest's requests
#     and the nanoseconds they took, so a guest write the host never completed shows as wr_reqs
#     standing still)
#   Q <epoch.ns> <domain> tid=<tid> comm=<comm> stack=[<frames joined by |>]
#     (every QEMU thread of the domain in uninterruptible sleep, with its kernel stack; the pid
#     from libvirt's pidfile, threads from /proc/<pid>/task/*/stat: no process scan, no cmdline)
# It stops at the duration or when the stop file appears.  Never run it on a wedged host: it reads
# only stat, comm and stack files, which do not take a task's mmap lock.
set -u
OUT=${1:?the output file}
INT=${2:-1}
DUR=${3:-300}
STOP=${4:?a stop file path}
HDISK=${5:?the host disk under the images and LUNs, e.g. sda}
shift 5
DOMS="$*"
[ -n "$DOMS" ] || { echo "GRH_FAIL no domains" >> "$OUT"; exit 2; }
URI=${LIBVIRT_DEFAULT_URI:-qemu:///system}
declare -A QPID
qpid() {
    local d=$1 p
    p=${QPID[$d]:-}
    if [ -z "$p" ] || [ ! -d "/proc/$p" ]; then
        p=$(sudo -n cat "/run/libvirt/qemu/$d.pid" 2>/dev/null)
        QPID[$d]=$p
    fi
    echo "${p:--}"
}
rd() { [ -r "$1" ] && tr -s ' ' < "$1" | sed 's/^ //; s/ $//' || echo -; }
{
    echo "GRH_START disk=$HDISK domains=[$DOMS] epoch=$(date +%s.%N) interval_s=$INT duration_s=$DUR" \
         "machine_slice_io_prio_class=$(cat /sys/fs/cgroup/machine.slice/io.prio.class 2>/dev/null || echo -)" \
         "scheduler=[$(cat /sys/block/$HDISK/queue/scheduler 2>/dev/null)]" \
         "nr_requests=$(cat /sys/block/$HDISK/queue/nr_requests 2>/dev/null || echo -)" \
         "wbt_lat_usec=$(cat /sys/block/$HDISK/queue/wbt_lat_usec 2>/dev/null || echo -)"
    for d in $DOMS; do echo "GRH_PID $d pid=$(qpid "$d")"; done
    end=$(( $(date +%s) + DUR ))
    # the host's own writes on the same disk: a 4 KiB create+fsync in the output's directory (on /mxfs, sda's XFS:
    # its data and its log) every interval, in a loop of its own so a stalled fsync never stops the sampler
    hdir=$(dirname "$OUT")
    echo "GRH_HPROBE dir=$hdir src=$(findmnt -n -o SOURCE -T "$hdir" 2>/dev/null)"
    (
        i=0
        while [ "$(date +%s)" -lt "$end" ] && [ ! -e "$STOP" ]; do
            t0=$(date +%s%N)
            dd if=/dev/zero of="$hdir/.grh_probe.$i" bs=4k count=1 conv=fsync 2>/dev/null
            t1=$(date +%s%N)
            rm -f "$hdir/.grh_probe.$((i - 1))"
            echo "HP ${t0:0:10}.${t0:10} host_us=$(( (t1 - t0) / 1000 ))"
            i=$((i + 1))
            sleep "$INT"
        done
        rm -f "$hdir"/.grh_probe.*
    ) &
    n=0
    while [ "$(date +%s)" -lt "$end" ]; do
        [ -e "$STOP" ] && break
        t=$(date +%s.%N)
        echo "H $t disk=[$(rd "/sys/block/$HDISK/stat")] disk_if=[$(rd "/sys/block/$HDISK/inflight")]" \
             "psi=[$(tr '\n' ' ' < /proc/pressure/io 2>/dev/null | sed 's/ $//')]" \
             "mem=[$(awk '/^Dirty:/ {d=$2} /^Writeback:/ {w=$2} END {print d+0, w+0}' /proc/meminfo)]" \
             "dtasks=[$(cat /proc/[0-9]*/task/[0-9]*/stat 2>/dev/null | awk '{ s = $0; sub(/.*\) /, "", s); if (substr(s, 1, 1) == "D") n++ } END { print n + 0 }')]" \
             "ddq=[$(sudo -n cat /sys/kernel/debug/block/$HDISK/sched/queued 2>/dev/null || echo -)]" \
             "ddo=[$(sudo -n cat /sys/kernel/debug/block/$HDISK/sched/owned_by_driver 2>/dev/null || echo -)]" \
             "wbt=[$(W=/sys/kernel/debug/block/$HDISK/rqos/wbt; sudo -n sh -c "cat $W/enabled $W/wb_normal $W/wb_background $W/inflight" 2>/dev/null | grep -o '[0-9]\+$' | tr '\n' ' ' | sed 's/ $//')]"
        # one virsh call for every domain; the first disk of each (block.0)
        timeout 5 virsh -c "$URI" domstats --block $DOMS 2>/dev/null | awk -v t="$t" '
            function flush() { if (dom != "") printf "B %s %s rd_reqs=%s rd_times=%s wr_reqs=%s wr_bytes=%s wr_times=%s fl_reqs=%s fl_times=%s\n", t, dom, v["rd.reqs"], v["rd.times"], v["wr.reqs"], v["wr.bytes"], v["wr.times"], v["fl.reqs"], v["fl.times"] }
            /^Domain: / { flush(); dom = $2; gsub(/\047/, "", dom); delete v; next }
            /^ *block\.0\./ { s = $0; sub(/^ *block\.0\./, "", s); k = s; sub(/=.*/, "", k); sub(/^[^=]*=/, "", s); v[k] = s }
            END { flush() }'
        for d in $DOMS; do
            p=$(qpid "$d")
            [ "$p" != - ] || continue
            for td in /proc/"$p"/task/[0-9]*; do
                s=$(cat "$td/stat" 2>/dev/null) || continue
                s=${s##*) }
                [ "${s%% *}" = D ] || continue
                tid=${td##*/}
                echo "Q $t $d tid=$tid comm=$(tr ' ' '_' < "$td/comm" 2>/dev/null)" \
                     "stack=[$(sudo -n cat "$td/stack" 2>/dev/null | awk '{print $2}' | tr '\n' '|' | sed 's/|$//')]"
            done
        done
        n=$((n + 1))
        sleep "$INT"
    done
    echo "GRH_END samples=$n epoch=$(date +%s.%N)"
} >> "$OUT" 2>&1
