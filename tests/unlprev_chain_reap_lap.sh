#!/bin/bash
# unlprev_chain_reap_lap.sh -- one lap of D-PHYSICAL-PAIR-HOST-LOST-SECONDS-INTO-A-CLEAN-MXFS-UNMOUNT
# (H-HL1), on a prepared TCP rig of two or more nodes (both named nodes mounted at /mnt/shared:
# `./run.sh <config> --group <g> prep_cluster` first).
#
# pve1 panicked on a double fault at the bottom of a recursion through mxfs_unlprev_rele (pstore
# Oops#1: mxfs_reap_worker -> xfs_irele -> ... -> xfs_inactive_ifree -> mxfs_unlprev_rele ->
# xfs_irele -> ... repeated dozens of times).  A free takes a reference on its unlinked predecessor
# and releases it after the free commits; when that is the predecessor's last reference and the
# predecessor is unlinked, the release inactivates and frees it nested inside the first free, and
# its free does the same to its own predecessor, once per member of the AGI bucket's chain.  On a
# clustered mount every inode a node unlinks in an AG goes into that node's slot bucket
# (xfs/libxfs/xfs_inode_util.c xfs_iunlink_pick_bucket: m_mxfs_node_slot % 64, not agino % 64),
# so the chain is every file the lap unlinks in the AG, N for one directory's files.  The
# workqueue hand-off (unlprev_rele_defer=1) avoids the nesting except where the queue is refused
# (put_super's arm gate, no memory); this lap refuses it everywhere (unlprev_rele_defer=0), as the
# record's A/B rule says, and sets unlprev_rele_iter (UNLPREV_ITER) on both nodes: 0 releases inline
# as before (the control), 1 puts a release nested inside a task's outermost inline release on that
# task's own drain, released afterwards in a loop (the fix).
#
# The shape (the zombie chain pve1's reaper walked): A creates N files in a fresh directory, B opens
# every one and holds it, A unlinks them oldest first (each inactivation on A meets B's open mark,
# P87-OPEN-DEFER, and leaves an entry on A's reap list; XFS inserts at the bucket head, so the first
# unlinked is each bucket chain's tail), then B closes them all.  A's reap worker (its 30 s retry)
# then frees its entries in the order they were added, tail first: each free's predecessor is the
# next newer member of the same bucket, a zombie nothing else references, so in the control one
# reap entry frees its whole bucket chain recursively (chain length N: lapq_uch1's F256 counted 255
# last-reference releases, and its C256 overflowed a 16 KiB stack ten frees deep).  The lap waits
# until both nodes' release counters have been still for STABLE_S, at most REAP_WAIT_S.
#
# Per node it reads the module's own instrument, reset on both nodes before the lap:
# unlprev_inline_stack_min (least kernel stack left at an inline predecessor release, bytes),
# unlprev_inline_deep (inline releases with under 8 KiB left), unlprev_rele_inline_last (inline
# releases that dropped an unlinked predecessor's last reference), unlprev_rele_iter_queued
# (releases put on a drain instead of nested), unlprev_rele_deferred / _deferred_last (the
# workqueue's, which must stay 0 here).
#
#   RESULT: NESTED     UNLPREV_ITER=0 and a last-reference inline release was seen (inline_last >= 1
#                      on some node): the recursion's frame; its depth is read from stack_min and deep
#   RESULT: FLAT       UNLPREV_ITER=1, iter_queued >= 1 (a release that would have nested was put on
#                      a drain) and inline_deep = 0 on both nodes
#   RESULT: DEEP-FIX   UNLPREV_ITER=1 and inline_deep >= 1: the fix still nested
#   RESULT: UNEXPOSED  no last-reference inline release and nothing queued on either node: the chain
#                      never formed, so nothing was measured
#   RESULT: LOST       a node stopped answering ssh, or its kernel log holds a stack overflow,
#                      double fault, BUG or Oops, after the mark (the control's expected failure mode
#                      when the chain is deep enough: pve1's panic)
#   RESULT: ABORT ...  a node not mounted, a module without the switches, a knob that did not read
#                      back, the holder not holding every file, or a phase that failed
# Also printed, not graded: the lap's distinct inode chunks (ino >> 6) and the largest per-bucket
# count (ino % 64) of its files -- which bounds a chain only on a mount that hashes by agino, NOT on
# a clustered MXFS mount (slot buckets, above), so it is not the chain length; P-UNLPREV-INLINE-DEEP lines
# and their least left=; 'xfs_ifree returned error' and shutdown lines (any is a failure of its own).
#
# Usage: UNLPREV_ITER=0|1 tests/unlprev_chain_reap_lap.sh <node-A> <node-B> [N]   (default N 768)
# Env:   REAP_WAIT_S (150), STABLE_S (40)
# Bound, derived: N creates and N unlinks in one directory (~15 ms each on this rig, each unlink
# also meeting B's open mark: ~25-60 s at 768), B's opens and closes (~2 s), A's reap retry
# (<= 30 s) and the frees (~10 ms each: ~8 s), the stability wait (40 s), about twenty ssh calls
# bounded at 25-240 s that return in about a second: ~120-160 s typical at 768, REAP_WAIT_S caps
# the reap wait; a queue line bounds it by N (/mxfs/evidence/lapq_uch1.queue).
# Evidence: /mxfs/evidence/unlprev_chain/<UTC stamp>_<A>/
# Exit: 0 FLAT, 1 NESTED, 3 UNEXPOSED, 4 DEEP-FIX, 5 LOST, 2 ABORT.
set -u
REPO=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
SSH="$REPO/tools/mxfs_sshpass.sh"
A=${1:?node A}
B=${2:?node B}
N=${3:-768}
ITER=${UNLPREV_ITER:?UNLPREV_ITER=0 or 1}
REAP_WAIT_S=${REAP_WAIT_S:-150}
# longer than one reap retry (MXFS_REAP_RETRY_MS, 30 s): a reap that frees its entries over two
# retries must not end the wait in the gap between them
STABLE_S=${STABLE_S:-40}
MNT=/mnt/shared
T=$(printf '%04x' $((RANDOM & 0xffff)))
D="$MNT/uch$T"
HOLD="/root/uch$T"
MARK="UCHLAP-MARK-$(date -u +%Y%m%dT%H%M%SZ)-$T"
OUT="/mxfs/evidence/unlprev_chain/$(date -u +%Y%m%dT%H%M%SZ)_$A"
mkdir -p "$OUT" || { echo "RESULT: ABORT no evidence directory"; exit 2; }
P="/sys/module/mxfs/parameters"
CTR="unlprev_inline_stack_min unlprev_inline_deep unlprev_rele_inline_last unlprev_rele_iter_queued unlprev_rele_deferred unlprev_rele_deferred_last"

