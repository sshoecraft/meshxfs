#!/bin/bash
# joiner_mount_wall.sh — how long a node's mount into a running cluster takes,
# and how much of it is the bootstrap's survivor scan, with the scan's re-read
# cadence (boot_scan_poll_ms) alternated between cycles: the A/B of
# D-MOUNT-HAS-A-FIXED-FIVE-SECOND-FLOOR-ON-ANY-LUN.
#
# WHY.  Every mount into a running cluster runs mxfs_bootstrap_survivor_scan
# (dlm/bootstrap.c), which watches the heartbeat table until a record changes,
# the proof that a live member exists.  It slept its whole early poll
# (MXFS_BOOTSTRAP_SCAN_EARLY_MS, 2500 ms) before its first re-read, while a
# live member's record changes every heartbeat (2000 ms), so every such mount
# paid 2.5 s there.  boot_scan_poll_ms=N (N > 0) re-reads every N ms instead;
# 0 (the default) is the same-build control.  The switch is written on the
# joiner before each mount, so one build serves both arms.
#
# What a cycle does, on a prepared pool pair (`./run.sh 2/net/mesh/direct
# --pool prep_cluster` first, inside the lap queue that holds the nodes): the
# first node stays mounted throughout (the live member the scan has to see);
# the second, the joiner, unmounts, has the cycle's boot_scan_poll_ms written
# and read back, optionally every module debug line turned on (the scan's end
# line, P-BOOT-SCAN-END, is a debug line), then mounts again with the mount
# timed on the node itself.  The joiner's kernel log from a mark written just
# before the mount to just after it is kept, and the scan's elapsed_ms,
# passes, poll_ms and moved are read from it.
#
# Usage: tests/joiner_mount_wall.sh
# Env:
#   MXFS_NODE_LIST  "A,B", the pool nodes a run.sh --pool prep was run on (a
#                   lap queue's '#@pool 2' hands them over); B is the joiner.
#                   There is no default: a node list of this script's own
#                   could name VMs another run holds.
#   CYCLES          mounts of the joiner (default 12)
#   POLLS           boot_scan_poll_ms values taken in turn, one a cycle, comma
#                   separated so a lap-queue line needs no quoting (default
#                   0,250: the control, then the fix)
#   DDS             debug-line settings taken in turn, one per pass through
#                   POLLS (default 1,0: the scan's end line read, then the
#                   print sites off, so a cycle's wall without the logging is
#                   measured too; with 1,0 and two POLLS the four combinations
#                   repeat every four cycles)
#   MOUNT_BUDGET    seconds for one mount (default 30: the release policy's
#                   stall limit for a file operation; a mount measured ~5 s)
#   UMOUNT_BUDGET   seconds for one unmount (default 30, the same limit)
# Each cycle prints one line:
#   JMW_CYCLE n= poll_ms= dd= umount_ms= mount_rc= mount_ms= scan_ms= passes=
#     scan_poll_ms= moved= occupied= window_ms= rest_ms= mark_seen=
# (scan fields '-' when the scan's end line was not printed: dd=0, or a mount
# whose scan found no occupied record); then one JMW_ARM line per (poll, dd)
# with the cycles' mount_ms min/mean/max and scan_ms min/mean/max, and RESULT:
# PASS when every cycle mounted inside its budget with its switch read back,
# FAIL otherwise.  The switch is put back to 0 on the joiner at the end.
# Evidence: /mxfs/evidence/joiner_mount_wall/<UTC stamp>/ (log, kmsg-<n>.txt)
set -u
REPO=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
SSHP="$REPO/tools/mxfs_sshpass.sh"
NL=${MXFS_NODE_LIST:?MXFS_NODE_LIST: the pool nodes, from a lap queue with #@pool 2 (tests/lap_queue.sh)}
IFS=, read -r -a NODES <<<"$NL"
[ "${#NODES[@]}" -eq 2 ] || { echo "MXFS_NODE_LIST=[$NL]: this script takes exactly two nodes" >&2; exit 2; }
A=${NODES[0]}
B=${NODES[1]}
CYCLES=${CYCLES:-12}
POLLS=${POLLS:-0,250}
DDS=${DDS:-1,0}
MOUNT_BUDGET=${MOUNT_BUDGET:-30}
UMOUNT_BUDGET=${UMOUNT_BUDGET:-30}
for v in "$CYCLES" "$MOUNT_BUDGET" "$UMOUNT_BUDGET" ${POLLS//,/ }; do
    case $v in ''|*[!0-9]*) echo "not a whole number: [$v]" >&2; exit 2 ;; esac
done
for v in ${DDS//,/ }; do case $v in 0|1) ;; *) echo "DDS takes 0 and 1 only: [$v]" >&2; exit 2 ;; esac; done
read -r -a PL <<<"${POLLS//,/ }"
read -r -a DL <<<"${DDS//,/ }"
[ "${#PL[@]}" -ge 1 ] && [ "${#DL[@]}" -ge 1 ] || { echo "POLLS and DDS need a value each" >&2; exit 2; }
MNT=/mnt/shared
PARAM=/sys/module/mxfs/parameters/boot_scan_poll_ms
EVID="/mxfs/evidence/joiner_mount_wall/$(date -u +%Y%m%dT%H%M%SZ)"
mkdir -p "$EVID" || exit 2
bad=0

on() {  # <host> <cmd> [timeout]
    timeout "${3:-60}" "$SSHP" "$1" "$2" </dev/null 2>&1 | grep -avE '^Warning:|^Unauthorized|^If you|^$'
    return "${PIPESTATUS[0]}"
}
say() { echo "[$(date +%H:%M:%S)] $*" | tee -a "$EVID/log"; }
mounted() { on "$1" "grep -c ' $MNT mxfs ' /proc/mounts" 20; }
dyndbg_b() {  # <+p|-p>: every debug line the module's logger prints, on the joiner
    on "$B" "echo 'module mxfs format \"%s%pV\" $1' > /proc/dynamic_debug/control && echo DD_OK" 20 | grep -q DD_OK \
        || say "dynamic debug $1 refused on $B"
}
restore() {
    dyndbg_b -p
    on "$B" "echo 0 > $PARAM" 20 > /dev/null
}
trap restore EXIT

for h in "$A" "$B"; do
    [ "$(mounted "$h")" = 1 ] || { say "FAIL: $h has no mxfs mount on $MNT; prepare the rig first"; exit 1; }
done
DEV=$(on "$B" "awk '\$2 == \"$MNT\" && \$3 == \"mxfs\" { print \$1 }' /proc/mounts" 20)
[ -n "$DEV" ] || { say "FAIL: cannot read the joiner's mounted device"; exit 1; }
[ -n "$(on "$B" "cat $PARAM" 20)" ] || { say "FAIL: $B's module has no boot_scan_poll_ms"; exit 1; }
say "nodes A=$A (stays mounted) B=$B (joiner) dev=$DEV builds: $(on "$A" 'cat /sys/module/mxfs/srcversion' 20) $(on "$B" 'cat /sys/module/mxfs/srcversion' 20) cycles=$CYCLES polls=[$POLLS] dds=[$DDS] budgets mount=${MOUNT_BUDGET}s umount=${UMOUNT_BUDGET}s"

declare -A ARM_N ARM_MSUM ARM_MMIN ARM_MMAX ARM_SN ARM_SSUM ARM_SMIN ARM_SMAX
for n in $(seq 1 "$CYCLES"); do
    i=$(( (n - 1) % ${#PL[@]} ))
    j=$(( ((n - 1) / ${#PL[@]}) % ${#DL[@]} ))
    poll=${PL[$i]}
    dd=${DL[$j]}
    um=$(on "$B" "s=\$(date +%s%N); timeout $UMOUNT_BUDGET umount $MNT; r=\$?; e=\$(date +%s%N); echo UMOUNT rc=\$r ms=\$(( (e - s) / 1000000 ))" $((UMOUNT_BUDGET + 30)))
    um_rc=$(echo "$um" | grep -ao 'UMOUNT rc=[0-9]*' | tail -1 | cut -d= -f2)
    um_ms=$(echo "$um" | grep -ao ' ms=[0-9]*' | tail -1 | cut -d= -f2)
    if [ "${um_rc:-x}" != 0 ] || [ "$(mounted "$B")" != 0 ]; then
        say "FAIL: cycle $n: $B did not unmount (rc=${um_rc:-none} ms=${um_ms:-none})"
        bad=1
        break
    fi
    got=$(on "$B" "echo $poll > $PARAM && cat $PARAM" 20)
    [ "$got" = "$poll" ] || { say "FAIL: cycle $n: $B boot_scan_poll_ms=$poll read back [$got]"; bad=1; break; }
    [ "$dd" = 1 ] && dyndbg_b +p
    mark="JMW-$(basename "$EVID")-$n"
    mt=$(on "$B" "echo '$mark mount poll_ms=$poll dd=$dd' > /dev/kmsg; t0=\$(date +%s); s=\$(date +%s%N); timeout $MOUNT_BUDGET mount -t mxfs $DEV $MNT; r=\$?; e=\$(date +%s%N); echo MOUNT rc=\$r ms=\$(( (e - s) / 1000000 )) t0=\$t0" $((MOUNT_BUDGET + 30)))
    [ "$dd" = 1 ] && dyndbg_b -p
    m_rc=$(echo "$mt" | grep -ao 'MOUNT rc=[0-9]*' | tail -1 | cut -d= -f2)
    m_ms=$(echo "$mt" | grep -ao ' ms=[0-9]*' | tail -1 | cut -d= -f2)
    t0=$(echo "$mt" | grep -ao ' t0=[0-9]*' | tail -1 | cut -d= -f2)
    # from the second the mount began: the previous mount's scan ended before
    # this cycle's unmount, switch write and debug-line write, each a round trip
    on "$B" "journalctl -k --since @${t0:-$(date +%s)} --no-pager -o short-unix" 60 > "$EVID/kmsg-$n.txt"
    # the scan's end line after this cycle's mark when the journal shows the
    # mark, else the window's last (mark_seen= says which)
    mark_seen=0
    grep -aqF "$mark" "$EVID/kmsg-$n.txt" && mark_seen=1
    se=$(awk -v m="$mark" -v ms="$mark_seen" 'ms == 0 || index($0, m) { seen = 1 } seen && /P-BOOT-SCAN-END/ { l = $0 } END { print l }' "$EVID/kmsg-$n.txt")
    f() { echo "$se" | grep -aoE " $1=-?[0-9]+" | head -1 | cut -d= -f2; }
    s_ms=$(f elapsed_ms); s_passes=$(f passes); s_poll=$(f poll_ms); s_moved=$(f moved); s_occ=$(f occupied); s_win=$(f window_ms)
    rest="-"
    [ -n "$s_ms" ] && [ -n "$m_ms" ] && rest=$(( m_ms - s_ms ))
    echo "JMW_CYCLE n=$n poll_ms=$poll dd=$dd umount_ms=${um_ms:--} mount_rc=${m_rc:--} mount_ms=${m_ms:--} scan_ms=${s_ms:--} passes=${s_passes:--} scan_poll_ms=${s_poll:--} moved=${s_moved:--} occupied=${s_occ:--} window_ms=${s_win:--} rest_ms=$rest mark_seen=$mark_seen" | tee -a "$EVID/log"
    if [ "${m_rc:-x}" != 0 ] || [ "$(mounted "$B")" != 1 ]; then
        say "FAIL: cycle $n: $B did not mount again (rc=${m_rc:-none} ms=${m_ms:-none}; MOUNT_BUDGET=${MOUNT_BUDGET}s)"
        bad=1
        break
    fi
    k="$poll/$dd"
    ARM_N[$k]=$(( ${ARM_N[$k]:-0} + 1 ))
    ARM_MSUM[$k]=$(( ${ARM_MSUM[$k]:-0} + m_ms ))
    { [ -z "${ARM_MMIN[$k]:-}" ] || [ "$m_ms" -lt "${ARM_MMIN[$k]}" ]; } && ARM_MMIN[$k]=$m_ms
    { [ -z "${ARM_MMAX[$k]:-}" ] || [ "$m_ms" -gt "${ARM_MMAX[$k]}" ]; } && ARM_MMAX[$k]=$m_ms
    if [ -n "$s_ms" ]; then
        ARM_SN[$k]=$(( ${ARM_SN[$k]:-0} + 1 ))
        ARM_SSUM[$k]=$(( ${ARM_SSUM[$k]:-0} + s_ms ))
        { [ -z "${ARM_SMIN[$k]:-}" ] || [ "$s_ms" -lt "${ARM_SMIN[$k]}" ]; } && ARM_SMIN[$k]=$s_ms
        { [ -z "${ARM_SMAX[$k]:-}" ] || [ "$s_ms" -gt "${ARM_SMAX[$k]}" ]; } && ARM_SMAX[$k]=$s_ms
    fi
done

for k in "${!ARM_N[@]}"; do
    sc="-"
    [ -n "${ARM_SN[$k]:-}" ] && sc="${ARM_SMIN[$k]}/$(( ARM_SSUM[$k] / ARM_SN[$k] ))/${ARM_SMAX[$k]} (n=${ARM_SN[$k]})"
    echo "JMW_ARM poll_ms=${k%/*} dd=${k#*/} cycles=${ARM_N[$k]} mount_ms_min_mean_max=${ARM_MMIN[$k]}/$(( ARM_MSUM[$k] / ARM_N[$k] ))/${ARM_MMAX[$k]} scan_ms_min_mean_max=$sc" | tee -a "$EVID/log"
done
if [ "$bad" = 0 ]; then
    say "RESULT: PASS $CYCLES joiner mounts, each inside ${MOUNT_BUDGET}s with its switch read back; evidence $EVID"
    exit 0
fi
say "RESULT: FAIL; evidence $EVID"
exit 1
