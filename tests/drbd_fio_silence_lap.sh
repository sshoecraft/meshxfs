#!/bin/bash
# drbd_fio_silence_lap.sh <label> <repeats> -- fio_perf on 2/net/mesh/drbd, repeated, with
# every node's liveness and mxfs thread stacks streamed off the node while it runs.
#
# D-2NETMESH-DRBD-NODE-SYNC-WEDGED-AFTER-FIO-PERF-OVERRAN-RECORDED-AS-INFRA.  On
# 2026-10-13 (run 20261013T164854Z-g2, 0.90.128) test2 went silent to its DLM peer at
# 16:50:03, right after it was granted EX on the root directory, while its disk
# heartbeat kept reaching test1's replica (test1's expiry line: last_seen 2.1 s before
# 16:50:44, after DRBD's 16:50:38-41 suspend); DRBD's PingAck then missed and the fence
# powered test2 off.  test2 kept no line of what it was doing.  This lap repeats the
# workload and keeps what that run lacked, on the pair of MXFS_GROUP (default g2;
# `scripts/drbd_rig.sh up` must have run):
#   - tests/netconsole_reach_check.sh on both nodes first (the stream must reach clyde)
#   - tests/drbd_silence_probe.sh on each node: a 1 s DFS-TICK, D-state stacks every
#     second and every mxfs thread's stack every 5 s, all to /dev/kmsg, so netconsole
#     carries them off a node that is then powered off
#   - each node's kernel log followed into a file from the lap's mark (kmsg_follow_start)
#   - the netconsole.log bytes written during the lap, copied into the evidence dir
# Then `scripts/drbd_rig.sh suite fio_perf` <repeats> times.  After each run both nodes'
# boot ids and reachability are read; a node that rebooted or does not answer (the
# fence's work) ends the loop: that is the SILENCE the lap exists to capture.
# GRADED (RESULT line): SILENCE when a node was lost, either node logs 'PingAck did not
#   arrive' or a DRBD fence-peer, or a remote lock wait on one resource spans the release
#   policy's stall limit (data/release_policy.json stall_limit_s) -- the record's shape;
#   FAIL on a kernel fault (BUG:/Oops/general protection/blocked for more than) or a
#   fio_perf row FAIL without a SILENCE; PASS otherwise.  ABORT when the setup fails.
#   One P-LKTIMEOUT-REMOTE line is ONE unanswered 1 s attempt (MXFS_LOCK_ACQUIRE_WAIT_MS),
#   which contended locks under fio produce in seconds-long bursts on a healthy pair
#   (lapq_dsil2 lap 4: 11 and 16 lines, no burst over ~4 s, both nodes ticking): the count
#   alone graded that lap SILENCE with no node silent, so the grade reads the span instead.
#   The span is a lower bound -- lines are pr_debug_ratelimited (10 per 5 s), so lines of
#   one resource up to 6 s apart are joined into one wait.
#   Per node and in total: DFS-TICK counts (from netconsole and from the follow file),
#   P-LKTIMEOUT-REMOTE and its longest span, PingAck, fence-peer, P290-AUTH-SUSPENDED,
#   faults, and the worst of P-ACQ-ATTEMPT-SLOW att_ms, P-HB-SLOW write_ms and
#   P-DRBD-IOQ-STATS wait_max_ms (how slow DRBD-backed sync I/O got).
# Bound (derived): mxfs 60 + prep_cluster 90 (drbd preps 27-31 s + preflight ~12 s, the
#   rig's suite.log) + netconsole check 30 + probe start 2 x 20 + followers 2 x 20 + the
#   probes' first ticks in netconsole 2 x 10 + per repeat (fio_perf's 120 s manifest budget
#   + run.sh's 2-node setup and kept logs ~60 s, x 1.5 = 270, + boot ids 2 x 20) 310 + probe
#   stop and windows 2 x (20 + 30) + netconsole copy 10 + wbt read/set and restore 2 x (20 + 20)
#   + the per-row report 60 = 530 + 310 x repeats.
# ABORT also when a fio_perf step produced no row line (run.sh ran no workload: lapq_dsil1
#   lap 4's ten refusals graded as row FAILs) or the probes' ticks never reach netconsole.
# DFS_WBT=off (default: leave it): before the rows, each node's DRBD backing disk gets
#   wbt_lat_usec 0 (writeback throttling off), and its value is put back after the rows or
#   on an ABORT.  The control arm for lapq_dsil3, where DRBD's receiver sat in wbt_wait
#   across 30-60 s of samples while fio_perf's seq-read layout flushed.  Each node's backing
#   disk and its wbt_lat_usec before and after are kept in wbt_<node>.txt in either arm.
# DFS_STORAGE=<delay_ms>:<rate_mbit> (default: none): just before the rows, tools/storage_shape.sh apply
#   delays the iSCSI target's replies to both nodes on clyde's taps (netem on packets from the portal's
#   port 3260 only), so each node's DRBD backing LUN answers every command <delay_ms> later; removed
#   after the rows or on an ABORT, with the log in storage_shape.txt.  The record's run had the host's
#   pool disk at write p95 ~205 ms where lapq_dsil3/dsil4 had ~55-77 ms: this holds the backing LUNs
#   at that latency without loading the shared disk or touching any other lane.  storage_shape.sh only
#   shapes nodes this queue holds from the pool, so the queue needs '#@pool 2 from=<the pair>'; the
#   lap ABORTs otherwise.  Bound +240 (apply and remove 2 x 120).  The probe's DFS-DS bst= counters and
#   dstreak.txt's 'backing await' line show the latency the backing disk really gave per row.
# DFS_ROW_S=<s> (default 270, the per-repeat run.sh step above): the bound on one fio_perf step.  Under
#   DFS_STORAGE the step's parts outside fio_perf's own 120 s budget slow down with the backing LUN:
#   run.sh's quiet-device wait runs to its HOST_IDLE_MAX_S (120 s, typically 20 s) while the previous
#   row's writes drain at +delay per command, and the leftover kill and file teardown on drbd0 pay the
#   delay per I/O.  lapq_dsil6 lap 4 (DFS_STORAGE=100:10000): rows 1-3 fit 270 s, row 4's step was
#   killed before run.sh printed its row line and the lap ABORTed with nothing graded.  A shaped arm
#   sets DFS_ROW_S = 270 + 100 (the quiet wait's worst case less its typical 20 s) = 370, and its lap
#   bound grows by (DFS_ROW_S - 270) per repeat.  fio_perf's 120 s budget is not changed: the row is
#   still graded on it.
# After the grade, tests/drbd_silence_dstreak.py writes dstreak.txt: each row's fio_perf
#   phases (from the kernel's per-pass drop_caches lines) and each node's longest D-state
#   runs and blocking sites per row; its per-node worst line is printed.
# Exit: 0 PASS, 1 SILENCE or FAIL, 2 ABORT.
set -u
LABEL=${1:?label}
REP=${2:?repeats}
case $REP in ''|*[!0-9]*|0) echo "RESULT: ABORT repeats must be a positive number"; exit 2 ;; esac
cd "$(dirname "$0")/.." || exit 2
OUT=/mxfs/evidence/$(date -u +%Y%m%dT%H%M%SZ)_dfs_$LABEL
mkdir -p "$OUT" || exit 2
. tests/lib/rig.sh
read -r -a PAIR <<<"$(tools/mxfs_lab.sh group "${MXFS_GROUP:-g2}")"
[ "${#PAIR[@]}" = 2 ] || { echo "RESULT: ABORT label=$LABEL group ${MXFS_GROUP:-g2} is not a pair"; exit 2; }
NC=/mxfs/evidence/netconsole.log
SV=$(modinfo -F srcversion "${MXFS_KO:-./mxfs.ko}")
s0=$(date +%s); el() { echo $(( $(date +%s) - s0 )); }
echo "DFS start $(date -u +%FT%TZ) label=$LABEL repeats=$REP pair=${PAIR[*]} sv=$SV out=$OUT"
step() { # <name> <bound> <drbd_rig args...>
    local name=$1 b=$2 rc; shift 2
    timeout "$b" scripts/drbd_rig.sh "$@" > "$OUT/$name.out" 2>&1 < /dev/null; rc=$?
    echo "  STEP $name rc=$rc ($(tail -1 "$OUT/$name.out" | cut -c1-160))"
    return $rc
}
boot_of() { # <node> <file>: the node's boot id, or '' when it does not answer
    rs 20 "$1" "cat /proc/sys/kernel/random/boot_id" > "$2"
    tr -dc '0-9a-f-' < "$2"
}
# the arms' settings are checked before anything touches the pair
case ${DFS_WBT:-keep} in
    off|keep) ;;
    *) echo "RESULT: ABORT label=$LABEL DFS_WBT must be off or unset (got '$DFS_WBT')"; exit 2 ;;
