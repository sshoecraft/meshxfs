#!/bin/bash
# platform_qual.sh — does the platform under the v-nvme bench reproduce, one layer at a time?
#
# A filesystem test cannot give the same number twice on a platform that does not, so the
# layers under the guests are measured on their own first, bottom-up:
#
#   bench/cmpbench/platform_qual.sh host <runs>          the LUN's backing image, from clyde
#   bench/cmpbench/platform_qual.sh lun  <runs> [node]   the raw LUN from inside a guest
#                                                        (default test11): SCST + iSCSI added
#
# PQ_LUN=nvme|sata picks the LUN (and so the drive); PQ_PHASE picks one of fio-own's phases;
# PQ_IODEPTH (default 32, the bench's) set to 1 measures one request at a time: the latency of
# the whole chain (guest, iSCSI, SCST, drive) that a filesystem's synchronous metadata reads ride.
#
# The job is the bench's own fio-own phase (wl/fio.sh): seq_write/seq_read 1 MiB or
# rand_write/rand_read 4 KiB, O_DIRECT, libaio QD32, over a 2 GiB region, 10 s ramp then 60 s
# measured.  It runs <runs> times back to back
# with nothing between them, because what carries from one run into the next is what is being
# looked for.  Each run keeps fio's JSON and a per-second bandwidth log, and around each run the
# NVMe's temperatures and its SMART write counter, so a run that differs shows when and how.
#
# DESTRUCTIVE: it overwrites the first 2 GiB of the bench LUN (SCST cmpnvme).  The next bench
# row formats it anyway.
#
# It refuses unless clyde is otherwise idle (a clyde bench has clyde to itself): the rig lock
# is free (taken exclusive here), no other cmpbench is running, no VM is up other than the one
# guest the lun layer uses, no other initiator is logged into the bench target, no .rig_halt.
#
# Output: $BENCH_STATE/results-qual/<lun>/<layer>/<phase>/<stamp>/ (harness/state.sh)
#   fingerprint.txt   the platform as measured (governor, C-states, KSM, NUMA, SCST, drive)
#   run<k>.json       fio's result;  run<k>_bw.1.log  bandwidth per second (KiB/s)
#   nvme<k>.txt       SMART temperature and write counter before and after the run
#   summary.txt       MiB/s per run and the spread (max-min)/median
# host_load_lock: self
# The host-wide load lock (tests/lib/host_load_lock.sh): EXCLUSIVE for the whole run on the host layer (fio on clyde's
# drive), SHARED on the lun layer, so a host-layer run never sits beside another lane's lap.  HOSTLOAD_LOCK=0: the
# control.
if [ "${HOSTLOAD_LOCK_SELF:-}" != "$0" ]; then
    hll_mode=shared; [ "${1:-}" = host ] && hll_mode=exclusive
    exec "$(dirname "$0")/../../tests/lib/host_load_lock.sh" with "$hll_mode" "$(basename "$0") $*" "$0" "$@"
fi

set -u
REPO=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd)
SSH="$REPO/tools/mxfs_sshpass.sh"
. "$REPO/harness/state.sh"
LAYER="${1:-}"; RUNS="${2:-}"; NODE="${3:-test11}"
case "$LAYER" in host|lun) ;; *) echo "usage: platform_qual.sh host|lun <runs> [node]"; exit 2 ;; esac
case "$RUNS" in ''|*[!0-9]*) echo "usage: platform_qual.sh host|lun <runs> [node]"; exit 2 ;; esac

# PQ_LUN picks the bench LUN, and with it the drive under it: nvme (cmpnvme, the 990 EVO Plus
# under clyde's root) or sata (cmpsata, the Samsung 870 that is /mxfs).
case "${PQ_LUN:-nvme}" in
    nvme) IMG=/home/steve/cmpbench/cmpbench_nvme.img; SCSTDEV=cmpnvme; DRIVE=/dev/nvme0 ;;
    sata) IMG=/mxfs/cmpbench/cmpbench_sata.img; SCSTDEV=cmpsata; DRIVE=/dev/sda ;;
    *) echo "PQ_LUN must be nvme or sata"; exit 2 ;;