on() {  # <host> <timeout> <cmd>
    timeout "$2" "$SSH" "$1" "$3" </dev/null 2>/dev/null | grep -avE '^Warning:|^Unauthorized|^If you'
    return "${PIPESTATUS[0]}"
}
ctrs() {  # <host> -> the six counters in CTR order
    on "$1" 25 "cd $P && echo \$(cat $CTR 2>/dev/null)"
}
cleanup() {
    on "$B" 25 "touch $HOLD.go; sleep 1; rm -f $HOLD.go $HOLD.held $HOLD.py" >/dev/null
    on "$A" 60 "rm -rf $D" >/dev/null
    for h in "$A" "$B"; do
        # the module's defaults, so the next lap on these nodes does not run this one's arm
        on "$h" 25 "echo 1 > $P/unlprev_rele_defer; echo 1 > $P/unlprev_rele_iter" >/dev/null
    done
}
abort() { cleanup; echo "RESULT: ABORT $* evidence=$OUT"; exit 2; }

for h in "$A" "$B"; do
    [ "$(on "$h" 25 "grep -c ' $MNT mxfs ' /proc/mounts")" = 1 ] || abort "$h has no mxfs mount on $MNT"
done
VA=$(on "$A" 25 "cat /sys/module/mxfs/srcversion")
VB=$(on "$B" 25 "cat /sys/module/mxfs/srcversion")
for h in "$A" "$B"; do
    on "$h" 25 "cd $P && echo 0 > unlprev_rele_defer && echo $ITER > unlprev_rele_iter && echo 2147483647 > unlprev_inline_stack_min && for c in unlprev_inline_deep unlprev_rele_inline_last unlprev_rele_iter_queued unlprev_rele_deferred unlprev_rele_deferred_last; do echo 0 > \$c; done" >/dev/null \
        || abort "could not set the unlprev switches on $h (srcversion $(on "$h" 25 "cat /sys/module/mxfs/srcversion"))"
    kn=$(on "$h" 25 "cd $P && echo \$(cat unlprev_rele_defer unlprev_rele_iter) \$(cat $CTR)")
    [ "$kn" = "0 $ITER 2147483647 0 0 0 0 0" ] || abort "the unlprev knobs on $h read back '$kn'"
    echo "UCH_KNOBS host=$h defer_iter_ctrs=[$kn]" | tee -a "$OUT/knobs.txt"
    # every inactivation's entry, any path (xfs/xfs_inode.c mxfs_inactive_stack_note): reset here,
    # read after the frees; 'absent' on a module without them
    on "$h" 25 "cd $P && if [ -w inactive_stack_min ]; then echo 2147483647 > inactive_stack_min; echo 0 > inactive_deep; echo UCH_INACTIVE_RESET ok; else echo UCH_INACTIVE_RESET absent; fi" | tee -a "$OUT/knobs.txt"
