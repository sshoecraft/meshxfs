#!/bin/bash
# Proxmox guest workloads of the comparison benchmark (bench/README.md, "Workloads"): how fast a
# VM runs with its disk on the row's filesystem, the only numbers that count on Proxmox (owner,
# 2026-11-02).  The row's filesystem is mounted on the physical pair at <mnt> by the driver
# (harness/row.sh: /mnt/pve/<storage>); this makes it a Proxmox directory storage named
# <device>-<row> (CB_STORE, e.g. qnap-gfs2, drbd-mxfs-tcp) and drives guest VMs on it.  Every
# filesystem, MeshXFS included, is a plain directory storage here, as OCFS2 and GFS2 admins run
# theirs: the MeshXFS plugin only adds mount management and hands every volume operation to the
# stock directory code (frontend/proxmox/MXFSPlugin.pm), so the VM's disk is the same file either
# way.  Runs on clyde; every Proxmox command runs on the pair.
#
#   wl/guests.sh guests-<G> <outdir> <mnt> <node>...
#
# One repetition, G guests (spread evenly over the row's nodes):
#   provision    a full clone of the source VM per guest, qcow2 on the storage (Proxmox's default
#                metadata preallocation), one after another on the first node as an administrator
#                makes them; each timed.  No linked clones: a linked clone is an empty qcow2
#                overlay over its template, so its first writes measure overlay allocation and
#                copy-on-write, not a VM disk in use, and production VMs are full clones
#   boot         all guests started; time until every one answers ssh
#   first-write  every guest writes its whole fio file once, all at one agreed second, timed and
#                kept as its own number (the cost of a disk's first write: qcow2 cluster and
#                filesystem extent allocation); never part of the phases below
#   guest-io     fio inside every guest at once on the blocks just written (seq write/read 1M,
#                rand write/read 4K, O_DIRECT on the guest disk), one JSON per guest: steady state
#   migrate      (2 nodes) guest 1 live-migrated to the other node and back while it writes;
#                each migration's time and the longest gap in its write log
#   snapshot     qm snapshot and delsnapshot of guest 1, timed; backup: vzdump of guest 1, timed
# Results: <outdir>/timings.txt (one "<name> <seconds>" per line),
# <outdir>/io.g<k>.<phase>.json (phase first_write, seq_write, seq_read, rand_write, rand_read),
# <outdir>/migrate.iops.log, <outdir>/pve.log.  report.py tables them (guests-*).
#
# Env:
#   CMPBENCH_GUEST_SRC=100    the osimager-built source VM, ubuntu-24-latest (on the first node)
#   CMPBENCH_GUEST_IO_SIZE=1g file each guest's fio phases run on

set -u
WL="$1"; OUT="$2"; MNT="$3"; shift 3
NODES=("$@")
N=${#NODES[@]}
G="${WL#guests-}"
case "$G" in ''|*[!0-9]*) echo "CMPBENCH_GUESTS_FAIL: workload is guests-<count>, not $WL"; exit 2 ;; esac
# A guest slot's MAC and SMBIOS UUID end in its two-digit number (below).
[ "$G" -ge 1 ] && [ "$G" -le 99 ] || { echo "CMPBENCH_GUESTS_FAIL: 1 to 99 guests, not $G"; exit 2; }

SRC="${CMPBENCH_GUEST_SRC:-100}"
# CMPBENCH_GUEST_FORMAT: the clones' disk format, qcow2 (default) or raw.  CetraFS rows run raw, the
# default of CetraFS's own Proxmox plugin (pve-storage-cetrafs); a raw image on a directory-type
# storage has no Proxmox snapshots, so that step is recorded as unsupported.
FORMAT="${CMPBENCH_GUEST_FORMAT:-qcow2}"
case "$FORMAT" in qcow2|raw) ;; *) echo "CMPBENCH_GUESTS_FAIL: CMPBENCH_GUEST_FORMAT is qcow2 or raw, not $FORMAT"; exit 2 ;; esac
IO_SIZE="${CMPBENCH_GUEST_IO_SIZE:-1g}"
: "${CB_SSH:?CB_SSH (the node ssh command) must be set by the driver}"
STORE="${CB_STORE:?CB_STORE (the row storage name, <device>-<row>) must be set by the driver}"
TID=9099                    # the template of the linked-clone runs before 0.90.137: removed if left
ID0=9100                    # guests are ID0+1 .. ID0+G
# The measured window starts 15 s in.  At 5 s, eight guests' 4 KiB random writes on p-drbd
# (one host, its SSD under DRBD) still ran a write-back burst into the window's first 2-3 seconds,
# then settled at ~14.7-15.0k IOPS a second; how much burst spilled in set the result (two rows:
# 14,749 and 17,350 IOPS; per-second logs: 25,448 and 18,980 in one run's first seconds, 18,596
# and 12,390 in another's, 2026-11-03).
RAMP=${CMPBENCH_GUEST_RAMP:-15}          # diagnostic overrides only: CMPBENCH_GUEST_RAMP/RUNTIME
# 120 s measured.  On p-drbd, two guests' 4 KiB random writes alternate between two rates, ~25.8k
# and ~12.9k IOPS, for 4-30 s at a time (the host's DRBD replication at 108 MB/s, the 1 GbE
# link full, then at 54 MB/s), switching at offsets set by how much has been written: a 30 s
# window took a different mix of the two each row (17,511 / 15,211 IOPS), and 120 s windows of
# two rows gave 19,393 / 19,676 (per-second logs, 2026-11-03).
RUNTIME=${CMPBENCH_GUEST_RUNTIME:-120}
BOOT_S=180                  # every guest answers ssh within this
MIG_IO_S=90                 # the writer's runtime around a migration