esac
SD=""; SR=""
if [ -n "${DFS_STORAGE:-}" ]; then
    SD=${DFS_STORAGE%%:*}; SR=${DFS_STORAGE#*:}
    [ "$SR" != "$DFS_STORAGE" ] || SR=x   # no ':' at all
    case "$SD:$SR" in
        *[!0-9:]*|:*|*:|*:*:*) echo "RESULT: ABORT label=$LABEL DFS_STORAGE must be <delay_ms>:<rate_mbit> (got '$DFS_STORAGE')"; exit 2 ;;
    esac
    # tools/storage_shape.sh shapes the pool's nodes held by this queue: they must be this lap's pair
    [ "$(tr ',' '\n' <<<"${MXFS_POOL_NODES:-}" | grep . | sort | tr '\n' ' ')" = "$(printf '%s\n' "${PAIR[@]}" | sort | tr '\n' ' ')" ] \
        || { echo "RESULT: ABORT label=$LABEL stage=storage (MXFS_POOL_NODES='${MXFS_POOL_NODES:-}' is not the pair ${PAIR[*]}: run from a queue with '#@pool 2 from=${PAIR[0]},${PAIR[1]}')"; exit 2; }
fi
step mxfs 60 mxfs || { echo "RESULT: ABORT label=$LABEL stage=mxfs evidence=$OUT"; exit 2; }
# run.sh runs a filtered row (fio_perf) only on a cluster its marker says was prepped for this configuration
# and build; a pair last prepped for another one (lapq_dsil1 lap 4: 2/net/mesh/pass, by the lane before it)
# refuses every row in seconds.  A forced prep_cluster on the DRBD device writes that marker.
step prep 90 suite prep_cluster || { echo "RESULT: ABORT label=$LABEL stage=prep evidence=$OUT"; exit 2; }
timeout 30 tests/netconsole_reach_check.sh "${PAIR[0]},${PAIR[1]}" > "$OUT/netconsole_reach.txt" 2>&1 < /dev/null \
    || { echo "RESULT: ABORT label=$LABEL stage=netconsole ($(tail -1 "$OUT/netconsole_reach.txt")) evidence=$OUT"; exit 2; }