esac
TGT=iqn.2026-10.local.mxfs:cmpbench-${PQ_LUN:-nvme}
PORTAL=192.168.121.1
PORTAL_NET=192.168.121.
BYPATH="/dev/disk/by-path/ip-$PORTAL:3260-iscsi-$TGT-lun-0"
RAMP=10
RUNTIME=${PQ_RUNTIME:-60}
# PQ_PHASE picks which of fio-own's four phases runs (default seq_write); the sequential ones
# are judged in MiB/s, the random ones in IOPS.
PHASE="${PQ_PHASE:-seq_write}"
case "$PHASE" in
    seq_write)  RW=write;     BS=1m; SIDE=write; UNIT=MiBs ;;
    seq_read)   RW=read;      BS=1m; SIDE=read;  UNIT=MiBs ;;
    rand_write) RW=randwrite; BS=4k; SIDE=write; UNIT=IOPS ;;
    rand_read)  RW=randread;  BS=4k; SIDE=read;  UNIT=IOPS ;;
    *) echo "PQ_PHASE must be seq_write, seq_read, rand_write or rand_read"; exit 2 ;;
esac
# fio's own wall is RAMP+RUNTIME plus a second or two to start; anything past this is a hang
FIO_BOUND=$((RAMP + RUNTIME + 15))

STAMP=$(date -u +%Y%m%dT%H%M%SZ)
OUT="$BENCH_STATE/results-qual/${PQ_LUN:-nvme}/$LAYER/$PHASE/$STAMP"
mkdir -p "$OUT" || exit 2
exec > >(tee -a "$OUT/driver.log") 2>&1
die() { echo "PLATFORM_QUAL_REFUSED: $*"; exit 3; }
on() { local t="$1"; shift; timeout "$t" "$SSH" "$NODE" "$*" < /dev/null 2>&1 | grep -vE '^Warning:|^Unauthorized|^If you'; return "${PIPESTATUS[0]}"; }

# --- clyde to itself
. "$REPO/tests/lib/runlock.sh"
runlock_take /tmp/mxfs_run.lock exclusive "platform_qual $LAYER" 0 || die "the rig lock is held: $(runlock_holder /tmp/mxfs_run.lock)"
runlock_take /tmp/mxfs_res.clyde.lock exclusive "platform_qual $LAYER" 0 || die "another bench holds /tmp/mxfs_res.clyde.lock"
[ -e "$REPO/.rig_halt" ] && die ".rig_halt is present"
allowed=""; [ "$LAYER" = lun ] && allowed="$NODE"
others=$(timeout 30 virsh -c qemu:///system list --name | grep -v '^$' | grep -vx "${allowed:-^$}")
[ -z "$others" ] || die "VMs running besides the measured one: $(echo $others)"

sessions() { ls "/sys/kernel/scst_tgt/targets/iscsi/$TGT/sessions/" 2>/dev/null; }

if [ "$LAYER" = lun ]; then
    # The node comes up the way a bench row brings it up (cmpbench.sh), then attaches.
    timeout 300 "$REPO/scripts/lab_power.sh" up "$NODE" > "$OUT/power_up.log" 2>&1 || die "power up $NODE: $(tail -2 "$OUT/power_up.log")"
    timeout 120 "$REPO/scripts/san_net.sh" attach "$NODE" > "$OUT/san_net.log" 2>&1 || die "storage network: $(tail -2 "$OUT/san_net.log")"
    on 120 "mountpoint -q /src || { mkdir -p /src && mount -t nfs 192.168.120.1:/src /src -o rw,vers=4.1,hard,timeo=600,retrans=2,tcp; }" > /dev/null || die "/src on $NODE"
    on 120 "bash /src/mxfs/harness/node/attach.sh $PORTAL $TGT recvq" > "$OUT/attach.log" || die "attach: $(tail -2 "$OUT/attach.log")"
    grep -h '^ATTACH_OK' "$OUT/attach.log"
    # The kernel name, not the by-path one: fio splits a file name on ':'.
    DEV=$(on 30 "readlink -f $BYPATH" | tail -1)
    case "$DEV" in /dev/sd*) ;; *) die "$BYPATH does not resolve to a disk on $NODE: [$DEV]" ;; esac
    on 30 "grep -q '^$DEV ' /proc/mounts" > /dev/null && die "$DEV is mounted on $NODE"
    bad=$(sessions | grep -v -- ":$NODE-")
    [ -z "$bad" ] || die "other initiators on $TGT: $(echo $bad)"
    # PQ_STORAGE_VCPU=<n>: the guest's storage NIC gets vCPU <n> to itself (node/storage_vcpu.sh,
    # the same layout cmpbench.sh gives a row's guests).
    if [ -n "${PQ_STORAGE_VCPU:-}" ]; then
        on 60 "bash /src/mxfs/harness/node/storage_vcpu.sh $PORTAL_NET $PQ_STORAGE_VCPU" > "$OUT/storage_vcpu.log" \
            || die "storage vCPU layout: $(tail -2 "$OUT/storage_vcpu.log")"
        grep '^STORAGE_VCPU ' "$OUT/storage_vcpu.log"
    fi
    # PQ_PIN=1: the guest and the LUN's threads on the drive's NUMA node (pin.sh).  After the
    # attach, because SCST starts the LUN's vdisk threads per initiator session.
    if [ "${PQ_PIN:-0}" = 1 ]; then
        "$REPO/harness/pin.sh" apply "$SCSTDEV" "$NODE" > "$OUT/pin.log" 2>&1 || die "pin: $(tail -2 "$OUT/pin.log")"
    fi
