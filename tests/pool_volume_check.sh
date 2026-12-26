#!/bin/bash
# pool_volume_check.sh -- the volume a lap left on the pool's nodes, checked where it lies: every
# node unmounts it in turn, each unmount timed, then the tree's checker and the TCP authority
# ledger's holder census read it with nothing mounted, and (REMOUNT=1) every node mounts it again.
#
# WHY A STEP OF ITS OWN.  A lap queue's './run.sh <config> --pool chk_clean' line runs
# tests/tooling/chk_clean.sh, the cold audit (every node unmounts, one audits with chk_mxfs and the
# ledger census, every node mounts again), but run.sh runs alloc_witness ahead of it under the same
# run id (run.sh in_only: chk_clean's verdict needs alloc_witness's sealed witness), so that audit
# reads the volume after another allocation workload and its own mounts, and it times only the
# row.  This step reads the volume exactly as the lap before it left it and times each node's
# unmount.  chk_mxfs validates the authority ledger's page copies and control pages, not the
# records on them, so a release that never reached the platter passes it; tools/tauth_page_auth.py
# --holders counts every record that still names a holder, and on a volume every node has
# unmounted cleanly that must be none: a clean departure releases everything it holds, and a record
# left behind is imported by the next mount as a holder nobody can ask to let go.  chk_clean records
# that count (ledger_holders=) and passes; this step fails on it
# (D-CLEAN-UNMOUNT-OF-EVERY-NODE-LEAVES-EX-HOLDER-RECORDS-ON-THE-TCP-LEDGER is that count above 0).
#
# On MXFS_POOL_NODES (a '#@pool' lap queue's nodes), each mounted on /mnt/shared as the lap before
# this step left it:
#   follow    each node's kernel log is followed into a file on the node from the check's mark
#             (tests/lib/rig.sh kmsg_follow_start): the rig's prep loads mxfs with dyndbg=+p
#             (tests/setup/prep_node.sh), and a departure's per-page hand-off lines alone can carry
#             the 1 MiB ring past the mark before it is read
#   mounted   every node has the volume mounted (one mxfs mount on /mnt/shared); each node's device
#             is read from its own /proc/mounts, and the first node's is the one checked
#   unmount   the nodes unmount one at a time, the last listed first and the first last, each
#             umount timed on the node (UMOUNT rc= us=).  One of 30 s or more is a file operation
#             stalled past the release policy's limit and fails the check.  One still running
#             after 60 s is stuck: the node's D-state tasks and their stacks are taken while it is
#             still in flight, and the check fails and stops there, as it does for one that
#             returns an error -- nothing reads a volume a node may still write
#   checker   /src/mxfs/tools/chk_mxfs -v <dev> on the first node, the tree's build, as
#             tests/tooling/chk_clean.sh runs it: rc 0, its 'filesystem clean' line, no ERROR line
#             (rc 8, a journal slice left unreplayed, after every node's clean unmount is a failure)
#   census    python3 /src/mxfs/tools/tauth_page_auth.py <dev> --holders on the first node:
#             HOLDERS records=0
#   remount   (REMOUNT=1, and only when the checker found the volume clean: a mount replays the log
#             and rewrites metadata, so a condemned volume is left as the checker read it, as
#             chk_clean leaves it) the first node mounts the volume again, then each other in
#             order, each 'mount -t mxfs' timed (MOUNT rc= us=) and polled to 100 s, chk_clean's
#             remount cap: one that fails, takes 30 s or more, or is still running at 100 s (its
#             D-state stacks taken) fails the check.  The first mount imports what the census
#             found, and the followed log keeps what it made of each record (P-TAUTH-SETTLED-*,
#             P-TAUTH-IMPORT-*).  The nodes are then left mounted
#   log       each node's followed kernel log from the mark: no fault line (BUG, Oops, hung task,
#             blocked task, filesystem shut down, corruption) and no ledger anomaly (MX-DOUBLEGRANT,
#             P-TAUTH-RELEASE-STUCK, P-TAUTH-LOCAL-RELEASE-FAIL, P-TAUTH-FAILSTOP); P-TAUTH-GHOST,
#             P-TAUTH-SETTLED- and P-TAUTH-IMPORT-ACTIVE lines are counted and printed, not graded
# The module stays loaded with whatever parameters the lap ran.  Where the build has
# dl_reclaim_batch_stats it is printed on each node before the first unmount and after the last
# step (RCB0, RCB1): what each unmount's own inode reclaim staged.  Without the remount the nodes
# are left unmounted and the module loaded; the next lap's prep formats either way.
#
#   PASS   every unmount rc 0 in under 30 s; checker rc 0, 'filesystem clean', no ERROR line;
#          HOLDERS records=0; with REMOUNT=1 every mount rc 0 in under 30 s; no fault or anomaly line
#   FAIL   otherwise, naming what failed
#   ABORT  a node without the volume mounted, a checker or census that could not finish, or a
#          capture that did not complete (tests/lib/rig.sh): nothing about the volume was measured
#
# Bound (derived, 2 nodes): followers 2 x 30 (an ssh of 20 s and the mark's read-back) + mount
# table and parameter reads 2 x 20 + unmounts 2 x 75 (the node's own 60 s poll, the stacks, ssh) +
# checker 70 (chk_clean's whole row, format to verdict, runs inside its 60 s script timeout on these
# LUNs; ssh) + census 50 (tests/quiesce_remount_access.sh's 40 s for the same read; ssh) + kernel
# logs 2 x 30 + parameter reads after 2 x 20 + follower stops 2 x 20 = 510 s; REMOUNT=1 adds the
# mounts, 2 x 115 (the node's own 100 s poll, the stacks, ssh) = 740 s.  Each further node adds
# 245 s (360 with REMOUNT=1).  It holds nothing: the queue's pool hold covers its nodes.
#
# Usage (a line of a '#@pool' lap queue, after a lap that leaves its nodes mounted):
#        [REMOUNT=1] tests/pool_volume_check.sh <label>
# Exit: 0 PASS, 1 FAIL, 2 ABORT.
set -u
LABEL=${1:?label}
REMOUNT=${REMOUNT:-0}
[ -z "${GROUP:-}" ] || { echo "RESULT: ABORT label=$LABEL GROUP=$GROUP given: the nodes are the pool's (MXFS_POOL_NODES), never a group's"; exit 2; }
[ -n "${MXFS_POOL_NODES:-}" ] || { echo "RESULT: ABORT label=$LABEL no pool nodes: run it from a lap queue with '#@pool' (tests/lap_queue.sh)"; exit 2; }
cd "$(dirname "$0")/.." || exit 2
OUT=/mxfs/evidence/$(date -u +%Y%m%dT%H%M%SZ)_volcheck_$LABEL
mkdir -p "$OUT" || exit 2
. tests/lib/rig.sh
MNT=/mnt/shared
IFS=, read -r -a NODES <<<"$MXFS_POOL_NODES"
[ "${#NODES[@]}" -ge 1 ] && [ -n "${NODES[0]}" ] || { echo "RESULT: ABORT label=$LABEL the pool handed no node ($MXFS_POOL_NODES)"; exit 2; }
A=${NODES[0]}
MARK="VOLCHECK-$LABEL-$$"
KF=/root/volcheck.$LABEL.$$.kmsg
RCB=/sys/module/mxfs/parameters/dl_reclaim_batch_stats
echo "VOLCHECK start $(date -u +%FT%TZ) label=$LABEL pool=$MXFS_POOL_NODES remount=$REMOUNT out=$OUT"
failed=""

