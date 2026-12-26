#!/bin/bash
# scst_cmd_timing.sh — time, on the lab host's SCST target, every COMPARE AND
# WRITE of the LUN a lane is using, plus that LUN's other commands per second and
# each initiator's commands active at the target, while a row runs.
#
#   tests/scst_cmd_timing.sh start <nodes> <label> <seconds>
#   tests/scst_cmd_timing.sh stop  <label>
#
# nodes: a count (test1..testN) or a comma/space list ("$MXFS_NODE_LIST").
# Output: /mxfs/evidence/<label>/ (a fresh directory; an existing one is refused,
# so a reused label cannot overwrite an earlier run's evidence):
#   trace.txt    tests/bpf/scst_cmd_timing.bt's output (CAW and SEC lines)
#   active.txt   'A <HH:MM:SS UTC> <epoch> test1=<n> test2=<n> ...' each second,
#                from each session's active_commands in sysfs
#   device.txt   the target, device and session list the start resolved
# Graded by tests/scst_cmd_timing_grade.py.
#
# WHY.  D-16NODE-SUSTAINED-IO-AUTHORITY-LEASES-RUN-OUT-UNDER-FULL-DATA-LOAD: the
# heartbeat's COMPARE AND WRITE waits its full 2 s bound in fleet-wide clusters at
# 16 nodes, and nothing in the guests' block layer leads the clusters (lapq_lds1).
# This times the CAW inside the target: before it is admitted, held on a block,
# executing (its READ(16), compare and WRITE on the backing file), and sending
# its response.  See the .bt header for the probes and why SCST's own
# measure_latency cannot be used (it zeroes every state interval over 1 s).
#
# The device is found from the sessions: the pool target whose sessions include
# every node of the lane ('<node>-mxfs-node' in the initiator name); exactly one
# must match.  start must therefore run after the lane's prep has logged in.
#
# Host safety (the lab host must not wedge):
#   - no SCST trace flag and no kernel log line: bpftrace writes to a file;
#   - SCST's measure_latency is NOT touched.  Toggling it suspends every LUN, and
#     writing a session's latency file while it is off dereferences NULL in the
#     host kernel (scst_sess_latency_store has no check);
#   - timeout(1) bounds the tracer and the sampler to <seconds> whatever happens
#     to the caller; stop sends SIGINT (bpftrace prints END and detaches), then
#     TERM, then KILL, each bounded; kprobes detach on exit in every case;
#   - no process-table scans: each process is found again only through the
#     pidfile written by the shell that exec'd it.
set -u
REPO=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
cd "$REPO"
ACT=${1:?"start|stop"}
EVD=/mxfs/evidence
BT=$REPO/tests/bpf/scst_cmd_timing.bt
SYS=/sys/kernel/scst_tgt/targets/iscsi

alive() { [ -n "${1:-}" ] && [ -d "/proc/$1" ]; }

