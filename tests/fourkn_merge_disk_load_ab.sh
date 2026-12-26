#!/bin/bash
# fourkn_merge_disk_load_ab.sh — does a saturated host disk under the pool LUNs
# reproduce the merged-write lap that stalled, and what does a stalled step
# wait on?
#
# D-FOURKN-MERGE-LAP-REMOUNT-HUNG-68S-AND-WORKERS-RAN-3-OF-20-ROUNDS-UNEXPLAINED:
# in one lap of tests/fourkn_merge_2node.sh both workers ran 3 and 2 of 20
# rounds in 13 s (6.2-8.4 s for all 20 in the batch's other laps), and the
# remount after chk_mxfs did not return for 68 s.  It ran while a recursive
# read saturated /dev/sda, the SSD under every pool LUN image, but the lap kept
# no node kernel log, so nothing measured whether the disk was what it waited
# on (review data/reviews/P20261024-a96a97.md).
#
# One lap of tests/fourkn_merge_2node.sh, with:
#   LOAD=1  a host-side read of a free pool LUN's image for the lap's whole
#           length: fio --readonly, O_DIRECT, sequential 1 MiB at QD16, which
#           read ~500 MB/s like the grep did; LOAD=0 none (the quiet arm)
#   LOAD_AT=remount  (with LOAD=1) starts that read only when the lap prints
#           its chk_mxfs verdict, so mkfs, the first mount and the workload run
#           quiet and the load covers the remount after the check, the step
#           the defect is about.  LOAD_AT=lap (default) loads the whole lap.
#           Loaded whole, mkfs took ~52 s and the first mount ~54 s, and every
#           lap hit its 130 s bound before the remount (lapq_vrq5 laps 7-8).
#   LOAD_AT=workload  (with LOAD=1) starts the read when the lap has made its
#           files (the line before the workers start) and stops it when the lap
#           prints the workload's wall, so the load covers the workers' rounds
#           and nothing else: the '3 of 20 rounds' half of the record, which no
#           loaded lap had reached (LOAD_AT=lap is cut before the workload,
#           LOAD_AT=remount starts after it).  The lap prints each node's LUN
#           reads, writes and busy time across the workload for it.
#   LOAD_AT=mount  (with LOAD=1) starts the read when the lap prints 'OK mkfs'
#           and stops it when it prints its second 'OK mount', so the load
#           covers both nodes' first mounts after mkfs and nothing else: the
#           case of D-FOURKN-MERGE-CONTROL-LAPS-OVERRAN-130S-SLOW-MOUNTS-AND-
#           BUSY-UNMOUNTS.  Under LOAD_AT=lap mkfs alone took ~52 s and the lap
#           reached its bound before the workload (lapq_ortv laps 11-12); here
#           mkfs and the workload run quiet.  The exposure is judged on the
#           seconds between the load's start and stop, as for the workload.
#   each node's /dev/kmsg followed into /root from before the lap to an end
#   mark after it, so the run's kernel log survives however the lap ends
#   a sampler on each node: every 2 s, every task in D state, its comm, wchan
#   and /proc/<pid>/stack, so a stalled mount or worker says what it waits on
#   the host's iostat -x for sda every second
#
# Grading.  The lap's own verdict line and wall are printed as they are.
# LOAD-SAW-SATURATION is printed when sda's %util stayed at or above 90 for at
# least half the lap's seconds (the load arm's exposure).  STALL is printed for
# each task the sampler saw in D state over 10 s, with its stack.  The two
# arms are compared by whoever reads them; this script decides nothing about
# MeshXFS.
#
# Bounds: the lap's own, 130 s (the batch's); the followers and samplers 10 s to
# start and 30 s to collect; the load stops with the lap.
#
# Usage: LOAD=0|1 tests/fourkn_merge_disk_load_ab.sh <label> <dev> <node1> <node2>
# Exit: the lap's own exit code; 2 when this script could not set up.
# host_load_lock: self
# The host-wide load lock (tests/lib/host_load_lock.sh): EXCLUSIVE for the whole lap when LOAD=1 (its host fio), SHARED
# otherwise, so its load never runs beside another lane's lap.  HOSTLOAD_LOCK=0: the control.
if [ "${HOSTLOAD_LOCK_SELF:-}" != "$0" ]; then
    hll_mode=shared; [ "${LOAD:-0}" = 1 ] && hll_mode=exclusive
    exec "$(dirname "$0")/lib/host_load_lock.sh" with "$hll_mode" "$(basename "$0") $*" "$0" "$@"
