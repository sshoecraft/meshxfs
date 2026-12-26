#!/bin/bash
# caw_relall_wall_lap.sh — how long a clean CAW unmount's release of its lock
# slots takes at a held-slot count the lap sets, and does it stay a clean
# departure?
#
# D-2CAWMPATH-CHK-CLEAN-UMOUNT-STUCK-60S-IN-CAW-RELEASE-ALL-ON-A-FUA-READ: the
# release-all reads and CASes every slot the node holds, so its wall grows with
# the held count.  lapq_gcr3w4 measured the fixed 8 threads at ~384-390 ms a
# slot per thread under its forcing (host disk saturated, every slot read
# delayed 200 ms), 379-380 slots in 17.8-18.2 s.  Those counts came from
# whatever alloc_witness happened to leave held (379 under load, 485-548 at no
# load), so no lap could grade the wall at a chosen count.  This one sets it:
# each node creates NHOLD files in a directory of its own (a create leaves the
# new inode's grant cached on the creator until a peer asks for it), then the
# nodes unmount one after the other and each one's P-CAW-RELALL-WALL is read.
#
# Precondition: the volume mounted at /mnt/shared on both nodes with the module
# under test loaded, i.e. './run.sh 2/disk/caw/<attach> --pool prep_cluster' as
# the lap before, inside the lap queue that holds the pool nodes.  The volume is
# left unmounted (the next lap is a forced prep).
#
# Each lap:
#   1. each node's /dev/kmsg followed into /root from a start mark to an end mark
#   2. on both nodes, set and read back, through /sys/module/mxfs/parameters:
#        caw_relall_slots_per_thread=$SPT (when SPT is set)
#        caw_relall_threads_cap=$CAP      (when CAP is set)
#        sb_recount_window=$RECOUNT_WIN   (when RECOUNT_WIN is set)
#        dl_relinquish_read_threads=$RELINQ_THREADS (when RELINQ_THREADS is set)
#        statfs_fold_unmount_stop=$STATFS_STOP (when STATFS_STOP is set)
#        caw_inject_relall_rd_delay_ms=$RD_DELAY (default 0)
#      a switch left unset prints the module's loaded value (want=-)
#      a value that does not read back VOIDS the lap (the arm did not take)
#   3. the seed: both nodes at once, NHOLD empty files each in
#      /mnt/shared/relall_<node>, bounded by SEED_S
#   4. LOAD=1: a host-side read of a free pool LUN's image (fio --readonly,
#      O_DIRECT, sequential 1 MiB at QD16, as tests/fourkn_merge_disk_load_ab.sh),
#      started after the seed so it covers the unmounts only; iostat -x for sda
#      the whole lap
#   5. node 1 then node 2: 'umount /mnt/shared', timed on the node, bounded by
#      UMOUNT_BUDGET + 30 s (an overrun is a finding, never retried)
#   6. the load stopped, the kernel logs collected
#
# Grading, one line a node, then RESULT:
#   VOID   a parameter did not read back; a seed short of NHOLD files; no
#          P-CAW-RELALL-WALL in a node's log; its rd_delay_ms not RD_DELAY;
#          slots < HOLD_MIN on a node (the count this lap exists to set was not
#          reached); LOAD=1 without LOAD-SAW-SATURATION over the unmounts
#   FAIL   an unmount >= UMOUNT_BUDGET s or with rc != 0; owed or lost > 0; no
#          'departed clean'; P257-RELEASEALL-LOST, P259-DEPART-UNCLEAN, BUG:,
#          Oops or 'blocked for more than' in the lap's window; a P-HB-SLOW beat
#          with write_ms >= 2000 (the heartbeat's own I/O bound) on either node
#          ('lease suspended/expired' lines are printed, not graded here: a
#          departing node's own teardown may print them)
#   PASS   otherwise
# The wall's ms per slot is printed (ms x threads / slots) for the queue's READ
# to grade; this script judges only the clauses above.
#
# Bounds: followers 10 s to start and 30 s to collect; a parameter write 15 s;
# the seed SEED_S (default 120: 800 creates at the ~75 ms each a loaded CAW
# create can take is 60 s, x2); each unmount UMOUNT_BUDGET + 30 (default 30:
# the release stall limit); the load stops with the lap.
#
# Each NODE line also prints the unmount's two serial read phases outside the
# release-all: recount_ms (P-SB-RECOUNT-WALL) and relinq_ms (P-RELINQ-WALL).
#
# Usage: MXFS_NODE_LIST=<n1,n2> [LOAD=0|1] [RD_DELAY=ms] [SPT=n] [CAP=n]
#        [RECOUNT_WIN=n] [RELINQ_THREADS=n] [STATFS_STOP=0|1]
#        [NHOLD=800] [HOLD_MIN=600] [SEED_S=120] [UMOUNT_BUDGET=30]
#        tests/caw_relall_wall_lap.sh <label>
# Exit: 0 PASS, 1 FAIL, 3 VOID, 2 could not set up.
# host_load_lock: self
# The host-wide load lock (tests/lib/host_load_lock.sh): EXCLUSIVE for the whole lap when LOAD=1 (its host fio), SHARED
# otherwise, so its load never runs beside another lane's lap.  HOSTLOAD_LOCK=0: the control.
if [ "${HOSTLOAD_LOCK_SELF:-}" != "$0" ]; then
    hll_mode=shared; [ "${LOAD:-0}" = 1 ] && hll_mode=exclusive
    exec "$(dirname "$0")/lib/host_load_lock.sh" with "$hll_mode" "$(basename "$0") $*" "$0" "$@"