mkdir -p "$OUT" || exit 2
T="$OUT/timings.txt"
: > "$T"

# on <timeout> <host> <cmd>
on() {
    local t="$1" h="$2"; shift 2
    timeout "$t" "$CB_SSH" "$h" "$*" < /dev/null 2>&1 | grep -avE '^Warning:|^Unauthorized|^If you'
    return "${PIPESTATUS[0]}"
}
fail() { echo "CMPBENCH_GUESTS_FAIL: $*"; exit 1; }
now() { date +%s.%N; }
since() { echo "$(now) $1" | awk '{printf "%.2f", $1 - $2}'; }
# timed <name> <timeout> <host> <cmd>: run it, record its wall time
timed() {
    local name="$1" t="$2" h="$3" t0 rc; shift 3
    t0=$(now)
    on "$t" "$h" "$*" >> "$OUT/pve.log"; rc=$?
    echo "$name $(since "$t0")" >> "$T"
    [ "$rc" = 0 ] || fail "$name: rc=$rc on $h ($*): $(tail -2 "$OUT/pve.log" | tr '\n' ' ')"
}

# Proxmox node names (qm migrate takes the name, not the address).
PNAME=()
for n in "${NODES[@]}"; do
    nm=$(on 30 "$n" "hostname -s" | tail -1)
    [ -n "$nm" ] || fail "no hostname from $n"
    PNAME+=("$nm")
done
H1=${NODES[0]}

# The guest's node index for guest g (1-based): round robin over the nodes.
home() { echo $(( ($1 - 1) % N )); }

cleanup() {
    local g
    for ((g = 1; g <= G; g++)); do
        for n in "${NODES[@]}"; do
            on 120 "$n" "qm status $((ID0 + g)) >/dev/null 2>&1 && { qm stop $((ID0 + g)) --skiplock 1 >/dev/null 2>&1; qm destroy $((ID0 + g)) --purge 1 --skiplock 1; }" >> "$OUT/pve.log"
        done
    done
    on 120 "$H1" "qm status $TID >/dev/null 2>&1 && qm destroy $TID --purge 1" >> "$OUT/pve.log"
    on 60 "$H1" "rm -f /var/lib/vz/dump/vzdump-qemu-$((ID0 + 1))-*; pvesm status --storage $STORE >/dev/null 2>&1 && pvesm remove $STORE" >> "$OUT/pve.log"
}
trap cleanup EXIT
trap 'exit 143' TERM

# --- storage: the row's mount as a directory storage, shared when the row is.
cleanup
shared=0; [ "$N" -gt 1 ] && shared=1
nodelist=$(IFS=,; echo "${PNAME[*]}")
on 60 "$H1" "pvesm add dir $STORE --path $MNT --content images --shared $shared --is_mountpoint yes --nodes $nodelist" >> "$OUT/pve.log" \
    || fail "pvesm add dir $STORE: $(tail -2 "$OUT/pve.log" | tr '\n' ' ')"
for n in "${NODES[@]}"; do
    on 30 "$n" "pvesm status --storage $STORE | grep -q ' active '" || fail "storage $STORE not active on $n"
done
echo "STORAGE $STORE path=$MNT shared=$shared nodes=$nodelist" >> "$OUT/pve.log"

