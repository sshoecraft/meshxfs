#!/bin/bash
#
# drbd_fio_yardstick.sh — fio_perf's own workload on the DRBD rig, with no
# row budget cutting it short: first on MXFS mounted on both nodes, then on
# native XFS over the same /dev/drbd0 on node 1 (the same aggregate, two
# streams), each pass's wall, throughput and fio's worst completion latency.
#
# WHY.  fio_perf's 120 s budget (tests/suite/manifest) was derived on a
# ~2 GB/s LUN.  The rig's DRBD pair now sits on pool LUNs on the host's SATA
# SSD (sda), where its own backing-LUN baseline (scripts/drbd_rig.sh up) reads
# 1M blocks at 125-325 MiB/s, and DRBD writes every byte to both backing LUNs
# on that one disk.  The row overran on every run there.  Whether that is a
# performance shortfall or a stall decides what it is: a budget is graded
# against native XFS on the same hardware x2, and an overrun is a stability
# defect only if one operation waits past the release policy's stall limit
# (data/release_policy.json stall_limit_s).  This measures both on the rig.
#
# Usage: [MXFS_GROUP=g2] tests/drbd_fio_yardstick.sh
# Needs: scripts/drbd_rig.sh up and mxfs done (dual primary, MXFS on both).
# Leaves: /dev/drbd0 holding XFS, unmounted; the next `drbd_rig.sh mxfs`
#         formats it again.
# Output: /mxfs/evidence/drbd_fio_yardstick_<UTC stamp>/log, one PASS_LINE per
#         fio pass and a SUMMARY line per filesystem and phase.
#
# Bound: each phase (five passes of one workload, as fio_perf runs them) gets
# PHASE_S.  Derivation: a sequential phase moves 10 GiB through /dev/drbd0
# (1 GiB per node per pass, 5 passes, 2 nodes); at the rig's measured 2-node
# backing write rate (451 MiB/s) halved by replication to both LUNs on one
# disk that is 46 s, so native XFS should finish inside it and 4x is 184 s.
# A phase that reaches the bound is recorded TIMEOUT with the passes it
# finished, which is itself the measurement.
set -u
HERE="$(cd "$(dirname "$0")/.." && pwd)"
cd "$HERE" || exit 1
PHASE_S=184
SSH="$HERE/tools/mxfs_sshpass.sh"
read -r N1 N2 <<<"$(tools/mxfs_lab.sh group "${MXFS_GROUP:-g2}")"
[ -n "${N1:-}" ] && [ -n "${N2:-}" ] || { echo "group ${MXFS_GROUP:-g2} does not name two nodes"; exit 2; }
A1=$(tools/mxfs_lab.sh addr "$N1") && A2=$(tools/mxfs_lab.sh addr "$N2") || { echo "no address for $N1/$N2"; exit 2; }
OUT="/mxfs/evidence/drbd_fio_yardstick_$(date -u +%Y%m%dT%H%M%SZ)"
mkdir -p "$OUT" || exit 1
L="$OUT/log"
say() { echo "[$(date -u +%T)] $*" | tee -a "$L"; }
say "drbd_fio_yardstick nodes=$N1($A1),$N2($A2) srcversion=$(modinfo -F srcversion mxfs.ko 2>/dev/null) phase_bound=${PHASE_S}s"

# phase_script <job> <rw> <bs> <size> <dir> <tag>: five passes of one fio job
# exactly as tests/suite/fio_perf.sh runs it (pass 0 is the first touch it
# discards), one PASS_LINE each
phase_script() {
    cat <<EOF
set -u; mkdir -p $5 || exit 1
for p in 0 1 2 3 4; do
    sync; echo 3 > /proc/sys/vm/drop_caches
    t0=\$(date +%s.%N)
    fio --name=$1 --filename=$5/$1.$6.dat --rw=$2 --bs=$3 --size=$4 --ioengine=libaio --direct=1 --iodepth=32 --output-format=json > /tmp/yard.$1.$6.\$p.json 2>/dev/null
    rc=\$?
    t1=\$(date +%s.%N)
    python3 -c 'import json,sys
a=sys.argv
try:
    j=json.load(open(a[1]))["jobs"][0]; r,w=j["read"],j["write"]
    print("PASS_LINE job=%s tag=%s pass=%s rc=%s wall_s=%.1f bw_mibs=%d iops=%d clat_max_ms=%.1f clat_p99_ms=%.1f" % (a[2],a[3],a[4],a[5],float(a[7])-float(a[6]),(r["bw_bytes"]+w["bw_bytes"])/1048576,r["iops"]+w["iops"],max(r["clat_ns"]["max"],w["clat_ns"]["max"])/1e6,max(r["clat_ns"].get("percentile",{}).get("99.000000",0),w["clat_ns"].get("percentile",{}).get("99.000000",0))/1e6))
except Exception as e:
    print("PASS_LINE job=%s tag=%s pass=%s rc=%s wall_s=%.1f unparsed=%s" % (a[2],a[3],a[4],a[5],float(a[7])-float(a[6]),type(e).__name__))
' /tmp/yard.$1.$6.\$p.json $1 $6 \$p \$rc \$t0 \$t1
    rm -f /tmp/yard.$1.$6.\$p.json
done
EOF
}