fi
set -u
LABEL=${1:?label}; DEV=${2:?device}; N1=${3:?node1}; N2=${4:?node2}
LOAD=${LOAD:-0}
LOAD_AT=${LOAD_AT:-lap}
case $LOAD_AT in lap|remount|workload|mount) ;; *) echo "RESULT: ABORT label=$LABEL stage=args LOAD_AT=$LOAD_AT (lap|remount|workload|mount)"; exit 2 ;; esac
HERE=$(cd "$(dirname "$0")" && pwd)
REPO=$HERE
while [ "$REPO" != / ] && [ ! -f "$REPO/tools/mxfs_lab.sh" ]; do REPO=$(dirname "$REPO"); done
[ -f "$REPO/tools/mxfs_lab.sh" ] || { echo "RESULT: ABORT label=$LABEL stage=root"; exit 2; }
cd "$REPO" || exit 2
. tools/mxfs_lab.sh
SSH=tools/mxfs_sshpass.sh
OUT=/mxfs/evidence/$(date -u +%Y%m%dT%H%M%SZ)_mergeload_$LABEL
mkdir -p "$OUT"
exec > >(tee -a "$OUT/run.log") 2>&1
on() { timeout "$3" "$SSH" "$(lab_addr "$1")" "$2" </dev/null 2>&1 | grep -avE '^Warning:|^Unauthorized|^If you|^$'; }
MARK="MERGELOAD-$LABEL-$$"
KL=/root/mergeload.$LABEL.$$.kmsg
DS=/root/mergeload.$LABEL.$$.dstate
echo "=== fourkn_merge_disk_load_ab label=$LABEL load=$LOAD load_at=$LOAD_AT dev=$DEV nodes=$N1,$N2 out=$OUT $(date -u +%FT%TZ) ==="

stop_all() {
    local n
    [ -n "${STOPPID:-}" ] && kill "$STOPPID" 2>/dev/null
    [ -n "${FIOPID:-}" ] && kill "$FIOPID" 2>/dev/null
    [ -n "${IOSPID:-}" ] && kill "$IOSPID" 2>/dev/null
    for n in "$N1" "$N2"; do
        on "$n" "echo '$MARK-END' > /dev/kmsg; sleep 1; kill \$(cat $KL.pid $DS.pid 2>/dev/null) 2>/dev/null; awk '/$MARK\$/{f=1} f' $KL | cut -c1-700; echo KMSG_END" 30 > "$OUT/kmsg_$n.txt"
        on "$n" "cat $DS; rm -f $KL $KL.pid $DS $DS.pid" 30 > "$OUT/dstate_$n.txt"
    done
}
trap stop_all EXIT

for n in "$N1" "$N2"; do
    on "$n" "rm -f $KL $KL.pid $DS $DS.pid; nohup setsid sh -c 'echo \$\$ > $KL.pid; exec cat /dev/kmsg > $KL' > /dev/null 2>&1 < /dev/null &
        nohup setsid sh -c 'echo \$\$ > $DS.pid; while :; do t=\$(date +%s); for s in /proc/[0-9]*/stat; do p=\${s#/proc/}; p=\${p%/stat}; st=\$(cut -d\" \" -f3 \$s 2>/dev/null); [ \"\$st\" = D ] || continue; echo \"DSTATE t=\$t pid=\$p comm=\$(cat /proc/\$p/comm 2>/dev/null) wchan=\$(cat /proc/\$p/wchan 2>/dev/null)\"; sed \"s/^/  /\" /proc/\$p/stack 2>/dev/null; done; sleep 2; done >> $DS' > /dev/null 2>&1 < /dev/null &
        sleep 1; echo $MARK > /dev/kmsg; sleep 1; echo FOLLOW_MARK=\$(grep -c '$MARK\$' $KL)" 10 > "$OUT/follow_$n.txt"
    grep -q '^FOLLOW_MARK=1$' "$OUT/follow_$n.txt" || { echo "ABORT: $n's kernel-log follower did not start: $(tr '\n' ' ' < "$OUT/follow_$n.txt")"; echo "RESULT: ABORT label=$LABEL stage=follow evidence=$OUT"; exit 2; }