# --- provision: a full clone per guest.
for ((g = 1; g <= G; g++)); do
    # A fixed MAC and SMBIOS UUID per guest slot: the guest derives its machine-id, and so its
    # DHCP client id, from the UUID, so slot g takes the same lease every run and the benchmark
    # never holds more of the LAN's addresses than it has slots (random identities drained the
    # router's pool).  Slots 1-9 keep the identities the runs before 0.90.137 used.
    mac=$(printf 'BC:24:11:CB:00:%02X' "$g"); uuid=$(printf '6d78f5b1-0000-4000-8000-0000000000%02d' "$g")
    timed "provision_full_clone.g$g" 900 "$H1" "qm clone $SRC $((ID0 + g)) --full 1 --storage $STORE --format $FORMAT --name cmpbench-g$g && qm set $((ID0 + g)) --net0 virtio=$mac,bridge=vmbr0 --smbios1 uuid=$uuid"
    # CMPBENCH_GUEST_AIO=<native|threads|io_uring>: the guest disk's QEMU aio mode (Proxmox 9's default
    # is io_uring).  Set on the disk line after the clone and recorded; unset, the default stands.
    if [ -n "${CMPBENCH_GUEST_AIO:-}" ]; then
        on 60 "$H1" "v=\$(qm config $((ID0 + g)) | sed -n 's/^virtio0: //p'); qm set $((ID0 + g)) --virtio0 \"\${v},aio=$CMPBENCH_GUEST_AIO\" && qm config $((ID0 + g)) | grep '^virtio0:'" >> "$OUT/pve.log" \
            || fail "set aio=$CMPBENCH_GUEST_AIO on g$g's disk"
        echo "GUEST_AIO g$g $CMPBENCH_GUEST_AIO" >> "$OUT/pve.log"
    fi
    # what the clone took on the storage: its directory's allocated KiB and apparent KiB, and the
    # storage's used and free KiB after it (eight clones of a 4.2 GiB-allocated source ran a 50 GiB
    # QNAP LUN out of space on the eighth)
    sp=$(on 30 "$H1" "echo dir_kib=\$(du -sk $MNT/images/$((ID0 + g)) | cut -f1) apparent_kib=\$(du -sk --apparent-size $MNT/images/$((ID0 + g)) | cut -f1) \$(df -k --output=used,avail $MNT | tail -1 | awk '{print \"used_kib=\" \$1 \" avail_kib=\" \$2}')" | tail -1)
    echo "SPACE g$g $sp" >> "$OUT/pve.log"
    # The first clone's measured size says whether the rest fit, with each guest's fio file
    # (IO_SIZE): a full clone of the 4.2 GiB-allocated source took 6.6 GiB on XFS over the QNAP's
    # 50 GiB LUN, and the eighth then ran out of space ten minutes in.  Refused here instead.
    if [ "$g" = 1 ]; then
        ck=$(sed -n 's/.*dir_kib=\([0-9]*\).*/\1/p' <<<"$sp"); av=$(sed -n 's/.*avail_kib=\([0-9]*\).*/\1/p' <<<"$sp")
        io_kib=$(numfmt --from=iec "${IO_SIZE^^}" 2>/dev/null | awk '{printf "%d", $1 / 1024}')
        need=$(( (G - 1) * ck + G * ${io_kib:-1048576} ))
        [ -n "$ck" ] && [ -n "$av" ] && [ "$av" -ge "$need" ] \
            || fail "storage $STORE cannot hold $G guests: one full clone took $((ck / 1024)) MiB, the rest and $G fio files need $((need / 1024)) MiB, $((av / 1024)) MiB free"
    fi
    h=$(home "$g")
    if [ "$h" != 0 ]; then
        timed "place_offline_migrate.g$g" 300 "$H1" "qm migrate $((ID0 + g)) ${PNAME[$h]}"
    fi
done

# --- boot: start everything, then wait for each guest's address and ssh.
declare -A GIP
t0=$(now)
for ((g = 1; g <= G; g++)); do
    h=$(home "$g")
    on 120 "${NODES[$h]}" "qm start $((ID0 + g))" >> "$OUT/pve.log" || fail "qm start $((ID0 + g)) on ${NODES[$h]}"
done
for ((g = 1; g <= G; g++)); do
    h=$(home "$g")
    ip=""
    while [ "$(since "$t0" | cut -d. -f1)" -lt "$BOOT_S" ]; do
        ip=$(on 15 "${NODES[$h]}" "qm agent $((ID0 + g)) network-get-interfaces 2>/dev/null" \
             | grep -o '"ip-address" *: *"192\.168\.[0-9.]*"' | head -1 | grep -o '192\.168\.[0-9.]*')
        [ -n "$ip" ] && on 15 "$ip" "true" > /dev/null 2>&1 && break
        # every 0.5 s: polled every 2 s, two rows' boot to ssh read 27.9 and 24.9 s
        ip=""; sleep 0.5
    done
    [ -n "$ip" ] || fail "guest $((ID0 + g)) did not answer ssh within ${BOOT_S}s"
    GIP[$g]=$ip