done
echo "UCH_DEV A=$A B=$B srcversion_a=$VA srcversion_b=$VB iter=$ITER n=$N dir=$D tag=$T" | tee "$OUT/dev.txt"
for h in "$A" "$B"; do
    on "$h" 25 "echo '$MARK' > /dev/kmsg" >/dev/null || abort "could not write the kernel-log mark on $h"
done

# A creates the files and lists their inode numbers
cr=$(on "$A" 120 "mkdir $D && cd $D || exit 9
for i in \$(seq 1 $N); do : > f\$(printf %05d \$i) || exit 3; done
ls -i | awk '{print \$1}' > /tmp/uch$T.inos; echo CREATE_OK n=\$(wc -l < /tmp/uch$T.inos)
awk '{c[int(\$1/64)]++; b[\$1%64]++} END {n=0; for (k in c) n++; m=0; for (k in b) if (b[k]>m) m=b[k]; print \"CHUNKS=\" n \" BUCKET_MAX=\" m}' /tmp/uch$T.inos; rm -f /tmp/uch$T.inos")
crc=$?
echo "$cr" > "$OUT/create.txt"
[ "$crc" = 0 ] && grep -q "CREATE_OK n=$N" <<<"$cr" || abort "A's creates failed rc=$crc: $(tr '\n' ' ' <<<"$cr")"
chunks=$(grep -ao 'CHUNKS=[0-9]*' <<<"$cr" | cut -d= -f2)
bmax=$(grep -ao 'BUCKET_MAX=[0-9]*' <<<"$cr" | cut -d= -f2)

# B opens every file and holds it until $HOLD.go appears, then closes them oldest first
on "$B" 25 "cat > $HOLD.py <<'PYEOF'
import os, resource, sys, time
d, n, hold = sys.argv[1], int(sys.argv[2]), sys.argv[3]
soft, hard = resource.getrlimit(resource.RLIMIT_NOFILE)
if hard != resource.RLIM_INFINITY and hard < n + 64:
    open(hold + '.held', 'w').write('NOFILE hard=%d\n' % hard)
    sys.exit(4)
resource.setrlimit(resource.RLIMIT_NOFILE, (n + 64 if hard == resource.RLIM_INFINITY else hard, hard))
fds = []
for i in range(1, n + 1):
    fds.append(os.open('%s/f%05d' % (d, i), os.O_RDONLY))
open(hold + '.held', 'w').write('HELD %d\n' % len(fds))
t0 = time.time()
while not os.path.exists(hold + '.go') and time.time() - t0 < 300:
    time.sleep(0.2)
for fd in fds:
    os.close(fd)
open(hold + '.held', 'a').write('CLOSED %d\n' % len(fds))
PYEOF
setsid nohup timeout 330 python3 $HOLD.py $D $N $HOLD > $HOLD.out 2>&1 < /dev/null & echo STARTED" | grep -q STARTED \
    || abort "could not start the holder on $B"
held=""
for i in $(seq 1 60); do
    held=$(on "$B" 25 "cat $HOLD.held 2>/dev/null")
    grep -q '^HELD\|^NOFILE' <<<"$held" && break
    sleep 1
done
grep -q "^HELD $N\$" <<<"$held" || abort "the holder on $B did not hold all $N files: '$(tr '\n' ' ' <<<"$held")'"

# A unlinks them oldest first: each inactivation meets B's open mark and is deferred
ul=$(on "$A" 240 "cd $D || exit 9
for i in \$(seq 1 $N); do rm -f f\$(printf %05d \$i) || exit 4; done
echo UNLINK_OK left=\$(ls -f | grep -c '^f')")
ulrc=$?
echo "$ul" > "$OUT/unlink.txt"
[ "$ulrc" = 0 ] && grep -q 'UNLINK_OK left=0' <<<"$ul" || abort "A's unlinks failed rc=$ulrc: $(tr '\n' ' ' <<<"$ul")"

# B closes them all; A's reap worker then frees its entries
on "$B" 25 "touch $HOLD.go" >/dev/null
closed=""
for i in $(seq 1 30); do
    closed=$(on "$B" 25 "grep CLOSED $HOLD.held 2>/dev/null")
    [ -n "$closed" ] && break
    sleep 1
done
grep -q "^CLOSED $N\$" <<<"$closed" || abort "the holder on $B did not close its files: '$closed'"
t_close=$(date +%s)

# wait for the frees: both nodes' counters still for STABLE_S after the first change
last=""; still=0; lost=""
while [ $(( $(date +%s) - t_close )) -lt "$REAP_WAIT_S" ]; do
    sleep 5
    ca=$(ctrs "$A") || { lost="$A"; break; }
    cb=$(ctrs "$B") || { lost="$B"; break; }
    [ -n "$ca" ] || { lost="$A"; break; }
    [ -n "$cb" ] || { lost="$B"; break; }
    now="$ca | $cb"
    echo "$(( $(date +%s) - t_close )) A=[$ca] B=[$cb]" >> "$OUT/poll.txt"
    if [ "$now" = "$last" ] && [ "$now" != "2147483647 0 0 0 0 0 | 2147483647 0 0 0 0 0" ]; then
        still=$((still + 5))
        [ "$still" -ge "$STABLE_S" ] && break
    else
        still=0
    fi
    last="$now"
done
waited=$(( $(date +%s) - t_close ))

for h in "$A" "$B"; do
    on "$h" 40 "dmesg | sed -n \"/$MARK/,\\\$p\"" > "$OUT/dmesg_$h.txt" || [ -n "$lost" ] || lost="$h"
    # a node that panicked and came back up has a fresh ring without the mark
    grep -aq "$MARK" "$OUT/dmesg_$h.txt" || [ -n "$lost" ] || lost="$h(mark-gone)"
done
# a lost node's own kernel log cannot be read over ssh: keep what its VM still shows (console
# screenshot, every vCPU's registers) before the cleanup's ssh calls give a panic timer time to run
vmcap=""
if [ -n "$lost" ]; then
    MEMDUMP=0 "$REPO/tools/vm_lost_capture.sh" "${lost%%(*}" "$OUT" > "$OUT/vm_lost_capture.txt" 2>&1
    vmcap=$(grep -a 'VM_LOST_CAPTURE' "$OUT/vm_lost_capture.txt" | tail -1 | cut -c1-200)
fi
worse=0; deeplines=0; deepmin=""; ifree_err=0; shut=0
for h in "$A" "$B"; do
    f="$OUT/dmesg_$h.txt"
    worse=$(( worse + $(grep -acE 'stack guard page|kernel stack overflow|double fault|BUG:|Oops|hung_task|blocked for more than|Corruption of in-memory' "$f") ))
    deeplines=$(( deeplines + $(grep -ac 'P-UNLPREV-INLINE-DEEP' "$f") ))
    ifree_err=$(( ifree_err + $(grep -ac 'xfs_ifree returned error' "$f") ))
    shut=$(( shut + $(grep -acE 'Shutting down filesystem|P131-SELF-FENCE|P-WITHDRAW' "$f") ))
    m=$(grep -a 'P-UNLPREV-INLINE-DEEP' "$f" | grep -ao 'left=[0-9]*' | cut -d= -f2 | sort -n | head -1)
    [ -n "$m" ] && { [ -z "$deepmin" ] || [ "$m" -lt "$deepmin" ]; } && deepmin=$m
done
cleanup
[ -n "$lost" ] || [ "$worse" -gt 0 ] && {
    echo "UCH_LAP iter=$ITER n=$N chunks=$chunks bucket_max=$bmax lost=${lost:-none} worse_lines=$worse deep_lines=$deeplines deep_left_min=${deepmin:--} waited=$waited ifree_err=$ifree_err shutdown_lines=$shut" | tee "$OUT/lap.txt"
    [ -n "$vmcap" ] && echo "$vmcap"
    echo "RESULT: LOST srcversion=$VA iter=$ITER n=$N lost=${lost:-none} worse_lines=$worse evidence=$OUT"
    exit 5
}
read -r a_min a_deep a_last a_q a_def a_defl <<<"$ca"
read -r b_min b_deep b_last b_q b_def b_defl <<<"$cb"
deep=$((a_deep + b_deep)); lastn=$((a_last + b_last)); qn=$((a_q + b_q))
smin=$a_min; [ "$b_min" -lt "$smin" ] && smin=$b_min
# the depth of every inactivation, whatever path started it: printed, not graded
read -r ia_min ia_deep <<<"$(on "$A" 25 "cd $P && cat inactive_stack_min inactive_deep 2>/dev/null | tr '\n' ' '")"
read -r ib_min ib_deep <<<"$(on "$B" 25 "cd $P && cat inactive_stack_min inactive_deep 2>/dev/null | tr '\n' ' '")"
echo "UCH_INACTIVE A=[stack_min=${ia_min:-absent} deep=${ia_deep:-absent}] B=[stack_min=${ib_min:-absent} deep=${ib_deep:-absent}]" | tee -a "$OUT/lap.txt"
if [ "$ITER" = 1 ] && [ "$deep" -gt 0 ]; then
    verdict=DEEP-FIX; rc=4
elif [ "$ITER" = 1 ] && [ "$qn" -gt 0 ]; then
    verdict=FLAT; rc=0
elif [ "$ITER" = 0 ] && [ "$lastn" -gt 0 ]; then
    verdict=NESTED; rc=1
else
    verdict=UNEXPOSED; rc=3
fi
echo "UCH_LAP iter=$ITER n=$N chunks=$chunks bucket_max=$bmax A=[min=$a_min deep=$a_deep last=$a_last queued=$a_q deferred=$a_def deferred_last=$a_defl] B=[min=$b_min deep=$b_deep last=$b_last queued=$b_q deferred=$b_def deferred_last=$b_defl] deep_lines=$deeplines deep_left_min=${deepmin:--} waited=$waited ifree_err=$ifree_err shutdown_lines=$shut worse_lines=$worse" | tee -a "$OUT/lap.txt"
echo "RESULT: $verdict srcversion=$VA iter=$ITER n=$N stack_min=$smin deep=$deep inline_last=$lastn iter_queued=$qn inactive_min=${ia_min:-absent}/${ib_min:-absent} inactive_deep=${ia_deep:-absent}/${ib_deep:-absent} bucket_max=$bmax ifree_err=$ifree_err shutdown_lines=$shut evidence=$OUT"
exit "$rc"