fi
set -u
LABEL=${1:?label}
NL=${MXFS_NODE_LIST:?MXFS_NODE_LIST: the pool nodes (a lap queue with #@pool 2 sets it)}
N1=${NL%%,*}; N2=${NL#*,}; N2=${N2%%,*}
LOAD=${LOAD:-0}
RD_DELAY=${RD_DELAY:-0}
SPT=${SPT:-}
CAP=${CAP:-}
RECOUNT_WIN=${RECOUNT_WIN:-}
RELINQ_THREADS=${RELINQ_THREADS:-}
STATFS_STOP=${STATFS_STOP:-}
NHOLD=${NHOLD:-800}
HOLD_MIN=${HOLD_MIN:-600}
SEED_S=${SEED_S:-120}
UMOUNT_BUDGET=${UMOUNT_BUDGET:-30}
HERE=$(cd "$(dirname "$0")" && pwd)
REPO=$HERE
while [ "$REPO" != / ] && [ ! -f "$REPO/tools/mxfs_lab.sh" ]; do REPO=$(dirname "$REPO"); done
[ -f "$REPO/tools/mxfs_lab.sh" ] || { echo "RESULT: ABORT label=$LABEL stage=root"; exit 2; }
cd "$REPO" || exit 2
. tools/mxfs_lab.sh
SSH=tools/mxfs_sshpass.sh
OUT=/mxfs/evidence/$(date -u +%Y%m%dT%H%M%SZ)_relallwall_$LABEL
mkdir -p "$OUT"
exec > >(tee -a "$OUT/run.log") 2>&1
on() { timeout "$3" "$SSH" "$(lab_addr "$1")" "$2" </dev/null 2>&1 | grep -avE '^Warning:|^Unauthorized|^If you|^$'; }
MARK="RELALLWALL-$LABEL-$$"
KL=/root/relallwall.$LABEL.$$.kmsg
P=/sys/module/mxfs/parameters
echo "=== caw_relall_wall_lap label=$LABEL nodes=$N1,$N2 load=$LOAD rd_delay=$RD_DELAY spt=${SPT:-module} cap=${CAP:-module} nhold=$NHOLD hold_min=$HOLD_MIN umount_budget=${UMOUNT_BUDGET}s out=$OUT $(date -u +%FT%TZ) ==="

stopped=0
stop_all() {
    local n
    [ "$stopped" = 1 ] && return 0
    stopped=1
    [ -n "${FIOPID:-}" ] && kill "$FIOPID" 2>/dev/null
    [ -n "${IOSPID:-}" ] && kill "$IOSPID" 2>/dev/null
    for n in "$N1" "$N2"; do
        on "$n" "echo '$MARK-END' > /dev/kmsg; sleep 1; kill \$(cat $KL.pid 2>/dev/null) 2>/dev/null; awk '/$MARK\$/{f=1} f' $KL | cut -c1-900; echo KMSG_END; rm -f $KL $KL.pid" 30 > "$OUT/kmsg_$n.txt"
    done
}
trap stop_all EXIT

for n in "$N1" "$N2"; do
    on "$n" "rm -f $KL $KL.pid; nohup setsid sh -c 'echo \$\$ > $KL.pid; exec cat /dev/kmsg > $KL' > /dev/null 2>&1 < /dev/null &
        sleep 1; echo $MARK > /dev/kmsg; sleep 1; echo FOLLOW_MARK=\$(grep -c '$MARK\$' $KL); grep -c ' /mnt/shared mxfs ' /proc/mounts | sed 's/^/MOUNTED=/'" 10 > "$OUT/follow_$n.txt"
    grep -q '^FOLLOW_MARK=1$' "$OUT/follow_$n.txt" || { echo "ABORT: $n's kernel-log follower did not start: $(tr '\n' ' ' < "$OUT/follow_$n.txt")"; echo "RESULT: ABORT label=$LABEL stage=follow evidence=$OUT"; exit 2; }
    grep -q '^MOUNTED=1$' "$OUT/follow_$n.txt" || { echo "ABORT: $n does not have /mnt/shared mounted as mxfs (the lap before must be a --pool prep_cluster)"; echo "RESULT: ABORT label=$LABEL stage=mounted evidence=$OUT"; exit 2; }
done

# 2. the arm's parameters, set and read back on both nodes
void=""
setp=""
[ -n "$SPT" ] && setp="$setp caw_relall_slots_per_thread=$SPT"
[ -n "$CAP" ] && setp="$setp caw_relall_threads_cap=$CAP"
[ -n "$RECOUNT_WIN" ] && setp="$setp sb_recount_window=$RECOUNT_WIN"
[ -n "$RELINQ_THREADS" ] && setp="$setp dl_relinquish_read_threads=$RELINQ_THREADS"
[ -n "$STATFS_STOP" ] && setp="$setp statfs_fold_unmount_stop=$STATFS_STOP"
setp="$setp caw_inject_relall_rd_delay_ms=$RD_DELAY"
for n in "$N1" "$N2"; do
    cmd=""
    for kv in $setp; do
        k=${kv%%=*}; v=${kv#*=}
        cmd="$cmd if [ -w $P/$k ]; then echo $v > $P/$k; echo PARAM $k=\$(cat $P/$k) want=$v; else echo PARAM $k=missing want=$v; fi;"
    done
    # a switch the arm leaves to the module still prints what the module loaded (want=-), so a row run on the
    # default shows which default it ran
    [ -z "$SPT" ] && cmd="$cmd echo PARAM caw_relall_slots_per_thread=\$(cat $P/caw_relall_slots_per_thread 2>/dev/null) want=-;"
    [ -z "$CAP" ] && cmd="$cmd echo PARAM caw_relall_threads_cap=\$(cat $P/caw_relall_threads_cap 2>/dev/null) want=-;"
    [ -z "$RECOUNT_WIN" ] && cmd="$cmd echo PARAM sb_recount_window=\$(cat $P/sb_recount_window 2>/dev/null) want=-;"
    [ -z "$RELINQ_THREADS" ] && cmd="$cmd echo PARAM dl_relinquish_read_threads=\$(cat $P/dl_relinquish_read_threads 2>/dev/null) want=-;"
    [ -z "$STATFS_STOP" ] && cmd="$cmd echo PARAM statfs_fold_unmount_stop=\$(cat $P/statfs_fold_unmount_stop 2>/dev/null) want=-;"
    on "$n" "$cmd echo PARAM caw_relall_threads=\$(cat $P/caw_relall_threads 2>/dev/null) want=-; echo SRCVERSION=\$(cat /sys/module/mxfs/srcversion)" 15 > "$OUT/params_$n.txt"
    sed "s/^/  $n: /" "$OUT/params_$n.txt"
    while read -r _ kv want; do
        w=${want#want=}
        [ "$w" = - ] && continue
        [ "${kv#*=}" = "$w" ] || void="$void param:$n:$kv(want=$w)"
    done < <(grep '^PARAM ' "$OUT/params_$n.txt")
    grep -q '^PARAM ' "$OUT/params_$n.txt" || void="$void param:$n:no-answer"
done

iostat -x -y -t 1 sda > "$OUT/iostat_sda.txt" 2>&1 &
IOSPID=$!

# 3. the seed, both nodes at once, each with its own output and exit code
spids=()
for n in "$N1" "$N2"; do
    on "$n" "d=/mnt/shared/relall_$n; mkdir -p \$d || exit 3; t0=\$(date +%s%N); i=0; while [ \$i -lt $NHOLD ]; do i=\$((i+1)); : > \$d/f\$i || break; done; t1=\$(date +%s%N); echo SEED n=\$(ls \$d | wc -l) want=$NHOLD ms=\$(( (t1 - t0) / 1000000 ))" "$SEED_S" > "$OUT/seed_$n.txt" &
    spids+=($!)
done
for i in 0 1; do wait "${spids[$i]}"; done
for n in "$N1" "$N2"; do
    s=$(grep -a '^SEED ' "$OUT/seed_$n.txt" | tail -1)
    echo "  $n: ${s:-SEED no answer inside ${SEED_S}s}"
    got=$(echo "$s" | sed -n 's/.*SEED n=\([0-9]*\) .*/\1/p')
    [ "${got:-0}" -ge "$NHOLD" ] || void="$void seed:$n:${got:-none}<$NHOLD"
done

# 4. the host load over the unmounts only
if [ "$LOAD" = 1 ]; then
    lun=$(timeout 20 tools/lun_pool.sh status | awk '$5 == "free" {print $1; exit}')
    img=/home/steve/disks/pool/$lun.img
    if [ -n "$lun" ] && [ -f "$img" ]; then
        echo "INFO load: fio --readonly O_DIRECT sequential 1 MiB QD16 on $img (free in the pool), over the unmounts"
        fio --name=load --filename="$img" --readonly --rw=read --direct=1 --bs=1M --iodepth=16 --ioengine=libaio --time_based --runtime=$(( 2 * UMOUNT_BUDGET + 90 )) --output="$OUT/fio_load.txt" > /dev/null 2>&1 &
        FIOPID=$!
        sleep 5
        date +%s > "$OUT/load_start.txt"
    else
        void="$void load:no-free-pool-lun($lun)"
    fi
fi

# 5. the unmounts, one node after the other
for n in "$N1" "$N2"; do
    on "$n" "t0=\$(date +%s%N); timeout $(( UMOUNT_BUDGET + 30 )) umount /mnt/shared; rc=\$?; t1=\$(date +%s%N); echo UMOUNT rc=\$rc ms=\$(( (t1 - t0) / 1000000 ))" $(( UMOUNT_BUDGET + 45 )) > "$OUT/umount_$n.txt"
    echo "  $n: $(grep -a '^UMOUNT ' "$OUT/umount_$n.txt" | tail -1 || true)"
done
[ -n "${FIOPID:-}" ] && { kill "$FIOPID" 2>/dev/null; wait "$FIOPID" 2>/dev/null; FIOPID=""; }
end_t=$(date +%s)
stop_all
trap - EXIT

if [ "$LOAD" = 1 ] && [ -s "$OUT/load_start.txt" ]; then
    tailn=$(( end_t - $(cat "$OUT/load_start.txt") ))
    [ "$tailn" -lt 1 ] && tailn=1
    n_sec=$(grep -E '^sda ' "$OUT/iostat_sda.txt" | tail -n "$tailn" | wc -l)
    n_sat=$(grep -E '^sda ' "$OUT/iostat_sda.txt" | tail -n "$tailn" | awk '$NF + 0 >= 90 {n++} END {print n + 0}')
    if [ "$n_sec" -gt 0 ] && [ $(( n_sat * 2 )) -ge "$n_sec" ]; then
        echo "LOAD-SAW-SATURATION: sda at >= 90% util in $n_sat of $n_sec seconds"
    else
        void="$void load:unsaturated($n_sat/$n_sec)"
    fi
elif [ "$LOAD" = 0 ]; then
    # an unloaded row's disk should be quiet: a busy one means another lane loaded the
    # host drive, which the queue's READ must account for (recorded, not graded here)
    n_sec=$(grep -cE '^sda ' "$OUT/iostat_sda.txt")
    n_sat=$(grep -E '^sda ' "$OUT/iostat_sda.txt" | awk '$NF + 0 >= 90 {n++} END {print n + 0}')
    echo "LOAD0-SDA-BUSY: sda at >= 90% util in $n_sat of $n_sec seconds of this LOAD=0 row"
fi

# grading
fail=""
for n in "$N1" "$N2"; do
    k="$OUT/kmsg_$n.txt"
    grep -q "$MARK\$" "$k" && grep -q "$MARK-END\$" "$k" || echo "INFO $n's kernel log is not whole (both marks not read)"
    w=$(grep -a 'P-CAW-RELALL-WALL' "$k" | tail -1)
    u=$(grep -a '^UMOUNT ' "$OUT/umount_$n.txt" | tail -1)
    urc=$(echo "$u" | sed -n 's/.*rc=\([0-9]*\).*/\1/p'); ums=$(echo "$u" | sed -n 's/.*ms=\([0-9]*\).*/\1/p')
    f() { echo "$w" | sed -n "s/.* $1=\([0-9]*\).*/\1/p"; }
    slots=$(f slots); thr=$(f threads); wms=$(f ms); owed=$(f owed); lost=$(f lost); rdd=$(f rd_delay_ms)
    rds=$(f rd_sum_ms); cas=$(f cas_sum_ms); dls=$(f delay_sum_ms)
    # the unmount's two serial read phases outside the release-all (printed, the READ grades them)
    rcw=$(grep -a 'P-SB-RECOUNT-WALL' "$k" | tail -1)
    rlw=$(grep -a 'P-RELINQ-WALL' "$k" | tail -1)
    recount_ms=$(echo "$rcw" | sed -n 's/.* ms=\([0-9]*\).*/\1/p'); recount_win=$(echo "$rcw" | sed -n 's/.* window=\([0-9]*\).*/\1/p')
    relinq_ms=$(echo "$rlw" | sed -n 's/.* ms=\([0-9]*\).*/\1/p'); relinq_thr=$(echo "$rlw" | sed -n 's/.* threads=\([0-9]*\).*/\1/p')
    relinq_pre=$(echo "$rlw" | sed -n 's/.* pre_ok=\([0-9]*\).*/\1/p')
    # 'Unmounting' to the SB summary lock: the statfs fold put_super waits for, then the lock wait
    pre_lock_ms=$(awk -F';' '{split($1, a, ","); t = a[3] / 1000} /Unmounting Filesystem/ && !u {u = t} /P-SB-SUMMARY-LOCK/ && u && !l {l = t} END {if (u && l) printf "%d", l - u}' "$k")
    clean=$(grep -ac 'departed clean' "$k")
    faults=$(grep -aE 'P257-RELEASEALL-LOST|P259-DEPART-UNCLEAN|BUG:|Oops|blocked for more than' "$k" | cut -c1-200)
    # a beat at or over hb_io_bound_ms (2000) is one the heartbeat gives up on;
    # many concurrent release threads must not push a node's beats there
    hbmax=$(grep -aoE 'P-HB-SLOW slot=[0-9]+ write_ms=[0-9]+' "$k" | sed 's/.*write_ms=//' | sort -n | tail -1)
    leasel=$(grep -aE 'lease suspended|lease expired' "$k" | cut -c1-200)
    per=""
    [ -n "$slots" ] && [ "${slots:-0}" -gt 0 ] && [ -n "$wms" ] && per=$(( wms * ${thr:-1} / slots ))
    echo "NODE $n umount_rc=${urc:-?} umount_ms=${ums:-?} slots=${slots:-?} threads=${thr:-?} wall_ms=${wms:-?} ms_per_slot_thread=${per:-?} owed=${owed:-?} lost=${lost:-?} departed_clean=$clean rd_delay_ms=${rdd:-?} rd_sum_ms=${rds:-?} cas_sum_ms=${cas:-?} delay_sum_ms=${dls:-?} hb_slow_max_ms=${hbmax:-none} recount_ms=${recount_ms:-?} recount_window=${recount_win:-?} relinq_ms=${relinq_ms:-?} relinq_threads=${relinq_thr:-?} relinq_pre_ok=${relinq_pre:-?} pre_lock_ms=${pre_lock_ms:-?}"
    [ -n "$faults" ] && echo "$faults" | sed "s/^/  $n FAULT: /"
    [ -n "$leasel" ] && echo "$leasel" | sed "s/^/  $n LEASE (recorded, the READ grades it by when it fell): /"
    [ -n "$hbmax" ] && [ "$hbmax" -ge 2000 ] && fail="$fail hb_slow:$n:${hbmax}ms>=2000"
    if [ -z "$w" ]; then void="$void wall:$n:none"; continue; fi
    [ "${rdd:-x}" = "$RD_DELAY" ] || void="$void rd_delay:$n:${rdd:-?}!=$RD_DELAY"
    [ "${slots:-0}" -ge "$HOLD_MIN" ] || void="$void slots:$n:${slots:-?}<$HOLD_MIN"
    [ "${urc:-x}" = 0 ] || fail="$fail umount_rc:$n:${urc:-none}"
    [ -n "$ums" ] && [ "$ums" -lt $(( UMOUNT_BUDGET * 1000 )) ] || fail="$fail umount_ms:$n:${ums:-none}>=${UMOUNT_BUDGET}000"
    [ "${owed:-x}" = 0 ] && [ "${lost:-x}" = 0 ] || fail="$fail owed_lost:$n:${owed:-?}/${lost:-?}"
    [ "$clean" -ge 1 ] || fail="$fail not_departed_clean:$n"
    [ -n "$faults" ] && fail="$fail faults:$n"
done
if [ -n "$fail" ]; then
    echo "RESULT: FAIL label=$LABEL why=[${fail# }] void=[${void# }] evidence=$OUT"
    exit 1
elif [ -n "$void" ]; then
    echo "RESULT: VOID label=$LABEL why=[${void# }] evidence=$OUT"
    exit 3
fi
echo "RESULT: PASS label=$LABEL evidence=$OUT"
exit 0