done

date +%s > "$OUT/iostat_start.txt"
iostat -x -y -t 1 sda > "$OUT/iostat_sda.txt" 2>&1 &
IOSPID=$!
if [ "$LOAD" = 1 ]; then
    lun=$(timeout 20 tools/lun_pool.sh status | awk '$5 == "free" {print $1; exit}')
    img=/home/steve/disks/pool/$lun.img
    [ -n "$lun" ] && [ -f "$img" ] || { echo "ABORT: no free pool LUN image to read ($lun)"; echo "RESULT: ABORT label=$LABEL stage=load evidence=$OUT"; exit 2; }
    echo "INFO load: fio --readonly O_DIRECT sequential 1 MiB QD16 on $img (free in the pool), from the $LOAD_AT"
    if [ "$LOAD_AT" = remount ] || [ "$LOAD_AT" = workload ] || [ "$LOAD_AT" = mount ]; then
        # waits for its line in the lap's log (the chk verdict; for the
        # workload, the files-made line that precedes the workers; for the
        # mounts, mkfs's verdict), then becomes fio (exec), so stop_all's kill
        # of FIOPID ends the wait or the load alike
        trig='chk_mxfs finds nothing on the volume'
        [ "$LOAD_AT" = workload ] && trig="of them holding both nodes' files"
        [ "$LOAD_AT" = mount ] && trig='OK mkfs on '
        ( until grep -aq "$trig" "$OUT/lap.txt" 2>/dev/null; do sleep 0.2; done
          date +%s > "$OUT/load_start.txt"
          exec fio --name=load --filename="$img" --readonly --rw=read --direct=1 --bs=1M --iodepth=16 --ioengine=libaio --time_based --runtime=150 --output="$OUT/fio_load.txt" > /dev/null 2>&1 ) &
        FIOPID=$!
        if [ "$LOAD_AT" = workload ]; then
            # the load ends with the workload: the rest of the lap runs quiet
            ( until grep -aq 'INFO workload wall' "$OUT/lap.txt" 2>/dev/null; do sleep 0.2; done
              date +%s > "$OUT/load_stop.txt"
              kill "$FIOPID" 2>/dev/null ) &
            STOPPID=$!
        elif [ "$LOAD_AT" = mount ]; then
            # the load ends with the second node's first mount: the rest quiet
            ( until c=$(grep -ac 'OK mount ' "$OUT/lap.txt" 2>/dev/null); [ "${c:-0}" -ge 2 ]; do sleep 0.2; done
              date +%s > "$OUT/load_stop.txt"
              kill "$FIOPID" 2>/dev/null ) &
            STOPPID=$!
        fi
    else
        fio --name=load --filename="$img" --readonly --rw=read --direct=1 --bs=1M --iodepth=16 --ioengine=libaio --time_based --runtime=150 --output="$OUT/fio_load.txt" > /dev/null 2>&1 &
        FIOPID=$!
        sleep 5
    fi
fi

t0=$(date +%s)
MXFS_CONFIG=${MXFS_CONFIG:-2/disk/caw/direct4k} timeout -k 5 130 tests/fourkn_merge_2node.sh "$DEV" "$N1" "$N2" > "$OUT/lap.txt" 2>&1
rc=$?
wall=$(( $(date +%s) - t0 ))
grep -a '^=== fourkn_merge_2node: \|WORKER_\|FAIL \|ABORT\|VACUOUS\|OK mount\|MOUNT-WALL\|OK umount' "$OUT/lap.txt" | cut -c1-220
echo "LAP rc=$rc wall=${wall}s load=$LOAD"
stop_all
trap - EXIT

