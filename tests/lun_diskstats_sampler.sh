#!/bin/bash
# lun_diskstats_sampler.sh — sample /proc/diskstats once a second on every node
# of a lane while a row runs, then pull the samples back.
#
#   tests/lun_diskstats_sampler.sh start   <nodes> <label> <seconds>
#   tests/lun_diskstats_sampler.sh collect <nodes> <label> <outdir>
#
# nodes: a count (test1..testN) or a comma/space list of node names
# ("$MXFS_NODE_LIST" from a lap queue).
#
# WHY.  D-16NODE-SUSTAINED-IO-AUTHORITY-LEASES-RUN-OUT-UNDER-FULL-DATA-LOAD: at 16
# nodes under sustained_io the heartbeat's COMPARE AND WRITE hits its 2 s cap in
# fleet-synchronous clusters at nearly fixed offsets into each fio phase (lapq_lig4,
# both arms), and the two hypotheses tested so far (bytes in flight, PR IN bursts)
# are falsified.  What the guests send besides their 1 MiB data in those seconds --
# cache flushes, small writes, root-disk writeback -- was never counted.  The
# kernel's per-device counters are free to read and need no trace flag on the host.
#
# What each node writes, to /dev/shm/lds_<label>.txt (tmpfs; nothing touches the
# guest's root disk or the LUN):
#   H <hostname> lun=<mxfs mount source> root=<root mount source>   once, at start
#   T <epoch.ms> <HH:MM:SS local>                                     each second
#   <the /proc/diskstats lines of sd*, vd*, nvme*n*, dm-*>            each second
# The local HH:MM:SS is what the kept kernlogs' '[Day Mon dd HH:MM:SS yyyy]' stamps
# use, so a grader can line the samples up with the beats at the cap per node.
#
# start returns once every node has its sampler running (or has said why not); the
# sampler stops by itself after <seconds> (timeout on the node), so nothing is left
# running if collect never comes.  collect reads each file back and removes it.
#
# Never wedges the lab host: every ssh is bounded, per-node rc files, no
# process-table scans (pgrep -f / ps) here or on the nodes; a node's sampler is
# found again only through its own pidfile.
set -u
REPO=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
cd "$REPO"
SSH=tools/mxfs_sshpass.sh
ACT=${1:?"start|collect"}; NODES=${2:?nodes}; LABEL=${3:?label}
case "$LABEL" in *[!A-Za-z0-9_.-]*) echo "bad label: $LABEL"; exit 2 ;; esac
case "$NODES" in
    *[!0-9]*) NODE_LIST=$(printf '%s\n' "$NODES" | tr ', ' '\n\n' | grep .) ;;
    *)        NODE_LIST=$(seq 1 "$NODES" | sed 's/^/test/') ;;
esac
NN=$(printf '%s\n' $NODE_LIST | grep -c .)
F=/dev/shm/lds_$LABEL.txt
P=/dev/shm/lds_$LABEL.pid
D=$(mktemp -d)

case "$ACT" in
start)
    SECS=${4:?seconds}
    case "$SECS" in *[!0-9]*|'') echo "bad seconds: $SECS"; exit 2 ;; esac
    # The loop goes to the node as a file on ssh's stdin (no quoting through two
    # shells), runs there under its own timeout, and its pid goes to a pidfile.
    # bash reads the file, so a noexec /dev/shm does not matter.
    cat > "$D/loop.sh" <<'EOF'
echo H "$(hostname)" lun="$(awk '$3=="mxfs"{print $1; exit}' /proc/mounts)" root="$(awk '$2=="/"{print $1; exit}' /proc/mounts)"
while :; do
    echo T "$(date +%s.%3N)" "$(date +%T)"
    grep -E ' (sd[a-z]+|vd[a-z]+|nvme[0-9]+n[0-9]+|dm-[0-9]+) ' /proc/diskstats
    sleep 1
done
EOF
    S=/dev/shm/lds_$LABEL.sh
    CMD="rm -f $F $P; cat > $S || exit 3; setsid nohup timeout $SECS bash $S > $F 2>&1 < /dev/null & echo \$! > $P; sleep 1.5; echo started pid=\$(cat $P) lines=\$(wc -l < $F) \$(head -1 $F)"
    for n in $NODE_LIST; do
        ( timeout 30 $SSH "$n" "$CMD" < "$D/loop.sh" > "$D/t.$n" 2>/dev/null; echo $? > "$D/rc.$n" ) &
    done
    wait
    ok=0
    for n in $NODE_LIST; do
        line=$(grep -a '^started' "$D/t.$n" | tail -1)
        echo "$n rc=$(cat "$D/rc.$n") ${line:-NO-START-LINE}"
        case "$line" in *" H "*lun=/dev/*) ok=$((ok + 1)) ;; esac
    done
    echo "LDS start label=$LABEL secs=$SECS nodes_started=$ok/$NN"
    [ "$ok" = "$NN" ] || { echo "LDS start: not every node is sampling with its LUN named"; exit 1; }
    ;;
collect)
    OUT=${4:?outdir}
    mkdir -p "$OUT" || exit 2
    for n in $NODE_LIST; do
        ( timeout 60 $SSH "$n" "cat $F; rm -f $F $P /dev/shm/lds_$LABEL.sh" < /dev/null > "$OUT/$n.txt" 2>/dev/null; echo $? > "$D/rc.$n" ) &
    done
    wait
    ok=0
    for n in $NODE_LIST; do
        t=$(grep -c '^T ' "$OUT/$n.txt" 2>/dev/null)
        echo "$n rc=$(cat "$D/rc.$n") samples=${t:-0}"
        [ "$(cat "$D/rc.$n")" = 0 ] && [ "${t:-0}" -gt 0 ] && ok=$((ok + 1))
    done
    echo "LDS collect label=$LABEL out=$OUT nodes_with_samples=$ok/$NN"
    [ "$ok" = "$NN" ] || exit 1
    ;;
*)
    echo "usage: $0 start|collect <nodes> <label> <seconds|outdir>"; exit 2 ;;
esac
exit 0