# phase <fs> <job> <rw> <bs> <size> <addr:dir:tag>...: one workload on every
# stream at once, each stream its own ssh with its own output and rc
phase() {
    local fs=$1 job=$2 rw=$3 bs=$4 size=$5 s addr dir tag i=0 t0 pids=() outs=()
    shift 5
    t0=$(date +%s)
    for s in "$@"; do
        IFS=: read -r addr dir tag <<<"$s"
        outs+=("$OUT/$fs.$job.$tag")
        timeout "$PHASE_S" "$SSH" "$addr" "$(phase_script "$job" "$rw" "$bs" "$size" "$dir" "$tag")" \
            > "$OUT/$fs.$job.$tag" 2>&1 < /dev/null &
        pids+=($!)
        i=$((i + 1))
    done
    local rcs="" p
    for p in "${pids[@]}"; do wait "$p"; rcs="$rcs $?"; done
    grep -ah '^PASS_LINE' "${outs[@]}" | sed "s/^PASS_LINE/PASS_LINE fs=$fs/" | tee -a "$L"
    say "SUMMARY fs=$fs job=$job streams=$# wall_s=$(( $(date +%s) - t0 )) rcs=[${rcs# }] passes=$(grep -ah '^PASS_LINE' "${outs[@]}" | grep -c ' rc=0 ') worst_clat_ms=$(grep -aoh 'clat_max_ms=[0-9.]*' "${outs[@]}" | cut -d= -f2 | sort -g | tail -1)"
}

workload() {  # <fs> <stream>...: fio_perf's four workloads at 2 nodes (1024m seq, 64m rand)
    local fs=$1
    shift
    phase "$fs" seq_write_1m write 1M 1024m "$@"
    phase "$fs" seq_read_1m read 1M 1024m "$@"
    phase "$fs" rand_write_4k randwrite 4k 64m "$@"
    phase "$fs" rand_read_4k randread 4k 64m "$@"
}

# 1. MXFS, mounted on both, one stream per node
for a in "$A1" "$A2"; do
    m=$(timeout 30 "$SSH" "$a" 'grep -c " /mnt/shared mxfs " /proc/mounts' < /dev/null 2>/dev/null | tail -1)
    [ "$m" = 1 ] || { say "FAIL: MXFS is not mounted at /mnt/shared on $a (run scripts/drbd_rig.sh up, then mxfs)"; exit 1; }
done
workload mxfs "$A1:/mnt/shared/.yard.$N1:$N1" "$A2:/mnt/shared/.yard.$N2:$N2"
for a in "$A1" "$A2"; do
    timeout 120 "$SSH" "$a" 'rm -rf /mnt/shared/.yard.*; timeout 60 umount /mnt/shared; echo left=$(grep -c " mxfs " /proc/mounts)' < /dev/null 2>&1 | grep left= | sed "s/^/$a /" | tee -a "$L"
done

# 2. native XFS over the same /dev/drbd0 on node 1, two streams (the same
# aggregate the two nodes pushed); DRBD stays connected, so every write is
# still replicated to node 2's backing disk
x=$(timeout 120 "$SSH" "$A1" 'mkdir -p /mnt/yardxfs && mkfs.xfs -f -q /dev/drbd0 && mount /dev/drbd0 /mnt/yardxfs && echo XFS_OK' < /dev/null 2>&1 | tail -1)
[ "$x" = XFS_OK ] || { say "FAIL: native XFS on /dev/drbd0 on $N1: $x"; exit 1; }
workload xfs "$A1:/mnt/yardxfs/a:a" "$A1:/mnt/yardxfs/b:b"
timeout 90 "$SSH" "$A1" 'rm -rf /mnt/yardxfs/a /mnt/yardxfs/b; timeout 60 umount /mnt/yardxfs; echo xfs_left=$(grep -c " /mnt/yardxfs " /proc/mounts)' < /dev/null 2>&1 | grep xfs_left= | tee -a "$L"
say "DONE evidence=$OUT"