nc_off=$(stat -c %s "$NC" 2>/dev/null || echo 0)
declare -A BOOT0
STX=0; [ -n "${DFS_STORAGE:-}" ] && STX=240   # the storage arm's apply + remove
DUR=$(( 280 + 310 * REP + STX ))
MARK="DFS-$LABEL-$$"; KFT=/root/dfs.$LABEL.$$.kmsg
WBT_SAVED=/run/dfs_wbt_$LABEL.saved
# <node> <off|keep>: name the DRBD backing disk and its wbt_lat_usec; with off, save it and write 0
wbt_set() {
    rs 20 "$1" "d=\$(basename \$(readlink -f \$(drbdadm sh-ll-dev mxfs | head -1))); f=/sys/block/\$d/queue/wbt_lat_usec;
        echo \"disk=\$d wbt_lat_usec_before=\$(cat \$f)\";
        if [ $2 = off ]; then echo \"\$d \$(cat \$f)\" > $WBT_SAVED; echo 0 > \$f; fi;
        echo \"disk=\$d wbt_lat_usec_now=\$(cat \$f)\"" >> "$OUT/wbt_$1.txt"
}
# <node>: put back a value wbt_set saved
wbt_restore() {
    rs 20 "$1" "[ -f $WBT_SAVED ] && read d v < $WBT_SAVED && echo \$v > /sys/block/\$d/queue/wbt_lat_usec && rm -f $WBT_SAVED;
        d=\$(basename \$(readlink -f \$(drbdadm sh-ll-dev mxfs | head -1)));
        echo \"disk=\$d wbt_lat_usec_after=\$(cat /sys/block/\$d/queue/wbt_lat_usec)\"" >> "$OUT/wbt_$1.txt"
}
SHAPED=0; SREM_RC=-
# storage arm (DFS_STORAGE=<delay_ms>:<rate_mbit>): take the host-side shaping off again, kept in storage_shape.txt
storage_remove() {
    [ "$SHAPED" = 1 ] || return 0
    timeout 120 tools/storage_shape.sh remove >> "$OUT/storage_shape.txt" 2>&1 < /dev/null
    SREM_RC=$?
    echo "storage_shape remove rc=$SREM_RC" >> "$OUT/storage_shape.txt"
    SHAPED=0
}
stop_probes() { # an ABORT after the probes started: stop them and the followers on both nodes
    for n in "${PAIR[@]}"; do
        rs 20 "$n" "touch /run/dfs_$LABEL.stop; kill \$(cat $KFT.pid) 2>/dev/null; rm -f $KFT $KFT.pid" > /dev/null
        wbt_restore "$n"
    done
    storage_remove
}
for n in "${PAIR[@]}"; do
    wbt_set "$n" "${DFS_WBT:-keep}"
    if [ "${DFS_WBT:-keep}" = off ] && ! grep -q 'wbt_lat_usec_now=0$' "$OUT/wbt_$n.txt"; then
        for m in "${PAIR[@]}"; do wbt_restore "$m"; done
        echo "RESULT: ABORT label=$LABEL stage=wbt ($n: $(tail -1 "$OUT/wbt_$n.txt")) evidence=$OUT"; exit 2
    fi
