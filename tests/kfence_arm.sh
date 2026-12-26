#!/bin/bash
# tests/kfence_arm.sh <sample_interval_ms> <label> — arm the guest kernel's KFENCE on every node of the lap
# queue's pool (MXFS_POOL_NODES), at run time, and read it back.
# tests/kfence_arm.sh report <label> — keep each pool node's kernel log, as followed into a file on the node from the
# arm's marker on (dmesg --follow, started by the arm), and count its KFENCE reports
# ('BUG: KFENCE:'), use-after-free lines and other BUG/Oops lines: 'KFENCE-REPORT node=<n> kfence=<c> uaf=<c>
# bug=<c>' per node and one 'RESULT: PASS|FAIL label=<l> kfence=<sum> ...' (FAIL on any KFENCE or BUG line).
#
# WHY.  D-UNLOCKED-B-LOG-ITEM-DEREFS-IN-MXFS-BUFFER-WALKS-READ-FREEABLE-BLI: MXFS buffer walks read a buffer's log
# item holding only RCU or a b_hold, and the item can be freed under the buffer lock.  A use-after-free READ of slab
# memory corrupts nothing by itself and is invisible unless the freed object sits on a guarded page.  KFENCE does that
# for a sample of allocations: an access to a freed KFENCE object faults and prints 'BUG: KFENCE: use-after-free read'
# with both stacks.  The lab's guests (Ubuntu 24.04, 6.8.0-101-generic) are built with CONFIG_KFENCE=y and
# CONFIG_KFENCE_SAMPLE_INTERVAL=0 (off at boot); since 5.18 writing a nonzero /sys/module/kfence/parameters/
# sample_interval enables it late (kfence_enable_late), so no reboot, boot parameter or kernel rebuild is needed.
# slub_debug=FPU would need a boot parameter, so it is not used.  KFENCE samples one allocation per interval into a
# 255-object pool (CONFIG_KFENCE_NUM_OBJECTS), so it detects some fraction of such reads, never all: a clean run
# under it is weak evidence, a report is strong.
#
# Prints per node 'KFENCE node=<n> interval=<ms read back>' and one 'RESULT: PASS|ABORT label=<l> ...' line.
# Bound: arm = one 20 s ssh per node in parallel, then the follower start (one 20 s ssh plus a 1 s mark poll per
# node, in parallel; ~3 s when healthy) -> 40 s; report = one 30 s ssh per node in parallel -> 40 s.
set -u
IV=${1:?sample interval in ms (e.g. 1), or report}
LABEL=${2:?label}
[ -n "${MXFS_POOL_NODES:-}" ] || { echo "RESULT: ABORT label=$LABEL no pool nodes: run it from a lap queue with '#@pool N'"; exit 2; }
cd "$(dirname "$0")/.." || exit 2
OUT=/mxfs/evidence/$(date -u +%Y%m%dT%H%M%SZ)_kfence_$LABEL
mkdir -p "$OUT" || exit 2
. tests/lib/rig.sh
IFS=, read -r -a NODES <<<"$MXFS_POOL_NODES"
P=/sys/module/kfence/parameters/sample_interval
# ARMED, POSITIVELY (lapq_bli1's READ amendment, switch_review_1113f B Q6/Q7).  The first version read 'enabled'
# as a count of the boot-time 'kfence: initialized' line in dmesg, which scrolls out of the ring once a node has
# logged enough: rows after the first read enabled=0 while nothing about KFENCE had changed (lapq_bli1/bli2,
# 2026-11-15), so that reading could prove neither state.  The state is now read where KFENCE keeps it,
# /sys/kernel/debug/kfence/stats ('enabled: 1', 'total allocations: N'), with the loaded bli_rcu_free and the
# boot_id, at arm and again at report; the arm writes a per-row marker to /dev/kmsg and the report counts only
# the lines after it (WINDOWED: the ring survives rmmod/insmod, so a C row's report must not be charged to the
# next F row).
STATE='mountpoint -q /sys/kernel/debug || mount -t debugfs none /sys/kernel/debug; S=/sys/kernel/debug/kfence/stats; echo KFSTATE enabled=$(sed -n "s/^enabled: *//p" $S 2>/dev/null) allocs=$(sed -n "s/^total allocations: *//p" $S 2>/dev/null) interval=$(cat /sys/module/kfence/parameters/sample_interval 2>/dev/null) bli_rcu_free=$(cat /sys/module/mxfs/parameters/bli_rcu_free 2>/dev/null || echo none) boot=$(cat /proc/sys/kernel/random/boot_id)'
kv() { sed -n "s/.* $2=\([^ ]*\).*/\1/p" <<<" $1"; }
# FOLLOWED, NOT RING-READ (lapq_bli3, 2026-11-16): the guests' ring is 16 MB and a 3-node path_fabric row logs
# ~120k MXFS lines in its 4.5 minutes, so the arm marker had left the ring by report time on all 8 rows and every
# report was VOID (arm-marker-scrolled-out) -- correctly, since a KFENCE report printed early in the row would have
# gone with it.  The arm now starts a detached 'dmesg --follow' into a file on each node (kmsg_follow_start,
# tests/lib/rig.sh: it writes the marker and refuses unless the file shows it), and the report grades that file.
# dmesg --follow re-reads on EPIPE, so a follower that fell more than a whole ring behind would skip records
# silently; the report therefore also requires the follower alive and caught up (the ring's newest line, read 2 s
# before the file, present in the file), and VOIDs the row otherwise.
NF=/root/kfence_${LABEL//[^A-Za-z0-9._-]/_}.kmsg
MARK="KFENCE-ARM-MARK label=$LABEL"
if [ "$IV" = report ]; then
    ARM=$(ls -d /mxfs/evidence/*_kfence_"$LABEL" 2>/dev/null | while read -r d; do [ -s "$d/arm.state" ] && echo "$d"; done | tail -1)
    for n in "${NODES[@]}"; do
        ( measure "$n" 30 "$OUT/kmsg_$n.txt" '^KMSG_END$' "the followed kernel log of $n" \
            "$STATE; RL=\$(dmesg | tail -1); sleep 2; if [ -f $NF.pid ] && kill -0 \$(cat $NF.pid) 2>/dev/null; then echo FOLLOWER alive=1; else echo FOLLOWER alive=0; fi; echo \"RINGLAST \$RL\"; echo KMSG_BEGIN; sed -n '/$MARK/,\$p' $NF 2>/dev/null; echo KMSG_END; [ -f $NF.pid ] && kill \$(cat $NF.pid) 2>/dev/null; true" ) &
    done
    wait
    tk=0; tb=0; void=""
    for n in "${NODES[@]}"; do
        f="$OUT/kmsg_$n.txt"
        now=$(grep -a '^KFSTATE ' "$f" | tail -1); was=$(grep -a "^$n " "${ARM:-/nonexistent}/arm.state" 2>/dev/null | tail -1)
        # files, not shell variables: a followed log is tens of MB, and here-strings of it cost ~25 s a report
        body="$OUT/body_$n.txt"; w="$OUT/window_$n.txt"
        awk '/^KMSG_BEGIN$/ {on=1; next} /^KMSG_END$/ {on=0} on' "$f" > "$body"
        rl=$(sed -n 's/^RINGLAST //p' "$f" | tail -1)
        if [ -z "$was" ]; then void="$void $n:no-arm-state"
        elif [ "$(kv "$now" boot)" != "$(kv "$was" boot)" ]; then void="$void $n:rebooted"
        elif [ "$(kv "$now" enabled)" != 1 ]; then void="$void $n:kfence-disabled-at-report"
        elif [ "$(kv "$now" allocs)" -le "$(kv "$was" allocs)" ] 2>/dev/null; then void="$void $n:no-allocations-sampled"
        elif [ "$(kv "$now" bli_rcu_free)" != "$(kv "$was" bli_rcu_free)" ]; then void="$void $n:bli_rcu_free-changed"
        elif ! grep -aqF -- "$MARK" "$body"; then void="$void $n:arm-marker-not-in-followed-log"
        elif ! grep -aq '^FOLLOWER alive=1$' "$f"; then void="$void $n:follower-died"
        elif [ -z "$rl" ] || ! grep -aqF -- "$rl" "$body"; then void="$void $n:follower-behind-ring"
        fi
        # windowed: only the lines after this row's arm marker
        awk -v m="$MARK" 'index($0, m) {on=1; next} on' "$body" > "$w"
        k=$(grep -ac 'BUG: KFENCE:' "$w"); u=$(grep -aci 'use-after-free' "$w")
        b=$(grep -a -E 'BUG:|Oops|general protection' "$w" | grep -avc 'BUG: KFENCE:')
        echo "KFENCE-REPORT node=$n kfence=$k uaf=$u bug=$b arm=[$(kv "$was" enabled)/$(kv "$was" allocs)/$(kv "$was" bli_rcu_free)] report=[$(kv "$now" enabled)/$(kv "$now" allocs)/$(kv "$now" bli_rcu_free)]"
        grep -a -A3 'BUG: KFENCE:' "$w" | head -20 | sed "s/^/  $n: /"
        rm -f "$body"
        tk=$((tk + k)); tb=$((tb + b))
    done
    if [ "$tk" != 0 ] || [ "$tb" != 0 ]; then
        echo "RESULT: FAIL label=$LABEL kfence=$tk bug=$tb evidence=$OUT"; exit 1
    fi
    if [ -n "$void" ]; then
        echo "RESULT: VOID label=$LABEL kfence=0 bug=0 not positively armed:$void evidence=$OUT"; exit 3
    fi
    echo "RESULT: PASS label=$LABEL kfence=0 bug=0 evidence=$OUT"; exit 0
fi
case "$IV" in ''|*[!0-9]*) echo "RESULT: ABORT label=$LABEL interval must be a number of ms or report"; exit 2 ;; esac
# Any follower an earlier row left running (a lap that ABORTed before its report) is stopped and its file removed,
# so followers never pile up on a node.
for n in "${NODES[@]}"; do
    ( measure "$n" 20 "$OUT/kfence_$n.txt" '^KFSTATE ' "KFENCE on $n" \
        "for p in /root/kfence_*.kmsg.pid; do [ -f \"\$p\" ] || continue; kill \$(cat \"\$p\") 2>/dev/null; rm -f \"\$p\" \"\${p%.pid}\"; done; echo $IV > $P; $STATE" ) &
done
wait
# The follower writes this row's marker and must show it in its file (kmsg_follow_start ABORTs otherwise).
for n in "${NODES[@]}"; do
    ( ( kmsg_follow_start "$n" "$MARK" "$NF" ) > "$OUT/follow_$n.log" 2>&1; echo $? > "$OUT/follow_$n.rc" ) &
done
wait
bad=0
for n in "${NODES[@]}"; do
    l=$(grep -a '^KFSTATE ' "$OUT/kfence_$n.txt" 2>/dev/null | tail -1)
    frc=$(cat "$OUT/follow_$n.rc" 2>/dev/null)
    echo "KFENCE node=$n ${l#KFSTATE } follower_rc=${frc:-none}"
    [ "$frc" = 0 ] || sed "s/^/  $n follower: /" "$OUT/follow_$n.log" | head -5
    echo "$n ${l#KFSTATE }" >> "$OUT/arm.state"
    { [ "$(kv "$l" enabled)" = 1 ] && [ "$(kv "$l" interval)" = "$IV" ] && [ -n "$(kv "$l" allocs)" ] && [ "$frc" = 0 ]; } || bad=$((bad + 1))
done
if [ "$bad" != 0 ]; then
    echo "RESULT: ABORT label=$LABEL KFENCE not armed at interval=$IV on $bad of ${#NODES[@]} node(s) evidence=$OUT"
    exit 2
fi
echo "RESULT: PASS label=$LABEL KFENCE armed interval=${IV}ms on ${#NODES[@]} node(s) evidence=$OUT"