case "$ACT" in
start)
    NODES=${2:?nodes}; LABEL=${3:?label}; SECS=${4:?seconds}
    case "$LABEL" in *[!A-Za-z0-9_.-]*|'') echo "bad label: $LABEL"; exit 2 ;; esac
    case "$SECS" in *[!0-9]*|'') echo "bad seconds: $SECS"; exit 2 ;; esac
    case "$NODES" in
        *[!0-9]*) NODE_LIST=$(printf '%s\n' "$NODES" | tr ', ' '\n\n' | grep .) ;;
        *)        NODE_LIST=$(seq 1 "$NODES" | sed 's/^/test/') ;;
    esac
    NN=$(printf '%s\n' $NODE_LIST | grep -c .)
    OUT=$EVD/$LABEL
    [ -e "$OUT" ] && { echo "SCT start: $OUT exists; use a fresh label"; exit 2; }
    mkdir -p "$OUT" || exit 2

    # The pool target whose sessions cover every node of the lane.
    match=""
    for t in "$SYS"/iqn.*:pool-*; do
        [ -d "$t/sessions" ] || continue
        hit=0
        for n in $NODE_LIST; do
            [ -d "$t/sessions/iqn.2004-10.com.ubuntu:01:$n-mxfs-node" ] && hit=$((hit + 1))
        done
        [ "$hit" = "$NN" ] && match="$match $t"
    done
    set -- $match
    if [ "$#" != 1 ]; then
        echo "SCT start: $# pool targets carry all $NN nodes' sessions (need exactly 1):$match"
        exit 1
    fi
    TGT=$1
    # tools/lun_pool.sh's own pairing: target ...:pool-NN exports device mxfspoolNN
    # (tgt_of / scstdev_of).  The target's luns/ directory is not read: it can be
    # empty while sessions remain (a lane releasing its LUN).
    DEV=mxfspool${TGT##*:pool-}
    case "$DEV" in mxfspool[0-9][0-9]) ;; *) echo "SCT start: device '$DEV' is not mxfspoolNN"; exit 1 ;; esac
    [ -d "/sys/kernel/scst_tgt/devices/$DEV" ] || { echo "SCT start: no SCST device $DEV"; exit 1; }
    SESS=""
    for n in $NODE_LIST; do SESS="$SESS $TGT/sessions/iqn.2004-10.com.ubuntu:01:$n-mxfs-node"; done
    { echo "target=$(basename "$TGT") device=$DEV nodes=$NN"; printf '%s\n' $SESS; } > "$OUT/device.txt"

    # Every probe must exist, or the tracer would refuse to start.
    for f in scst_cmd_init_done scst_do_check_blocked_dev scst_cmp_wr_local \
             scst_do_real_exec scst_cmd_done_local scst_tgt_cmd_done; do
        sudo -n grep -qE "[[:space:]]$f[[:space:]]+\[scst\]" /proc/kallsyms ||
            { echo "SCT start: symbol $f not in /proc/kallsyms"; exit 1; }
    done

    setsid nohup bash -c 'echo $$ > "$1"; exec sudo -n env TZ=UTC BPFTRACE_MAX_MAP_KEYS=65536 timeout --signal=INT --kill-after=10 "$2" bpftrace "$3" "$4"' \
        _ "$OUT/trace.pid" "$SECS" "$BT" "$DEV" > "$OUT/trace.txt" 2>&1 < /dev/null &
    # The sampler reads only sysfs counters of this lane's sessions.
    setsid nohup bash -c 'echo $$ > "$1"; shift; exec timeout "$1" bash -c '"'"'
        shift; while :; do
            l="A $(date -u +%T) $(date +%s)"
            for s in "$@"; do
                n=${s##*:}; n=${n%-mxfs-node}
                l="$l $n=$(cat "$s/active_commands" 2>/dev/null || echo NA)"
            done
            echo "$l"; sleep 1
        done'"'"' _ "$@"' _ "$OUT/active.pid" "$SECS" $SESS > "$OUT/active.txt" 2>&1 < /dev/null &

    ok=0
    for i in $(seq 1 40); do
        grep -q '^BEGIN ' "$OUT/trace.txt" 2>/dev/null && grep -q '^A ' "$OUT/active.txt" 2>/dev/null && { ok=1; break; }
        sleep 0.5
    done
    echo "SCT start label=$LABEL target=$(basename "$TGT") device=$DEV sessions=$NN/$NN secs=$SECS" \
         "tracer=$(grep -m1 '^Attaching' "$OUT/trace.txt" 2>/dev/null || echo NONE)" \
         "begin=$(grep -c '^BEGIN ' "$OUT/trace.txt" 2>/dev/null) sampler=$(grep -c '^A ' "$OUT/active.txt" 2>/dev/null)"
    [ "$ok" = 1 ] || { echo "SCT start: tracer or sampler did not start"; sed -n '1,20p' "$OUT/trace.txt"; exit 1; }
    ;;
stop)
    LABEL=${2:?label}
    case "$LABEL" in *[!A-Za-z0-9_.-]*|'') echo "bad label: $LABEL"; exit 2 ;; esac
    OUT=$EVD/$LABEL
    [ -d "$OUT" ] || { echo "SCT stop: no $OUT"; exit 2; }
    tp=$(cat "$OUT/trace.pid" 2>/dev/null); ap=$(cat "$OUT/active.pid" 2>/dev/null)
    if alive "$tp"; then
        sudo -n kill -INT "$tp" 2>/dev/null
        for i in $(seq 1 30); do alive "$tp" || break; sleep 0.5; done
        alive "$tp" && { sudo -n kill -TERM "$tp" 2>/dev/null; sleep 2; }
        alive "$tp" && sudo -n kill -KILL "$tp" 2>/dev/null
    fi
    alive "$ap" && kill -TERM "$ap" 2>/dev/null
    sleep 0.5
    caw=$(grep -c '^CAW ' "$OUT/trace.txt" 2>/dev/null); sec=$(grep -c '^SEC ' "$OUT/trace.txt" 2>/dev/null)
    lost=$(grep -ci 'lost' "$OUT/trace.txt" 2>/dev/null); a=$(grep -c '^A ' "$OUT/active.txt" 2>/dev/null)
    echo "SCT stop label=$LABEL caw=${caw:-0} sec=${sec:-0} end=$(grep -c '^END ' "$OUT/trace.txt" 2>/dev/null)" \
         "lost_lines=${lost:-0} active_samples=${a:-0} tracer_alive=$(alive "$tp" && echo yes || echo no)"
    [ "${caw:-0}" -gt 0 ] && [ "${sec:-0}" -gt 0 ] && ! alive "$tp" || exit 1
    ;;
*)
    echo "usage: $0 start <nodes> <label> <seconds> | stop <label>"; exit 2 ;;
esac
exit 0