done
echo "  wbt arm=${DFS_WBT:-keep}: $(for n in "${PAIR[@]}"; do echo -n "$n[$(grep -h now= "$OUT/wbt_$n.txt" | tail -1)] "; done)"
for n in "${PAIR[@]}"; do
    BOOT0[$n]=$(boot_of "$n" "$OUT/boot0_$n.txt")
    [ -n "${BOOT0[$n]}" ] || { stop_probes; echo "RESULT: ABORT label=$LABEL stage=boot0 ($n did not answer) evidence=$OUT"; exit 2; }
    kmsg_follow_start "$n" "$MARK" "$KFT"
    measure "$n" 20 "$OUT/probe_start_$n.txt" '^PROBE_STARTED$' "the silence probe on $n" \
        "nohup setsid bash /src/mxfs/tests/drbd_silence_probe.sh $LABEL $DUR < /dev/null > /dev/null 2>&1 & echo PROBE_STARTED"
done
# The probes' records must reach netconsole, or a node the fence powers off leaves nothing: wait for one
# DFS-TICK from each node in netconsole.log (they tick every second; 10 s is ten chances)
for n in "${PAIR[@]}"; do
    w=0
    until tail -c +"$((nc_off + 1))" "$NC" 2>/dev/null | grep -aq "DFS-TICK $LABEL $n "; do
        w=$((w + 1))
        [ "$w" -le 10 ] || { stop_probes; echo "RESULT: ABORT label=$LABEL stage=netconsole-ticks ($n's DFS-TICK did not reach $NC in 10 s) evidence=$OUT"; exit 2; }
        sleep 1
    done
done
if [ -n "$SD" ]; then
    SHAPED=1
    timeout 120 tools/storage_shape.sh apply "$SD" "$SR" > "$OUT/storage_shape.txt" 2>&1 < /dev/null; src=$?
    napp=$(grep -c '^STORAGE_SHAPE APPLY-NODE ' "$OUT/storage_shape.txt")
    if [ "$src" != 0 ] || [ "$napp" != 2 ]; then
        stop_probes
        echo "RESULT: ABORT label=$LABEL stage=storage (apply rc=$src nodes_shaped=$napp: $(grep -v '^$' "$OUT/storage_shape.txt" | tail -1 | cut -c1-160)) evidence=$OUT"; exit 2
    fi
fi
echo "  storage arm=${DFS_STORAGE:-none}: $( [ -n "$SD" ] && grep -h '^STORAGE_SHAPE APPLY ' "$OUT/storage_shape.txt" | sed 's/.*node=\([^ ]*\) tap=\([^ ]*\).*delay_ms=\([0-9]*\).*/\1:\2:\3ms/' | tr '\n' ' ')"
lost=""; rows_failed=""; ran=0
for i in $(seq 1 "$REP"); do
    step "fio-$i" "${DFS_ROW_S:-270}" suite fio_perf; rc=$?
    row=$(grep -aE '^\s+(PASS|FAIL|FLAKY|SKIP)\s+fio_perf' "$OUT/fio-$i.out" | tail -1 | sed 's/^ *//' | cut -c1-200)
    echo "    fio-$i rc=$rc row=[${row:-none}]"
    # no row line means run.sh did not run the workload (a refusal, a lock): the lap exposes nothing
    [ -n "$row" ] || { stop_probes; echo "RESULT: ABORT label=$LABEL stage=fio-$i (run.sh ran no fio_perf row: $(tail -1 "$OUT/fio-$i.out" | cut -c1-160)) evidence=$OUT"; exit 2; }
    ran=$i
    case "$row" in PASS*) ;; *) rows_failed="$rows_failed fio-$i(rc=$rc ${row%% *});" ;; esac
    for n in "${PAIR[@]}"; do
        b=$(boot_of "$n" "$OUT/boot_${i}_$n.txt")
        if [ -z "$b" ]; then lost="$lost $n(no answer after fio-$i)";
        elif [ "$b" != "${BOOT0[$n]}" ]; then lost="$lost $n(rebooted during fio-$i)"; fi
    done
    [ -n "$lost" ] && break
