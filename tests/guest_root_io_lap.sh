#!/bin/bash
# tests/guest_root_io_lap.sh <arm> <configuration> <group>
#   <group> is 'pool' from a lap queue that took its nodes with '#@pool <n>' (below)
#
# For D-8NETMESH-SUSTAINED-IO-GUEST-ROOT-JBD2-BLOCKED-30S-WITH-THE-HOST-NVME-IDLE.  During
# sustained_io at 8/net/mesh/direct a guest's own root journal thread (jbd2 on its root LV) has
# waited more than 30 s on a journal write to its virtio disk, and the row grades the node FAIL on
# that hung-task line.  The guests' images and every pool LUN's backing file share one host disk
# (sda, the 870 SATA SSD under /mxfs), which the row's LUN writes hold at 99.5% util.  What was
# never measured is where the guest's write waited, and whether MeshXFS takes any part in it.
# One lap is one arm:
#   mxfs  a fresh prep, then the sustained_io row exactly as the board runs it (run.sh, logs kept)
#   raw   the CONTROL: the same fresh prep (so the same pool LUN is bound and the same guests are
#         up), each node's LUN path read from its live mount, every node unmounted at once and
#         mxfs.ko unloaded, then the row's own I/O shape written straight to the raw LUN with no
#         filesystem: per node one region of max(2048/N, 256) MiB at offset rank * size, an
#         unmeasured fill, then 60 s of 1 MiB O_DIRECT libaio sequential writes at QD 32, then
#         60 s of reads (tests/suite/sustained_io.sh:36-72's fio jobs, on the device instead of a
#         file), every node's phase started together and the next only after all have ended
# In both arms, from before the workload to after it, a 1 s sampler in every guest
# (tests/guest_root_io_sampler.sh: the root disk's and root dm device's stat and in-flight counts,
# Dirty/Writeback, the root jbd2 thread's state and wchan) and one on the host
# (tests/guest_root_io_host_sampler.sh: the host disk's stat and in-flight counts, io pressure,
# Dirty/Writeback, QEMU's per-domain block counters, and the kernel stack of every QEMU thread in
# uninterruptible sleep).  Each node's kernel log from the lap's mark is kept, with each guest's
# clock offset from the host's.  tests/guest_root_io_grade.py reads the lap's evidence and prints
# one GRIO line per node and one per guest hung task, naming where the write was held.
#
# The record's rule, which the grader applies: a root-disk write held in the guest (in flight
# there while QEMU kept completing that domain's requests) is the guest's; one the host held
# (QEMU's completed-write count for the domain standing still while the guest had writes in
# flight) is the host's.  A hung task in the raw arm, where no MeshXFS code runs, is the rig's
# shared disk.
#
# Evidence: /mxfs/evidence/guest_root_io/<stamp>_<arm>_<config>_<group>/ (samples, kernel logs,
# fio output, the grade).  Prints GRIO_LAP_START, then the grader's lines, then
#   GRIO_LAP arm= config= group= prep_rc= work_rc= nodes= sampled= host_samples= hung_nodes=
#            hung_tasks= evidence= <utc>
# Exit: 0 when the arm ran and every sampler measured (hung tasks are readings, not failures);
# 3 when the prep failed; 4 when a sampler measured nothing; 5 when the raw arm could not take
# MeshXFS off a node (unmount or unload failed: its control would not be one); 2 on a usage error.
#
# Bound for a lap queue line (derived): the prep 300 s (run.sh prep_cluster budget) + for mxfs the
# row's 136 s (tests/suite/manifest) and run.sh's preflight, markers and kept logs ~60 s
# (tests/hb_withdraw_verify_lap.sh, measured) = 196 s, for raw the take-down 60 s (unmount and
# unload in one bounded ssh) + the fill 25 s + two timed phases 70 s each = 225 s, whichever is
# larger (raw, 225) + sampler ship, clock reads and marks 30 s + sampler start 10 s + 6 s of
# settle + stop, pulls and grade 60 s = 631 s.
set -u
ARM=${1:-}
CONFIG=${2:-}
GROUP=${3:-}
case $ARM in mxfs|raw) ;; *) echo "GRIO_LAP_FAIL usage: $0 <mxfs|raw> <configuration> <group>"; exit 2 ;; esac
[ -n "$CONFIG" ] && [ -n "$GROUP" ] || { echo "GRIO_LAP_FAIL usage: $0 <mxfs|raw> <configuration> <group>"; exit 2; }
cd "$(dirname "$0")/.." || exit 2
# <group> 'pool': the nodes a lap queue took from the VM pool for its life ('#@pool <n>',
# tests/lap_queue.sh), handed over in MXFS_POOL_NODES, and every run.sh runs --pool on them.
# A named rig group is the old form, kept so an old queue line still parses.
if [ "$GROUP" = pool ]; then
    [ -n "${MXFS_POOL_NODES:-}" ] || { echo "GRIO_LAP_FAIL group pool: no pool nodes (run it from a lap queue with '#@pool <n>')"; exit 2; }
    nodes=$(tr ',' ' ' <<<"$MXFS_POOL_NODES")
    RUNSEL=(--pool)