# Each node's FIRST mount after mkfs, from its own kernel log: the lap writes
# '<mark>-MOUNT-first-<node>-BEGIN' immediately before the mount command and
# '-END rc=<rc>' immediately after it, on the node.  Printed per node:
#   mark_span_ms   BEGIN to END on the kernel's clock (the mount command's wall)
#   kspan_ms       the mount's first kernel line (the envelope read) to 'Ending
#                  clean mount'
#   pre_ms/post_ms BEGIN to the envelope read, and 'Ending clean mount' to END:
#                  the mount helper and the syscall around the log mount
#   the phase walls inside BEGIN..END: the boot scan (P-BOOT-SCAN-END elapsed),
#   the own-slot reclaim scan (the first P-CAW-PURGE-WALL flags=0x1), the log
#   slice zeroing (P-SLIFE-READY zero_ms), the mount barrier (P-BARRIER-CLOCK
#   total_ms).
# A mount the lap cut before it returned prints returned=no and spans to the
# log's last line before the end mark, a lower bound.  mount_wall_ms and
# client_wall_ms are the lap's own MOUNT-WALL line: the node's wall of the mount
# command, and the ssh client's wall of the call that ran it.
firstmount() {  # <node>
    awk -v n="$1" '
        function kv(s, k) { if (match(s, "[ ]" k "=[0-9]+")) return substr(s, RSTART + length(k) + 2, RLENGTH - length(k) - 2); return "" }
        { i = index($0, ";"); if (!i) next; split(substr($0, 1, i - 1), h, ","); t = h[3] / 1000; m = substr($0, i + 1) }
        !st && m ~ ("-MOUNT-first-" n "-BEGIN$") { st = 1; tb = t; next }
        st == 1 && m ~ ("-MOUNT-first-" n "-END") { te = t; st = 2; rc = kv(m, "rc"); next }
        st == 1 && m ~ /-END$/ { next }
        st == 1 {
            if (!tenv && m ~ /MXFS envelope/) tenv = t
            if (!tend && m ~ /Ending clean mount/) tend = t
            if (bs == "" && m ~ /P-BOOT-SCAN-END/) bs = kv(m, "elapsed_ms")
            if (pg == "" && m ~ /P-CAW-PURGE-WALL/ && m ~ /flags=0x1 /) pg = kv(m, "ms")
            if (sz == "" && m ~ /P-SLIFE-READY/) sz = kv(m, "zero_ms")
            if (bc == "" && m ~ /P-BARRIER-CLOCK/) bc = kv(m, "total_ms")
            last = t
        }
        END {
            if (!st) { printf "FIRSTMOUNT node=%s unread (no BEGIN mark in its kernel log)\n", n; exit }
            ret = (st == 2) ? "yes" : "no"; e = (st == 2) ? te : last
            printf "FIRSTMOUNT node=%s returned=%s rc=%s mark_span_ms=%s%d kspan_ms=%s pre_ms=%s post_ms=%s boot_scan_ms=%s purge1_ms=%s slife_zero_ms=%s barrier_ms=%s\n", n, ret, (rc == "" ? "none" : rc), (st == 2 ? "" : ">"), e - tb,
                (tenv && tend) ? sprintf("%d", tend - tenv) : "none", tenv ? sprintf("%d", tenv - tb) : "none", (tend && st == 2) ? sprintf("%d", te - tend) : "none",
                (bs == "" ? "none" : bs), (pg == "" ? "none" : pg), (sz == "" ? "none" : sz), (bc == "" ? "none" : bc)
        }' "$OUT/kmsg_$1.txt"
}
fmres=""
for n in "$N1" "$N2"; do
    fl=$(firstmount "$n")
    mw=$(grep -a "MOUNT-WALL which=first node=$n " "$OUT/lap.txt" | tail -1 | sed -n 's/.*mount_wall_ms=\([0-9a-z]*\) client_wall_ms=\([0-9]*\).*/\1 \2/p')
    [ -n "$mw" ] || mw="none none"
    echo "$fl mount_wall_ms=${mw% *} client_wall_ms=${mw#* }"
    k=$(sed -n 's/.* kspan_ms=\([0-9a-z]*\) .*/\1/p' <<<"$fl")
    [ "$n" = "$N1" ] && i=1 || i=2
    fmres="$fmres mount_wall_n$i=${mw% *} kspan_n$i=${k:-none}"
done