# follow: the mark, and every kernel log line after it, into a file on each node
for n in "${NODES[@]}"; do
    kmsg_follow_start "$n" "$MARK" "$KF"
done

# mounted: each node's mount, device, module and (where the build has it) the batch's counts
declare -A NDEV
for n in "${NODES[@]}"; do
    measure "$n" 20 "$OUT/before_$n.txt" '^MOUNTS=[0-9]+$' "the mount table and module on $n" \
        "echo SRCVERSION=\$(cat /sys/module/mxfs/srcversion 2>/dev/null); [ -r $RCB ] && echo \"RCB0 \$(cat $RCB)\"; awk '\$2==\"$MNT\" && \$3==\"mxfs\" {print \"DEV=\" \$1}' /proc/mounts; echo MOUNTS=\$(awk '\$2==\"$MNT\" && \$3==\"mxfs\"' /proc/mounts | wc -l)"
    m=$(grep -a '^MOUNTS=' "$OUT/before_$n.txt" | tail -1); m=${m#MOUNTS=}
    [ "$m" = 1 ] || { echo "RESULT: ABORT label=$LABEL $n has $m mxfs mount(s) on $MNT, not one: the lap before this step did not leave the volume mounted there evidence=$OUT"; exit 2; }
    d=$(grep -a '^DEV=' "$OUT/before_$n.txt" | head -1); d=${d#DEV=}
    case "$d" in /dev/*) ;; *) echo "RESULT: ABORT label=$LABEL no device under $MNT on $n ('$d') evidence=$OUT"; exit 2 ;; esac
    NDEV[$n]=$d
    echo "  $n: $(grep -a '^DEV=\|^SRCVERSION=\|^RCB0 ' "$OUT/before_$n.txt" | tr '\n' ' ')"
done
DEV=${NDEV[$A]}

# Run on a node whose umount or mount is still in flight: every D-state task and its stack
# (/proc/<pid>/stat and /stack only).  Pasted into the two texts below.  No single quote in it.
DSTACKS='for t in /proc/[0-9]*; do
        st=$(sed -n "s/^[0-9]* (.*) \([A-Z]\) .*/\1/p" $t/stat 2>/dev/null)
        [ "$st" = D ] || continue
        echo "DSTATE pid=${t#/proc/} comm=$(cat $t/comm 2>/dev/null)"
        sed "s/^/  /" $t/stack 2>/dev/null
    done'
# unmount: one node at a time, the last listed first.  Run on the node: $1 = mount point, $2 =
# scratch file.  The umount runs in the background and is polled, so a stuck one is reported
# (rc=stuck), with the stacks above, instead of holding this ssh.  No single quote in this text.
UMOUNTP='m=$1; f=$2; s=${EPOCHREALTIME/./}
grep -q " $m mxfs " /proc/mounts || { echo "UMOUNT rc=notmounted us=0 mounted_after=0"; exit 0; }
( umount "$m" 2>/dev/null; echo "$? ${EPOCHREALTIME/./}" > "$f" ) > /dev/null 2>&1 < /dev/null &
p=$!; i=0
while kill -0 $p 2>/dev/null && [ $i -lt 600 ]; do sleep 0.1; i=$((i + 1)); done
if kill -0 $p 2>/dev/null; then
    e=${EPOCHREALTIME/./}
    '"$DSTACKS"'
    echo "UMOUNT rc=stuck us=$((e - s)) mounted_after=1"; exit 0
fi
wait $p; read rc e < "$f"; rm -f "$f"
echo "UMOUNT rc=$rc us=$((e - s)) mounted_after=$(grep -c " $m mxfs " /proc/mounts)"'
# remount: the same on a mount.  $1 = device, $2 = mount point, $3 = scratch file.  A kernel-log mark
# (mxfs-volcheck: MOUNT-START / MOUNT-END) brackets the mount(8) call, so the node's kmsg splits the wall into
# what passed before the module's first line (exec, probing, the guest's own root disk) and the module's own work.
MOUNTP='d=$1; m=$2; f=$3; echo "mxfs-volcheck: MOUNT-START dev=$d" > /dev/kmsg 2>/dev/null; s=${EPOCHREALTIME/./}
( mount -t mxfs "$d" "$m" > "$f.out" 2>&1; r=$?; echo "mxfs-volcheck: MOUNT-END rc=$r" > /dev/kmsg 2>/dev/null; echo "$r ${EPOCHREALTIME/./}" > "$f" ) > /dev/null 2>&1 < /dev/null &
p=$!; i=0
while kill -0 $p 2>/dev/null && [ $i -lt 1000 ]; do sleep 0.1; i=$((i + 1)); done
if kill -0 $p 2>/dev/null; then
    e=${EPOCHREALTIME/./}
    '"$DSTACKS"'
    echo "MOUNT rc=stuck us=$((e - s)) mounted=0"; exit 0
fi
wait $p; read rc e < "$f"; head -3 "$f.out" 2>/dev/null; rm -f "$f" "$f.out"
echo "MOUNT rc=$rc us=$((e - s)) mounted=$(grep -c " $m mxfs " /proc/mounts)"'
# Under tests/with_host_load.sh LOAD=1 the host load starts here, at the unmounts and remounts this
# check times, never before its prep (whose preflight refuses a saturated host).  VOLCHECK_LOAD_SETTLE_S
# (default 15) lets the load reach saturation before the first unmount.  Unwrapped, nothing happens.
if [ -n "${HOSTLOAD_START_MARK:-}" ]; then
    . tests/lib/host_load_lock.sh
    if hll_start_mark "pool_volume_check $LABEL"; then
        sleep "${VOLCHECK_LOAD_SETTLE_S:-15}"
    fi
fi
stopped=""
for (( i = ${#NODES[@]} - 1; i >= 0; i-- )); do
    n=${NODES[$i]}
    measure "$n" 75 "$OUT/umount_$n.txt" '^UMOUNT rc=[a-z0-9]+ us=[0-9]+ mounted_after=[0-9]+$' "the unmount on $n" \
        "bash -c '$UMOUNTP' u $MNT /root/volcheck.$LABEL.$$.umount"
    r=$(grep -a '^UMOUNT rc=' "$OUT/umount_$n.txt" | tail -1)
    echo "  unmount $n: $r"
    rc=$(echo "$r" | sed -n 's/^UMOUNT rc=\([a-z0-9]*\) .*/\1/p')
    us=$(echo "$r" | sed -n 's/.* us=\([0-9]*\) .*/\1/p')
    ma=$(echo "$r" | sed -n 's/.* mounted_after=\([0-9]*\)$/\1/p')
    case "$rc" in
        0)
            [ "$us" -lt 30000000 ] || failed="$failed unmount on $n took $((us / 1000)) ms (a file operation stalled past 30 s);"
            [ "$ma" = 0 ] || { failed="$failed $n still lists the mount after umount returned 0;"; stopped=$n; break; } ;;
        stuck)
            failed="$failed unmount on $n still running after 60 s (stuck; its D-state stacks in $OUT/umount_$n.txt);"; stopped=$n; break ;;
        *)
            failed="$failed unmount on $n returned rc=$rc;"; stopped=$n; break ;;
    esac
done

if [ -n "$stopped" ]; then
    echo "  checker, census and remount NOT run: $stopped did not unmount, so the volume may still be written"
else
    # checker: the tree's chk_mxfs, -v, on the first node; capped on the node at 60 s
    measure "$A" 70 "$OUT/chk.txt" '^CHK_RC=[0-9]+$' "chk_mxfs on $A" \
        "[ -x /src/mxfs/tools/chk_mxfs ] || { echo 'no /src/mxfs/tools/chk_mxfs on this node' >&2; exit 3; }; s=\$(date +%s%N); timeout 60 /src/mxfs/tools/chk_mxfs -v $DEV 2>&1; rc=\$?; e=\$(date +%s%N); echo CHK_MS=\$(( (e - s) / 1000000 )); echo CHK_RC=\$rc"
    crc=$(grep -a '^CHK_RC=' "$OUT/chk.txt" | tail -1); crc=${crc#CHK_RC=}
    count_file_into cerr "$OUT/chk.txt" '^  ERROR: '
    count_file_into cclean "$OUT/chk.txt" '^chk_mxfs: filesystem clean$'
    echo "  checker on $A: rc=$crc error_lines=$cerr clean_line=$cclean $(grep -a '^CHK_MS=' "$OUT/chk.txt" | tail -1) $(grep -a '^chk_mxfs: ' "$OUT/chk.txt" | tail -1)"
    [ "$crc" != 124 ] || { echo "RESULT: ABORT label=$LABEL chk_mxfs did not finish inside 60 s on $A: the volume was not checked evidence=$OUT"; exit 2; }
    condemned=0
    if [ "$crc" = 8 ]; then
        failed="$failed chk_mxfs rc=8: a journal slice left unreplayed after every node's clean unmount;"; condemned=1
    elif [ "$crc" != 0 ] || [ "$cerr" != 0 ] || [ "$cclean" != 1 ]; then
        failed="$failed chk_mxfs rc=$crc error_lines=$cerr: $(grep -a '^  ERROR: ' "$OUT/chk.txt" | head -3 | tr '\n' ' ' | cut -c1-240);"; condemned=1
    fi
    # census: every ledger record that still names a holder, and the pages' authority
    measure "$A" 50 "$OUT/census.txt" '^HOLDERS records=[0-9]+ ' "the ledger holder census on $A" \
        "[ -r /src/mxfs/tools/tauth_page_auth.py ] || { echo 'no /src/mxfs/tools/tauth_page_auth.py on this node' >&2; exit 3; }; timeout 40 python3 /src/mxfs/tools/tauth_page_auth.py $DEV --holders --limit 200"
    h=$(grep -a '^HOLDERS records=' "$OUT/census.txt" | tail -1)
    echo "  census on $A: $h"
    hr=$(echo "$h" | sed -n 's/^HOLDERS records=\([0-9]*\) .*/\1/p')
    [ "$hr" = 0 ] || failed="$failed ledger census: $hr record(s) still name a holder after every node's clean unmount (first: $(grep -a '^holder ' "$OUT/census.txt" | head -1 | cut -c1-200));"
    # remount: the first node, then each other in order, unless the checker condemned the volume
    if [ "$REMOUNT" = 1 ] && [ "$condemned" = 1 ]; then
        echo "  remount NOT run: the checker condemned the volume, and a mount would replay the log and rewrite what it read"
    elif [ "$REMOUNT" = 1 ]; then
        for n in "${NODES[@]}"; do
            measure "$n" 115 "$OUT/mount_$n.txt" '^MOUNT rc=[a-z0-9]+ us=[0-9]+ mounted=[0-9]+$' "the remount on $n" \
                "bash -c '$MOUNTP' m ${NDEV[$n]} $MNT /root/volcheck.$LABEL.$$.mount"
            r=$(grep -a '^MOUNT rc=' "$OUT/mount_$n.txt" | tail -1)
            echo "  remount $n: $r"
            mrc=$(echo "$r" | sed -n 's/^MOUNT rc=\([a-z0-9]*\) .*/\1/p')
            mus=$(echo "$r" | sed -n 's/.* us=\([0-9]*\) .*/\1/p')
            mm=$(echo "$r" | sed -n 's/.* mounted=\([0-9]*\)$/\1/p')
            if [ "$mrc" = stuck ]; then
                failed="$failed remount on $n still running after 100 s (stuck; its D-state stacks in $OUT/mount_$n.txt);"
                break
            elif [ "$mrc" != 0 ] || [ "$mm" != 1 ]; then
                failed="$failed remount on $n rc=$mrc mounted=$mm ($(grep -av '^MOUNT rc=' "$OUT/mount_$n.txt" | head -2 | tr '\n' ' ' | cut -c1-160));"
                break
            fi
            [ "$mus" -lt 30000000 ] || failed="$failed remount on $n took $((mus / 1000)) ms (stalled past 30 s);"
        done
    fi
fi

# log: each node's followed kernel log from the mark, the batch's counts, the follower stopped
for n in "${NODES[@]}"; do
    window_into "$OUT/kmsg_$n.txt" "$n" 30 "$MARK" "$KF"
    measure "$n" 20 "$OUT/after_$n.txt" '^MOUNTS=[0-9]+$' "the module on $n after the check" \
        "echo SRCVERSION=\$(cat /sys/module/mxfs/srcversion 2>/dev/null); [ -r $RCB ] && echo \"RCB1 \$(cat $RCB)\"; echo MOUNTS=\$(awk '\$2==\"$MNT\" && \$3==\"mxfs\"' /proc/mounts | wc -l)"
    r=$(grep -a '^RCB1 ' "$OUT/after_$n.txt"); [ -n "$r" ] && echo "  $n $r"
    rs 20 "$n" "kill \$(cat $KF.pid) 2>/dev/null; rm -f $KF $KF.pid" > /dev/null
done
fault=$(grep -ah 'BUG:\|Oops\|hung_task\|blocked for more than\|Shutting down filesystem\|Corruption' "$OUT"/kmsg_*.txt | head -3)
anom=$(grep -ah 'MX-DOUBLEGRANT\|P-TAUTH-RELEASE-STUCK\|P-TAUTH-LOCAL-RELEASE-FAIL\|P-TAUTH-FAILSTOP' "$OUT"/kmsg_*.txt | head -3)
for n in "${NODES[@]}"; do
    count_file_into ghosts "$OUT/kmsg_$n.txt" 'P-TAUTH-GHOST'
    count_file_into settled "$OUT/kmsg_$n.txt" 'P-TAUTH-SETTLED-'
    count_file_into imported "$OUT/kmsg_$n.txt" 'P-TAUTH-IMPORT-ACTIVE'
    echo "  $n kernel log: ghost_lines=$ghosts settled_lines=$settled import_active_lines=$imported $(grep -a 'P-RELALL-WALL' "$OUT/kmsg_$n.txt" | tail -1 | grep -o 'released=[0-9]* ms=[0-9]* local=[0-9]*')"
done
[ -z "$fault" ] || failed="$failed fault line: $(echo "$fault" | tr '\n' ' ' | cut -c1-200);"
[ -z "$anom" ] || failed="$failed ledger anomaly: $(echo "$anom" | tr '\n' ' ' | cut -c1-200);"
if [ -n "$failed" ]; then
    echo "RESULT: FAIL label=$LABEL dev=$DEV:$failed evidence=$OUT"
    exit 1
fi
echo "RESULT: PASS label=$LABEL dev=$DEV unmounts=${#NODES[@]} chk=clean holders=0 remount=$REMOUNT evidence=$OUT"
exit 0