else
    [ -z "$(sessions)" ] || die "initiators logged into $TGT: $(echo $(sessions))"
    # The image sits beside data that matters (/mxfs holds the pool LUNs, the VMs and the
    # evidence), so write only into the exact file SCST serves, and only if it is whole and
    # fully allocated: an overwrite inside it can then never allocate or create anything else.
    [ "$(head -1 /sys/kernel/scst_tgt/devices/$SCSTDEV/filename 2>/dev/null)" = "$IMG" ] || die "$IMG is not $SCSTDEV's backing file"
    [ "$(stat -c %s "$IMG")" = 68719476736 ] || die "$IMG is not 64 GiB"
    [ $(( $(stat -c '%b*%B' "$IMG") )) -ge 68719476736 ] || die "$IMG is not fully allocated"
    DEV="$IMG"
fi

# --- the platform as it stands
{
    echo "layer=$LAYER runs=$RUNS stamp=$STAMP target=$DEV"
    echo "host_kernel=$(uname -r)"
    echo "governor=$(sort -u /sys/devices/system/cpu/cpu*/cpufreq/scaling_governor | tr '\n' ' ')"
    echo "no_turbo=$(cat /sys/devices/system/cpu/intel_pstate/no_turbo 2>/dev/null)"
    echo "intel_idle_max_cstate=$(cat /sys/module/intel_idle/parameters/max_cstate 2>/dev/null)"
    echo "ksm_run=$(cat /sys/kernel/mm/ksm/run) numa_balancing=$(cat /proc/sys/kernel/numa_balancing)"
    echo "thp=$(cat /sys/kernel/mm/transparent_hugepage/enabled)"
    echo "drive=$DRIVE $(sudo -n smartctl -i "$DRIVE" 2>/dev/null | grep -E '^(Device Model|Model Number|Firmware Version|User Capacity)' | tr -s ' ' | tr '\n' ';')"
    echo "nvme_apst_max_latency_us=$(cat /sys/module/nvme_core/parameters/default_ps_max_latency_us)"
    echo "backing_fs=$(findmnt -n -o SOURCE,FSTYPE,OPTIONS -T "$IMG")"
    for a in handler filename o_direct async write_through nv_cache thin_provisioned threads_num threads_pool_type; do
        echo "scst.$a=$(head -1 /sys/kernel/scst_tgt/devices/$SCSTDEV/$a 2>/dev/null)"
    done
    if [ "$LAYER" = lun ]; then
        echo "node=$NODE node_kernel=$(on 30 'uname -r' | tail -1)"
        echo "pin=${PQ_PIN:-0}"
        "$REPO/harness/pin.sh" show "$SCSTDEV" "$NODE" 2>&1 | sed 's/^/pinning: /'
        timeout 30 virsh -c qemu:///system dommemstat "$NODE" 2>&1 | grep -E 'actual|available' | sed 's/^/mem: /'
    fi
} > "$OUT/fingerprint.txt"
cat "$OUT/fingerprint.txt"

drive_state() {  # temperatures and write counter, one line (NVMe log fields, or SATA attributes)
    sudo -n smartctl -A "$DRIVE" 2>/dev/null | grep -E '^(Temperature|Temperature Sensor [12]|Data Units Written|Warning  Comp|Critical Comp)|Airflow_Temperature|Temperature_Celsius|Total_LBAs_Written' | tr -s ' ' | tr '\n' ';'
    echo
}

