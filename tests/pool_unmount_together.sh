#!/bin/bash
# pool_unmount_together.sh <label> — every pool node unmounts at the same
# instant, then every node mounts again: does a whole-cluster clean unmount
# leave a volume the cluster can mount?
#
# D-4NETMESH-CLEAN-UNMOUNT-LEAVES-SLICE-ACTIVE-REMOUNT-REFUSED: when every node
# unmounts at once, each one's masters are tearing down too and drop its
# releases (P-TEARDOWN-MSG-DROP), so its release-all's acknowledgement barrier
# expires; with dl_relall_barrier_expiry_unclean=1 that departure is unclean
# (heartbeat record ACTIVE, for a survivor to recover), but no node survives,
# and the remount is refused (P305-PR-SAME-BOOT-DIRTY-PREDECESSOR, 'MXFS DLM
# init failed').  dl_relall_expiry_survivor_only=1 is the candidate fix.
#
# Run as a '#@pool' lap-queue line on a mounted pool, after a lap that leaves
# the nodes holding many grants (tests/rig_depart_wall.sh with KEEP_SEED=1):
#   1  the unmounts: one ssh per node, started together, each timed on the node
#   2  the remounts: each node in turn, timed; the mount's stderr kept
#   3  each node's kernel log from the mark: the barrier, the verdict
#      (P-DEPART-UNCLEAN-UNACKED / P-DEPART-UNACKED-NO-SURVIVOR), P305 refusals
# Verdict: FAIL on an unmount over 30 s or rc != 0, a remount that fails or
# takes 30 s or more, or a fault line.  The barrier and verdict lines are
# reported.  Every node is left mounted when it can be (the next queue line
# reads the volume).
#
# Environment:
#   STAGGER_MS=<ms>       the nodes leave in reverse order, this far apart (default 0: all at one instant)
#   WAVES="<n>:<s> ..."   they leave in groups, in the pool's order: "11:0 3:14 2:29" is eleven at once, three more
#                         14 s and the last two 29 s after them, the order of the run in which 28 releases were left
#                         behind (D-16NETMESH-CLUSTER-UNMOUNT-STRANDS-RELEASES-JOURNALS-UNREPLAYED).  The counts
#                         must add up to the pool.
#   REMOUNT=together      the first node mounts, then the others at once (default: each in turn)
#   NEED_CLEAN=1          a departure that went unclean with releases unacknowledged fails the lap (default: reported)
#   COUNTERS="<name> ..." module counters read before the unmounts and after the remounts: the TOTALS line gives each
#                         one's increase over all nodes
# TOTALS (one line, from the kernel logs of the unmounts): the departures that went unclean, the releases left and the
# longest wait of the last barrier, how often a master's "not here yet" was heard in it (refusals), and the asks for a
# ledger page put off because the asker's view of the members differed (deferred_view, a lower bound: a node logs at
# most 4 of its answers a second).
#
# Bound (derived): followers 30 (all nodes at once) + unmounts 75 (concurrent;
# the node's own 60 s bound + ssh) + the last wave's delay + remounts N x 115
# (100 s bound + ssh; 2 x 115 with REMOUNT=together) + logs 50 (all at once);
# 2 nodes: 30 + 75 + 230 + 50 = 385 s.
# Exit: 0 PASS, 1 FAIL, 2 ABORT.
set -u
# a lap queue takes no value with a space in it: WAVES and COUNTERS may be separated by commas
WAVES=${WAVES:-} COUNTERS=${COUNTERS:-}
WAVES=${WAVES//,/ } COUNTERS=${COUNTERS//,/ }
LABEL=${1:?label}
[ -n "${MXFS_POOL_NODES:-}" ] || { echo "RESULT: ABORT label=$LABEL no pool nodes: run it from a lap queue with '#@pool'"; exit 2; }
cd "$(dirname "$0")/.." || exit 2
OUT=/mxfs/evidence/$(date -u +%Y%m%dT%H%M%SZ)_together_$LABEL
mkdir -p "$OUT" || exit 2
. tests/lib/rig.sh
MNT=/mnt/shared
IFS=, read -r -a NODES <<<"$MXFS_POOL_NODES"
MARK="TOGETHER-$LABEL-$$"
KF=/root/together.$LABEL.$$.kmsg
failed=""
WAVES=${WAVES:-} REMOUNT=${REMOUNT:-turn} NEED_CLEAN=${NEED_CLEAN:-0} COUNTERS=${COUNTERS:-}
case $REMOUNT in turn|together) ;; *) echo "RESULT: ABORT label=$LABEL REMOUNT is turn or together"; exit 2 ;; esac
DELAY=(); at=0
for w in $WAVES; do
    [[ $w =~ ^[0-9]+:[0-9]+$ ]] || { echo "RESULT: ABORT label=$LABEL WAVES is '<nodes>:<seconds> ...', not [$WAVES]"; exit 2; }
    for ((k = 0; k < ${w%%:*}; k++)); do DELAY[$at]=${w#*:}; at=$((at + 1)); done
done
[ -z "$WAVES" ] || [ "$at" = "${#NODES[@]}" ] || { echo "RESULT: ABORT label=$LABEL WAVES names $at nodes, the pool has ${#NODES[@]}"; exit 2; }
# every_node <function>: that function for every node at once, each in a shell of its own with its output printed in
# the pool's order; one that ended the lap there (ABORT) ends it here
every_node() {
    local n rc=0 pids=() i=0
    for n in "${NODES[@]}"; do ( "$1" "$n" ) > "$OUT/$1_$n.out" & pids+=($!); done
    for n in "${NODES[@]}"; do wait "${pids[$i]}" || rc=2; i=$((i + 1)); cat "$OUT/$1_$n.out"; done
    [ "$rc" = 0 ] || exit 2
}
echo "TOGETHER start $(date -u +%FT%TZ) label=$LABEL pool=$MXFS_POOL_NODES out=$OUT"
declare -A NDEV
counters() { # <node> <file>
    [ -n "$COUNTERS" ] || return 0
    measure "$1" 20 "$OUT/$2_$1.txt" '^COUNTERS_READ$' "the counters on $1" \
        "for c in $COUNTERS; do echo COUNT \$c \$(cat /sys/module/mxfs/parameters/\$c); done; echo COUNTERS_READ"
}
begin() {
    local n=$1
    kmsg_follow_start "$n" "$MARK" "$KF"
    counters "$n" cnt0
    measure "$n" 20 "$OUT/dev_$n.txt" '^MOUNTS=[0-9]+$' "the mount on $n" \
        "awk '\$2==\"$MNT\" && \$3==\"mxfs\" {print \"DEV=\" \$1}' /proc/mounts; echo SRCVERSION=\$(cat /sys/module/mxfs/srcversion); echo PARAMS expiry_unclean=\$(cat /sys/module/mxfs/parameters/dl_relall_barrier_expiry_unclean) survivor_only=\$(cat /sys/module/mxfs/parameters/dl_relall_expiry_survivor_only 2>/dev/null); echo MOUNTS=\$(awk '\$2==\"$MNT\" && \$3==\"mxfs\"' /proc/mounts | wc -l)"
    grep -aq '^MOUNTS=1$' "$OUT/dev_$n.txt" || { echo "RESULT: ABORT label=$LABEL $n is not mounted on $MNT evidence=$OUT"; exit 2; }
}
every_node begin
for n in "${NODES[@]}"; do
    d=$(grep -a '^DEV=' "$OUT/dev_$n.txt" | head -1); NDEV[$n]=${d#DEV=}
    echo "  $n: ${NDEV[$n]} $(grep -a '^SRCVERSION=\|^PARAMS ' "$OUT/dev_$n.txt" | tr '\n' ' ')"
done

# 1  the unmounts, together.  STAGGER_MS (default 0: all at one instant, as before) starts them in REVERSE node
# order, this many ms apart: the last node is already tearing down when the others release their grants, so their
# releases to it meet a master in teardown (with dbg_goodbye_hold_ms armed on it, still there when its GOODBYE
# lands) -- the ordering of the 2-node board failures of D-4NETMESH-CLEAN-UNMOUNT-LEAVES-SLICE-ACTIVE-REMOUNT-REFUSED.
STAGGER_MS=${STAGGER_MS:-0}
case $STAGGER_MS in ''|*[!0-9]*) echo "RESULT: ABORT label=$LABEL STAGGER_MS must be whole milliseconds"; exit 2 ;; esac
ORDER=("${NODES[@]}")
if [ "$STAGGER_MS" -gt 0 ]; then
    ORDER=()
    for ((k = ${#NODES[@]} - 1; k >= 0; k--)); do ORDER+=("${NODES[$k]}"); done
    echo "INFO unmounts staggered ${STAGGER_MS} ms apart, in the order: ${ORDER[*]}"
fi
[ -z "$WAVES" ] || echo "INFO unmounts in waves (<nodes>:<seconds after the first>): $WAVES"
first=1 at=0
for n in "${ORDER[@]}"; do
    [ "$first" = 1 ] || { [ "$STAGGER_MS" -gt 0 ] && sleep "$(awk -v m="$STAGGER_MS" 'BEGIN { printf "%.3f", m / 1000 }')"; }
    first=0
    ( sleep "${DELAY[$at]:-0}"; rsx 75 "$n" "s=\$(date +%s%N); timeout 60 umount $MNT; rc=\$?; echo UMOUNT rc=\$rc ms=\$(( (\$(date +%s%N) - s) / 1000000 )) mounted_after=\$(grep -c ' $MNT mxfs ' /proc/mounts)" > "$OUT/umount_$n.txt" ) &
    at=$((at + 1))
done
wait
umax=0
for n in "${NODES[@]}"; do
    capture_require "$OUT/umount_$n.txt" '^UMOUNT rc=[0-9]+ ms=[0-9]+ mounted_after=[0-9]+$' "the unmount on $n"
    r=$(grep -a '^UMOUNT rc=' "$OUT/umount_$n.txt" | tail -1); echo "  unmount $n: $r"
    ms=$(echo "$r" | sed -n 's/.* ms=\([0-9]*\) .*/\1/p')
    [ "${ms:-0}" -le "$umax" ] || umax=$ms
    case "$r" in "UMOUNT rc=0 "*" mounted_after=0") [ "$ms" -lt 30000 ] || failed="$failed $n's unmount took $ms ms;" ;; *) failed="$failed $n's unmount: $r;" ;; esac
done

# 2  the remounts, each in turn, or one and then the others at once
remount() {
    local n=$1
    measure "$n" 115 "$OUT/mount_$n.txt" '^MOUNT rc=[0-9]+ ms=[0-9]+$' "the remount on $n" \
        "s=\$(date +%s%N); timeout 100 mount -t mxfs ${NDEV[$n]} $MNT 2>&1 | head -3; rc=\${PIPESTATUS[0]}; echo MOUNT rc=\$rc ms=\$(( (\$(date +%s%N) - s) / 1000000 ))"
}
remount "${NODES[0]}"
pids=()
for n in "${NODES[@]:1}"; do
    if [ "$REMOUNT" = turn ]; then remount "$n"; else ( remount "$n" ) & pids+=($!); fi
done
for p in "${pids[@]}"; do wait "$p" || { echo "RESULT: ABORT label=$LABEL a remount was not measured evidence=$OUT"; exit 2; }; done
for n in "${NODES[@]}"; do
    r=$(grep -a '^MOUNT rc=' "$OUT/mount_$n.txt" | tail -1); echo "  remount $n: $r $(grep -av '^MOUNT rc=' "$OUT/mount_$n.txt" | head -1 | cut -c1-120)"
    ms=${r##*ms=}
    case "$r" in "MOUNT rc=0 "*) [ "$ms" -lt 30000 ] || failed="$failed $n's remount took $ms ms;" ;; *) failed="$failed $n's remount: $r;" ;; esac
done

# 3  the logs
logs() {
    window_into "$OUT/kmsg_$1.txt" "$1" 30 "$MARK" "$KF"
    rs 20 "$1" "kill \$(cat $KF.pid) 2>/dev/null; rm -f $KF $KF.pid" > /dev/null
    counters "$1" cnt1
}
every_node logs
t_unc=0 t_left=0 t_ref=0 t_view=0 t_ms=0
for n in "${NODES[@]}"; do
    f=$OUT/kmsg_$n.txt
    count_file_into unc "$f" 'P-DEPART-UNCLEAN-UNACKED'
    count_file_into nos "$f" 'P-DEPART-UNACKED-NO-SURVIVOR'
    count_file_into p305 "$f" 'P305-PR-SAME-BOOT-DIRTY-PREDECESSOR'
    count_file_into dif "$f" 'MXFS DLM init failed'
    count_file_into fault "$f" 'BUG:\|Oops\|hutting down filesystem\|MX-DOUBLEGRANT'
    echo "  $n verdicts: unclean_unacked=$unc no_survivor_clean=$nos p305_refused=$p305 dlm_init_failed=$dif fault=$fault $(grep -a 'P-RELALL-ACK-BARRIER .*phase=post' "$f" | tail -1 | grep -ao 'unacked_start=[0-9]* .*stall=[0-9]* ceiling=[0-9]*')"
    [ "$fault" = 0 ] || failed="$failed fault line on $n;"
    count_file_into view "$f" 'P-HOFF-FREQ-EXIT .*exit=defer-view'
    bar=$(grep -a 'P-RELALL-ACK-BARRIER .*phase=post' "$f" | tail -1)
    read -r left bms <<<"$(sed -n 's/.* unacked_end=\([0-9]*\) ms=\([0-9]*\) .*/\1 \2/p' <<<"$bar")"
    ref=$(sed -n 's/.* refusals=\([0-9]*\) .*/\1/p' <<<"$bar")
    t_unc=$((t_unc + unc)) t_left=$((t_left + ${left:-0})) t_ref=$((t_ref + ${ref:-0})) t_view=$((t_view + view))
    [ "${bms:-0}" -le "$t_ms" ] || t_ms=$bms
done
cnt_line=""
for c in $COUNTERS; do
    a=$(cat "$OUT"/cnt0_*.txt | awk -v c="$c" '$1 == "COUNT" && $2 == c {s += $3} END {print s + 0}')
    b=$(cat "$OUT"/cnt1_*.txt | awk -v c="$c" '$1 == "COUNT" && $2 == c {s += $3} END {print s + 0}')
    cnt_line="$cnt_line $c=+$((b - a))"
done
echo "TOTALS label=$LABEL unclean=$t_unc left=$t_left refusals=$t_ref deferred_view=$t_view barrier_max_ms=$t_ms umount_max_ms=$umax$cnt_line"
[ "$NEED_CLEAN" = 0 ] || [ "$t_unc" = 0 ] || failed="$failed $t_unc departures went unclean with $t_left releases left;"
if [ -n "$failed" ]; then echo "RESULT: FAIL label=$LABEL:$failed evidence=$OUT"; exit 1; fi
echo "RESULT: PASS label=$LABEL every node unmounted together and mounted again evidence=$OUT"
exit 0