done
storage_remove
# stop the probes, keep each reachable node's follow window
for n in "${PAIR[@]}"; do
    case "$lost" in *" $n("*)
        echo "    $n: lost; its own follow file is on its disk, the netconsole copy is its record"; continue ;;
    esac
    rs 20 "$n" "touch /run/dfs_$LABEL.stop" > /dev/null
    wbt_restore "$n"
    window_into "$OUT/kmsg_$n.txt" "$n" 30 "$MARK" "$KFT"
    rs 20 "$n" "kill \$(cat $KFT.pid) 2>/dev/null; rm -f $KFT $KFT.pid" > /dev/null
done
tail -c +"$((nc_off + 1))" "$NC" > "$OUT/netconsole_slice.txt" 2>/dev/null
FAULT='BUG:\|Oops\|general protection\|blocked for more than'
STALL_S=$(python3 -c 'import json;print(json.load(open("data/release_policy.json"))["stall_limit_s"])') \
    || { echo "RESULT: ABORT label=$LABEL stage=grade (no stall_limit_s in data/release_policy.json) evidence=$OUT"; exit 2; }
# the longest remote lock wait on one resource, in whole seconds: P-LKTIMEOUT-REMOTE lines with the same
# type/ino/ag/master/req no more than 6 s apart are one wait (the print keeps 10 per 5 s)
lk_span() {
    awk '/P-LKTIMEOUT-REMOTE/ {
        t = substr($0, 2, index($0, "]") - 2) + 0
        k = $0; sub(/.*P-LKTIMEOUT-REMOTE /, "", k); sub(/ we=.*/, "", k)
        if ((k in last) && t - last[k] <= 6) s = t - first[k] + 1; else { first[k] = t; s = 1 }
        last[k] = t; if (s > m) m = s
    } END { printf "%d\n", m }' "$1"
}
# the largest <key>=<n> on lines matching <pattern>, 0 when none
max_of() { LC_ALL=C grep -a -- "$2" "$1" | grep -oE "(^| )$3=[0-9]+" | cut -d= -f2 | sort -n | tail -1 | grep . || echo 0; }
silence=0; faults=0
for n in "${PAIR[@]}"; do
    K="$OUT/kmsg_$n.txt"; [ -f "$K" ] || : > "$K"
    count_file_into ft "$OUT/netconsole_slice.txt" "DFS-TICK $LABEL $n "
    count_file_into fk "$K" "DFS-TICK $LABEL $n "
    count_file_into lt "$K" 'P-LKTIMEOUT-REMOTE'
    count_file_into pa "$K" 'PingAck did not arrive'
    count_file_into fp "$K" 'fence-peer'
    count_file_into su "$K" 'P290-AUTH-SUSPENDED'
    count_file_into fa "$K" "$FAULT"
    ls=$(lk_span "$K"); am=$(max_of "$K" P-ACQ-ATTEMPT-SLOW att_ms)
    hw=$(max_of "$K" P-HB-SLOW write_ms); iq=$(max_of "$K" P-DRBD-IOQ-STATS wait_max_ms)
    echo "    $n: ticks_netconsole=$ft ticks_follow=$fk lktimeout_remote=$lt lktimeout_span_s=$ls pingack_missed=$pa fence_peer=$fp auth_suspended=$su faults=$fa acq_attempt_max_ms=$am hb_write_max_ms=$hw drbd_ioq_wait_max_ms=$iq"
    [ "$ls" -ge "$STALL_S" ] || [ "$pa" -gt 0 ] || [ "$fp" -gt 0 ] && silence=1
    faults=$((faults + fa))
done
count_file_into ncf "$OUT/netconsole_slice.txt" "$FAULT"
faults=$((faults + ncf))
[ -n "$lost" ] && silence=1
timeout 60 python3 tests/drbd_silence_dstreak.py "$OUT" > "$OUT/dstreak.txt" 2>&1
grep -E '^  worst D streak' "$OUT/dstreak.txt" | cut -c1-260
tail_f="ran=$ran/$REP lost=[${lost# }] rows_failed=[${rows_failed# }] faults=$faults storage=${DFS_STORAGE:-none} storage_removed_rc=$SREM_RC wall=$(el)s evidence=$OUT"
if [ "$silence" = 1 ]; then echo "RESULT: SILENCE label=$LABEL $tail_f"; exit 1; fi
if [ "$faults" != 0 ] || [ -n "$rows_failed" ]; then echo "RESULT: FAIL label=$LABEL $tail_f"; exit 1; fi
echo "RESULT: PASS label=$LABEL $tail_f"