else
    nodes=$(tools/mxfs_lab.sh group "$GROUP") || { echo "GRIO_LAP_FAIL group $GROUP has no nodes"; exit 2; }
    RUNSEL=(--group "$GROUP")
fi
[ -n "$nodes" ] || { echo "GRIO_LAP_FAIL group $GROUP has no nodes"; exit 2; }
MNT=${MXFS_MNT:-/mnt/shared}
nn=$(echo $nodes | wc -w)
SZ=$(( 2048 / nn )); [ "$SZ" -lt 256 ] && SZ=256
SAMPLE_S=${GRIO_SAMPLE_S:-420}
# the host disk under the guests' images (and the pool LUNs beside them), found, not assumed
img=$(readlink -f "${GRIO_IMAGE_DIR:-$HOME/vms/qemu}")
hsrc=$(findmnt -n -o SOURCE -T "$img" 2>/dev/null)
hdisk=$(basename "${hsrc:-/dev/-}")
if [ -e "/sys/class/block/$hdisk/partition" ]; then
    hdisk=$(basename "$(dirname "$(readlink -f "/sys/class/block/$hdisk")")")
fi
[ -e "/sys/block/$hdisk/stat" ] || { echo "GRIO_LAP_FAIL the disk under $img is not a block device here: [$hsrc]"; exit 2; }
stamp=$(date -u +%Y%m%dT%H%M%SZ)
EV="/mxfs/evidence/guest_root_io/${stamp}_${ARM}_${CONFIG//\//-}_${GROUP}"
mkdir -p "$EV" || { echo "GRIO_LAP_FAIL cannot make $EV"; exit 2; }
MARK="GRIO-MARK-$stamp"
declare -A ADDR
for n in $nodes; do ADDR[$n]=$(tools/mxfs_lab.sh addr "$n"); done
echo "GRIO_LAP_START arm=$ARM config=$CONFIG group=$GROUP nodes=[$nodes] region_mib=$SZ host_disk=$hdisk image_dir=$img evidence=$EV $(date -u +%FT%TZ)"

MXFS_FORCE_PREP=1 ./run.sh "$CONFIG" "${RUNSEL[@]}" prep_cluster < /dev/null
prep_rc=$?
if [ "$prep_rc" != 0 ]; then
    echo "GRIO_LAP arm=$ARM config=$CONFIG group=$GROUP prep_rc=$prep_rc work_rc=- nodes=$nn sampled=0 host_samples=0 hung_nodes=- hung_tasks=- evidence=$EV $(date -u +%FT%TZ)"
    exit 3
fi

# the sampler onto every node, each guest's clock against the host's, and the mark
for n in $nodes; do
    a=${ADDR[$n]}
    (
        timeout 20 tools/mxfs_sshpass.sh "$a" SCP tests/guest_root_io_sampler.sh /root/grio_sampler.sh < /dev/null > "$EV/ship_$n.out" 2>&1
        echo "rc=$?" >> "$EV/ship_$n.out"
        h0=$(date +%s.%N)
        g=$(timeout 10 tools/mxfs_sshpass.sh "$a" "rm -f /root/grio_samples.txt /root/grio_stop; date +%s.%N; echo '$MARK' > /dev/kmsg" < /dev/null 2>/dev/null | head -1)
        h1=$(date +%s.%N)
        echo "CLOCK $n host_before=$h0 guest=${g:--} host_after=$h1" > "$EV/clock_$n.txt"
    ) &
done
wait
cat "$EV"/clock_*.txt