done
echo "boot_all_io $(since "$t0")" >> "$T"
for ((g = 1; g <= G; g++)); do echo "GUEST io g$g id=$((ID0 + g)) ip=${GIP[$g]}" >> "$OUT/pve.log"; done
# Clones of a source VM that kept its machine-id all get one DHCP lease: every "guest" is then the
# same machine, and every guest result is void.
[ "$(printf '%s\n' "${GIP[@]}" | sort -u | wc -l)" = "$G" ] \
    || fail "guests share an address ($(printf '%s ' "${GIP[@]}")): the source VM $SRC must have an empty /etc/machine-id so each clone gets its own"
for ((g = 1; g <= G; g++)); do
    on 20 "${GIP[$g]}" "command -v fio >/dev/null" || fail "guest g$g (${GIP[$g]}) has no fio: the source VM $SRC needs it installed"
done

# --- the same fio job in every guest at once.  Each guest starts at an agreed second, so they
#     overlap for the whole window.  first_write is untimed by fio's clock (size-bound, the whole
#     file once); the measured phases are time-bound with a ramp.
guest_job() {   # <name> <rw> <bs>
    if [ "$1" = first_write ]; then
        printf '[global]\nioengine=libaio\niodepth=16\ndirect=1\nfilename=/root/cmpbench.io\nsize=%s\npercentile_list=50:99:99.9\n[%s]\nrw=%s\nbs=%s\n' \
            "$IO_SIZE" "$1" "$2" "$3"
    else
        printf '[global]\nioengine=libaio\niodepth=32\ndirect=1\ntime_based=1\nramp_time=%s\nruntime=%s\nfilename=/root/cmpbench.io\nsize=%s\npercentile_list=50:99:99.9\n[%s]\nrw=%s\nbs=%s\n' \
            "$RAMP" "$RUNTIME" "$IO_SIZE" "$1" "$2" "$3"
        # diagnostic only: fio's IOPS once a second, kept beside the JSON (write_iops_log logs
        # every direction: reads too)
        [ "${CMPBENCH_GUEST_IOLOG:-0}" = 1 ] && printf 'log_avg_msec=1000\nwrite_iops_log=/root/cmpbench.%s\n' "$1"
    fi
}
# hoststat_start <name> <seconds> / hoststat_stop <name>: diagnostic only (CMPBENCH_GUEST_IOLOG=1),
# each node's (or each of CMPBENCH_HOSTSTAT_HOSTS: a one-host row's DRBD peer too) disk and DRBD counters (/proc/diskstats) and vmbr0's byte counters once a second
# through a phase, to tell a drive slowing mid-run from replication sharing the hosts' one link.
hoststat_start() {
    [ "${CMPBENCH_GUEST_IOLOG:-0}" = 1 ] || return 0
    local n
    for n in ${CMPBENCH_HOSTSTAT_HOSTS:-${NODES[*]}}; do
        on 20 "$n" "rm -f /root/cmpbench_hoststat.$1; nohup sh -c 'i=0; while [ \$i -lt $2 ]; do echo T \$(date +%s.%N); grep -E \" (sd[a-z]|drbd[0-9]+|nvme[0-9]n[0-9]) \" /proc/diskstats; grep vmbr0 /proc/net/dev; i=\$((i + 1)); sleep 1; done' > /root/cmpbench_hoststat.$1 2>&1 &" > /dev/null
    done
}
hoststat_stop() {
    [ "${CMPBENCH_GUEST_IOLOG:-0}" = 1 ] || return 0
    local n g
    for n in ${CMPBENCH_HOSTSTAT_HOSTS:-${NODES[*]}}; do on 30 "$n" "cat /root/cmpbench_hoststat.$1" > "$OUT/hoststat.$1.$n"; done
    for ((g = 1; g <= G; g++)); do on 30 "${GIP[$g]}" "cat /root/cmpbench.$1_iops.1.log 2>/dev/null" > "$OUT/iops.g$g.$1.log"; done
}
io_phase() {   # <name> <rw> <bs> <bound_s>
    local name="$1" bound="$4" g at pids=() t0
    at=$(( $(date +%s) + 5 ))
    guest_job "$1" "$2" "$3" > "$OUT/job.$name.fio"
    for ((g = 1; g <= G; g++)); do
        ( timeout 60 "$CB_SSH" "${GIP[$g]}" SCP "$OUT/job.$name.fio" /root/cmpbench.$name.fio < /dev/null > /dev/null 2>&1 &&
          on "$bound" "${GIP[$g]}" "sleep \$(( $at - \$(date +%s) )); fio --output-format=json /root/cmpbench.$name.fio" \
            > "$OUT/io.g$g.$name.json" ) &
        pids+=($!)
    done
    t0=$(now)
    [ "$name" = first_write ] || hoststat_start "$name" $((RAMP + RUNTIME + 10))
    for p in "${pids[@]}"; do wait "$p"; done
    [ "$name" = first_write ] && echo "first_write_all $(since "$t0")" >> "$T"
    [ "$name" = first_write ] || hoststat_stop "$name"
    for ((g = 1; g <= G; g++)); do
        grep -q '"jobname"' "$OUT/io.g$g.$name.json" || fail "guest g$g $name: no fio result: $(tail -2 "$OUT/io.g$g.$name.json" | tr '\n' ' ')"
    done
}
# The first write of a fresh 1 GiB file at the slowest storage's pace (the QNAP over 1 GbE, shared
# by every guest) runs well inside 300 s; a write still going then is a hang, not a result.
io_phase first_write write 1m 300
io_phase seq_write write 1m $((RAMP + RUNTIME + 60))
io_phase seq_read read 1m $((RAMP + RUNTIME + 60))
io_phase rand_write randwrite 4k $((RAMP + RUNTIME + 60))
io_phase rand_read randread 4k $((RAMP + RUNTIME + 60))