n_sec=$(grep -cE '^sda ' "$OUT/iostat_sda.txt")
n_sat=$(awk '$1 == "sda" && $NF + 0 >= 90 {n++} END {print n + 0}' "$OUT/iostat_sda.txt")
echo "INFO sda: $n_sat of $n_sec one-second samples at >= 90% util"
if [ "$LOAD" = 1 ] && [ "$LOAD_AT" = remount ]; then
    # the exposure is judged on the samples from the load's start on (one a second)
    if [ -s "$OUT/load_start.txt" ]; then
        ls_t=$(cat "$OUT/load_start.txt")
        echo "INFO load started $(date -u -d @"$ls_t" +%FT%TZ), $(( $(date +%s) - ls_t )) s before the end"
        tailn=$(( $(date +%s) - ls_t ))
        n_sec=$(grep -E '^sda ' "$OUT/iostat_sda.txt" | tail -n "$tailn" | wc -l)
        n_sat=$(grep -E '^sda ' "$OUT/iostat_sda.txt" | tail -n "$tailn" | awk '$NF + 0 >= 90 {n++} END {print n + 0}')
        echo "INFO sda from the load's start: $n_sat of $n_sec one-second samples at >= 90% util"
    else
        echo "INFO the load never started: the lap printed no chk_mxfs verdict"
        n_sec=0
    fi
fi
if [ "$LOAD" = 1 ] && { [ "$LOAD_AT" = workload ] || [ "$LOAD_AT" = mount ]; }; then
    # the exposure is judged on the one-second samples between the load's start
    # and its stop (the workload's end, or the second first mount), counted from
    # iostat's own start
    span=workload; [ "$LOAD_AT" = mount ] && span="first mounts"
    # LOAD_AT=mount: a lap whose second first mount never came (cut by the lap's bound) had the load to its end
    if [ "$LOAD_AT" = mount ] && [ -s "$OUT/load_start.txt" ] && [ ! -s "$OUT/load_stop.txt" ]; then
        echo "INFO the second first mount never completed: the load ran from its start to the lap's end"
        echo "$(( t0 + wall ))" > "$OUT/load_stop.txt"
    fi
    if [ -s "$OUT/load_start.txt" ] && [ -s "$OUT/load_stop.txt" ]; then
        ls_t=$(cat "$OUT/load_start.txt"); le_t=$(cat "$OUT/load_stop.txt"); io_t=$(cat "$OUT/iostat_start.txt")
        echo "INFO load ran $(date -u -d @"$ls_t" +%FT%TZ) to $(date -u -d @"$le_t" +%FT%TZ), $(( le_t - ls_t )) s, over the $span"
        n_sec=$(grep -E '^sda ' "$OUT/iostat_sda.txt" | sed -n "$(( ls_t - io_t + 2 )),$(( le_t - io_t ))p" | wc -l)
        n_sat=$(grep -E '^sda ' "$OUT/iostat_sda.txt" | sed -n "$(( ls_t - io_t + 2 )),$(( le_t - io_t ))p" | awk '$NF + 0 >= 90 {n++} END {print n + 0}')
        echo "INFO sda over the $span: $n_sat of $n_sec one-second samples at >= 90% util"
    else
        echo "INFO the load did not bracket the $span: start=$(cat "$OUT/load_start.txt" 2>/dev/null) stop=$(cat "$OUT/load_stop.txt" 2>/dev/null)"
        n_sec=0
    fi
fi
[ "$n_sec" -gt 0 ] && [ $(( n_sat * 2 )) -ge "$n_sec" ] && echo "LOAD-SAW-SATURATION: sda at >= 90% util in $n_sat of $n_sec seconds"
for n in "$N1" "$N2"; do
    grep -q "$MARK\$" "$OUT/kmsg_$n.txt" && grep -q "$MARK-END\$" "$OUT/kmsg_$n.txt" || echo "INFO $n's kernel log is not whole (both marks not read)"
    grep -a 'BUG:\|Oops\|Shutting down\|blocked for more than\|P-ACQ-STUCK\|P-SLIFE-READY\|P-BARRIER-CLOCK\|P-CAW-PURGE-WALL\|Reservation\|timed out' "$OUT/kmsg_$n.txt" | cut -c1-220 | head -20 | sed "s/^/  $n: /"
    awk '/^DSTATE/ {split($2, a, "="); split($3, b, "="); k = b[2] " " $4; if (!(k in first)) first[k] = a[2]; last[k] = a[2]}
         END {for (k in first) if (last[k] - first[k] >= 10) print "STALL '"$n"' " k " in D state " last[k] - first[k] "+ s"}' "$OUT/dstate_$n.txt"
done
echo "RESULT: LAP label=$LABEL load=$LOAD rc=$rc wall=${wall}s$fmres evidence=$OUT"
exit $rc