declare -A DEV
raw_ok=1
if [ "$ARM" = raw ]; then
    # each node's LUN path from its live mount, before anything is taken down
    for n in $nodes; do
        DEV[$n]=$(timeout 10 tools/mxfs_sshpass.sh "${ADDR[$n]}" "findmnt -n -o SOURCE $MNT" < /dev/null 2>/dev/null | head -1)
        sz=$(timeout 10 tools/mxfs_sshpass.sh "${ADDR[$n]}" "blockdev --getsize64 ${DEV[$n]:-/nonexistent}" < /dev/null 2>/dev/null | head -1)
        echo "RAWDEV $n dev=${DEV[$n]:--} bytes=${sz:--}"
        case ${DEV[$n]} in /dev/*) ;; *) raw_ok=0 ;; esac
        case $sz in ''|*[!0-9]*) raw_ok=0 ;; *) [ "$sz" -ge $(( (nn * SZ) * 1048576 )) ] || raw_ok=0 ;; esac
    done
    # every node unmounted at once, then the module unloaded, each bounded with its own rc
    for n in $nodes; do
        ( timeout 60 tools/mxfs_sshpass.sh "${ADDR[$n]}" "timeout 55 umount $MNT; echo umount_rc=\$?; timeout 15 rmmod mxfs; echo rmmod_rc=\$?; test -e /sys/module/mxfs && echo loaded=1 || echo loaded=0; findmnt -n $MNT > /dev/null && echo mounted=1 || echo mounted=0" \
            < /dev/null > "$EV/takedown_$n.out" 2>&1; echo "ssh_rc=$?" >> "$EV/takedown_$n.out" ) &
    done
    wait
    for n in $nodes; do
        echo "TAKEDOWN $n $(tr '\n' ' ' < "$EV/takedown_$n.out")"
        grep -q '^loaded=0' "$EV/takedown_$n.out" && grep -q '^mounted=0' "$EV/takedown_$n.out" || raw_ok=0
    done
    if [ "$raw_ok" != 1 ]; then
        echo "GRIO_LAP arm=$ARM config=$CONFIG group=$GROUP prep_rc=$prep_rc work_rc=- nodes=$nn sampled=0 host_samples=0 hung_nodes=- hung_tasks=- evidence=$EV raw=INVALID $(date -u +%FT%TZ)"
        exit 5
    fi
fi

# the samplers, from before the workload to after it
rm -f "$EV/host_stop"
tests/guest_root_io_host_sampler.sh "$EV/host.txt" 1 "$SAMPLE_S" "$EV/host_stop" "$hdisk" $nodes < /dev/null > /dev/null 2>&1 &
hpid=$!
starts=
# latency probes (tests/guest_root_io_sampler.sh): a root-filesystem fsync probe on every guest; in
# the raw arm a 4 KiB O_DIRECT|O_DSYNC probe on the first node's raw LUN, 64 MiB past the last fio
# region, only when the device is that large (no filesystem is on it there: mxfs.ko is unloaded)
first=${nodes%% *}
PROBE_OFF_MIB=$(( nn * SZ + 64 ))
for n in $nodes; do
    penv="GRS_ROOT_PROBE=1"
    if [ "$ARM" = raw ] && [ "$n" = "$first" ]; then
        psz=$(timeout 10 tools/mxfs_sshpass.sh "${ADDR[$n]}" "blockdev --getsize64 ${DEV[$n]}" < /dev/null 2>/dev/null | head -1)
        case $psz in
            ''|*[!0-9]*) echo "GRIO_NOTE no LUN probe: size of ${DEV[$n]} unread" ;;
            *) if [ "$psz" -gt $(( (PROBE_OFF_MIB + 1) * 1048576 )) ]; then
                   penv="$penv GRS_LUN_PROBE_DEV=${DEV[$n]} GRS_LUN_PROBE_OFF_MIB=$PROBE_OFF_MIB"
                   echo "GRIO_PROBE lun node=$n dev=${DEV[$n]} off_mib=$PROBE_OFF_MIB bytes=$psz"
               else
                   echo "GRIO_NOTE no LUN probe: ${DEV[$n]} is $psz bytes, the probe offset is $PROBE_OFF_MIB MiB"
               fi ;;
        esac
    fi
    timeout 10 tools/mxfs_sshpass.sh "${ADDR[$n]}" "rm -f /root/grio_samples.txt.probe; $penv nohup setsid bash /root/grio_sampler.sh /root/grio_samples.txt 1 $SAMPLE_S /root/grio_stop < /dev/null > /dev/null 2>&1 &" < /dev/null > "$EV/sampler_start_$n.out" 2>&1 &
    starts="$starts $!"
done
for j in $starts; do wait "$j"; done
sleep 3

work_rc=0
if [ "$ARM" = mxfs ]; then
    MXFS_KEEP_ARTIFACTS=1 ./run.sh "$CONFIG" "${RUNSEL[@]}" sustained_io < /dev/null
    work_rc=$?
else
    # rank = the node's place in the group's list; the region never crosses another node's.
    # Waits only for its own jobs: a bare wait would also wait out the host sampler.
    # Bounds: the fill lays down N x size (2 GiB at 8 nodes) on a disk the record measured
    # writing 346-474 MB/s under this row, ~6 s, x2 = 12 s, + ssh and fio start-up ~5 s, x2 =
    # 10 s -> 25 s (one per node in parallel); a 60 s timed phase + the same 10 s -> 70 s.
    phase() {
        local name=$1 job=$2 bound=$3 r=0 n pids=
        for n in $nodes; do
            ( timeout "$bound" tools/mxfs_sshpass.sh "${ADDR[$n]}" "fio --name=grio_$name --filename=${DEV[$n]} --offset=$(( r * SZ ))m --size=${SZ}m $job --bs=1m --ioengine=libaio --direct=1 --iodepth=32 --output-format=terse --terse-version=3" \
                < /dev/null > "$EV/fio_${name}_$n.txt" 2>&1; echo "rc=$?" >> "$EV/fio_${name}_$n.txt" ) &
            pids="$pids $!"
            r=$((r + 1))
        done
        for j in $pids; do wait "$j"; done
        echo "RAWPHASE $name $(date -u +%FT%TZ) $(for n in $nodes; do printf '%s:%s ' "$n" "$(tail -1 "$EV/fio_${name}_$n.txt")"; done)"
    }
    phase fill "--rw=write" 25
    phase seq_write "--rw=write --time_based --runtime=60" 70
    phase seq_read "--rw=read --time_based --runtime=60" 70
    for n in $nodes; do
        for p in fill seq_write seq_read; do
            [ "$(tail -1 "$EV/fio_${p}_$n.txt")" = rc=0 ] || work_rc=1
        done
    done
fi
sleep 3

# stop the samplers, pull every guest's samples and kernel log from the mark
touch "$EV/host_stop"
pulls=
for n in $nodes; do
    a=${ADDR[$n]}
    (
        timeout 10 tools/mxfs_sshpass.sh "$a" "touch /root/grio_stop" < /dev/null > /dev/null 2>&1
        sleep 3
        timeout 15 tools/mxfs_sshpass.sh "$a" "cat /root/grio_samples.txt" < /dev/null > "$EV/grs_$n.txt" 2>/dev/null
        timeout 15 tools/mxfs_sshpass.sh "$a" "cat /root/grio_samples.txt.probe 2>/dev/null" < /dev/null 2>/dev/null \
            | grep -a '^P[RL]' > "$EV/grp_$n.txt"
        timeout 15 tools/mxfs_sshpass.sh "$a" "dmesg" < /dev/null 2>/dev/null \
            | awk -v m="$MARK" 'index($0, m) {keep = 1} keep' | gzip -1 > "$EV/kmsg_$n.txt.gz"
    ) &
    pulls="$pulls $!"
done
for j in $pulls; do wait "$j"; done
for k in 1 2 3 4 5 6 7 8 9 10; do kill -0 "$hpid" 2>/dev/null || break; sleep 1; done
kill -0 "$hpid" 2>/dev/null && { kill "$hpid" 2>/dev/null; echo "GRIO_NOTE host sampler did not stop on its stop file; killed"; }

sampled=0
for n in $nodes; do grep -q '^S ' "$EV/grs_$n.txt" 2>/dev/null && sampled=$((sampled + 1)); done
hs=$(grep -c '^H ' "$EV/host.txt" 2>/dev/null); hs=${hs:-0}
python3 tests/guest_root_io_grade.py "$EV" > "$EV/grade.txt" 2>&1
grc=$?
cat "$EV/grade.txt"
hung_nodes=$(sed -n 's/^GRIO_SUM .*hung_nodes=\([0-9]*\).*/\1/p' "$EV/grade.txt"); hung_nodes=${hung_nodes:--}
hung_tasks=$(sed -n 's/^GRIO_SUM .*hung_tasks=\([0-9]*\).*/\1/p' "$EV/grade.txt"); hung_tasks=${hung_tasks:--}
echo "GRIO_LAP arm=$ARM config=$CONFIG group=$GROUP prep_rc=$prep_rc work_rc=$work_rc nodes=$nn sampled=$sampled host_samples=$hs hung_nodes=$hung_nodes hung_tasks=$hung_tasks grade_rc=$grc evidence=$EV $(date -u +%FT%TZ)"
[ "$sampled" = "$nn" ] && [ "$hs" -gt 0 ] || exit 4
exit 0