# --- migrate: guest 1 live to the other node while it writes.  fio logs its
#     write IOPS every 100 ms; the longest run of empty intervals is the stall.
if [ "$N" -gt 1 ]; then
    on 20 "${GIP[1]}" "rm -f /root/cmpbench.mig_iops.1.log; nohup fio --name=mig --filename=/root/cmpbench.io --size=$IO_SIZE --rw=randwrite --bs=4k --direct=1 --ioengine=libaio --iodepth=8 --time_based=1 --runtime=$MIG_IO_S --log_avg_msec=100 --write_iops_log=/root/cmpbench.mig --output=/root/cmpbench.mig.out >/dev/null 2>&1 &" \
        || fail "guest g1: migration writer start"
    sleep 10
    timed migrate_live 600 "$H1" "qm migrate $((ID0 + 1)) ${PNAME[1]} --online 1"
    on $((MIG_IO_S + 30)) "${GIP[1]}" "while pidof fio >/dev/null; do sleep 1; done; cat /root/cmpbench.mig_iops.1.log" > "$OUT/migrate.iops.log"
    # The longest time between two 100 ms intervals that both carried writes
    # (0.10 when the writer never stopped), whether fio logged the empty
    # intervals as zeros or left them out.
    awk -F, 'BEGIN { ln = -1; gap = 0 } NF > 1 && $2 + 0 > 0 { t = $1 + 0; if (ln >= 0 && t - ln > gap) gap = t - ln; ln = t }
             END { printf "migrate_max_write_gap %.2f\n", gap / 1000 }' "$OUT/migrate.iops.log" >> "$T"
    timed migrate_back_live 600 "${NODES[1]}" "qm migrate $((ID0 + 1)) ${PNAME[0]} --online 1"
fi

# --- snapshot and backup of guest 1 (on the first node again).  A snapshot and its deletion take
#     1-2 s, where ssh and qm start-up moved one row's figure 8% from the next: five of each,
#     reported by their median (report.py).
if [ "$FORMAT" = raw ]; then
    echo "SNAPSHOT unsupported: a raw image on a directory-type storage has no Proxmox snapshots" >> "$OUT/pve.log"
else
    for k in 1 2 3 4 5; do
        timed "snapshot_create.$k" 600 "$H1" "qm snapshot $((ID0 + 1)) cmpbench"
        timed "snapshot_delete.$k" 600 "$H1" "qm delsnapshot $((ID0 + 1)) cmpbench"
    done
fi
# The backup goes to the host's own disk, so the storage under test is only read.  By directory,
# not by storage: the pair's `local` storage holds snippets only, and vzdump refuses a storage
# without backup content ("can't use storage 'local' for backups - wrong content type"), which
# failed the first run to reach this step.  cleanup removes the file.
# three backups, reported by their median: one backup each, two rows read 26.1 and 24.5 s
for k in 1 2 3; do
    timed "backup_vzdump.$k" 1800 "$H1" "vzdump $((ID0 + 1)) --dumpdir /var/lib/vz/dump --mode snapshot --compress zstd && rm -f /var/lib/vz/dump/vzdump-qemu-$((ID0 + 1))-*"
done
echo "GUESTS_OK G=$G nodes=${NODES[*]} storage=$STORE"
exit 0