job() {  # <filename>: the bench's job for $PHASE (wl/fio.sh, fio-own)
    cat <<EOF
[global]
ioengine=libaio
iodepth=${PQ_IODEPTH:-32}
numjobs=1
group_reporting=1
time_based=1
ramp_time=$RAMP
runtime=$RUNTIME
percentile_list=50:99:99.9
log_avg_msec=1000
allow_file_create=0
[$PHASE]
filename=$1
offset=0
size=${PQ_SIZE:-2g}
rw=$RW
bs=$BS
direct=1
EOF
}
job "$DEV" > "$OUT/job.fio"
# PQ_GUEST_CPUS=<list>: fio's own CPUs inside the guest (the lun layer), to measure what its
# placement next to the NIC's interrupt work does
[ -n "${PQ_GUEST_CPUS:-}" ] && echo "cpus_allowed=$PQ_GUEST_CPUS" >> "$OUT/job.fio"
# PQ_RATE_IOPS=<n>: cap the job at n I/Os a second, to write a burst shaped like a workload's
# (md-shared writes ~2,000 4 KiB blocks a second for a minute) instead of the drive's maximum.
# PQ_RUNTIME=<s> sets the measured time (default 60), PQ_SIZE the region from offset 0 (fio
# size=, default 2g), so a burst can rewrite all of a region a read probe then reads back
# (drivesettle.py probe ... <region_bytes>).
[ -n "${PQ_RATE_IOPS:-}" ] && echo "rate_iops=$PQ_RATE_IOPS" >> "$OUT/job.fio"
echo "guest_cpus=${PQ_GUEST_CPUS:-any} storage_vcpu=${PQ_STORAGE_VCPU:-none} iodepth=${PQ_IODEPTH:-32} rate_iops=${PQ_RATE_IOPS:-none} runtime=$RUNTIME" >> "$OUT/fingerprint.txt"

for ((k = 1; k <= RUNS; k++)); do
    echo "before $(date -u +%T) $(drive_state)" > "$OUT/drive$k.txt"
    if [ "$LAYER" = host ]; then
        ( cd "$OUT" && timeout "$FIO_BOUND" fio --output-format=json --output="run$k.json" --write_bw_log="run$k" job.fio )
        rc=$?
    else
        timeout 60 "$SSH" "$NODE" SCP "$OUT/job.fio" /root/platform_qual.fio < /dev/null > /dev/null 2>&1 || die "copy job to $NODE"
        on "$FIO_BOUND" "cd /root && rm -f pq_bw.1.log && fio --output-format=json --output=pq.json --write_bw_log=pq platform_qual.fio" > /dev/null
        rc=$?
        on 30 "cat /root/pq.json" > "$OUT/run$k.json"
        on 30 "cat /root/pq_bw.1.log" > "$OUT/run${k}_bw.1.log"
    fi
    echo "after  $(date -u +%T) $(drive_state)" >> "$OUT/drive$k.txt"
    echo "run $k rc=$rc $(python3 -c "import json,sys; j=json.load(open(sys.argv[1]))['jobs'][0][sys.argv[2]]; print('MiBs=%.0f IOPS=%.0f p99_us=%.0f' % (j['bw']/1024, j['iops'], j['clat_ns']['percentile']['99.000000']/1000))" "$OUT/run$k.json" "$SIDE" 2>&1 | tail -1)"
    [ "$rc" = 0 ] || { echo "PLATFORM_QUAL_FAIL: run $k fio rc=$rc (bound ${FIO_BOUND}s)"; break; }
done

python3 - "$OUT" "$RUNS" "$SIDE" "$UNIT" <<'EOF' | tee "$OUT/summary.txt"
import json, sys, statistics
out, runs, side, unit = sys.argv[1], int(sys.argv[2]), sys.argv[3], sys.argv[4]
v = []
for k in range(1, runs + 1):
    try:
        j = json.load(open(f"{out}/run{k}.json"))['jobs'][0][side]
        v.append(j['bw'] / 1024 if unit == 'MiBs' else j['iops'])
    except Exception as e:
        print(f"run {k}: no result ({e})")
if v:
    med = statistics.median(v)
    print(f"{unit} " + " ".join(f"{x:.0f}" for x in v))
    print(f"spread {(max(v) - min(v)) / med * 100:.1f}% (max-min over median {med:.0f})")
EOF
