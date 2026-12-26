#!/bin/bash
# tree_walk_stacks_lap.sh -- where the benchmark's kernel-tree count and rm spend their time, on the
# real tree.
#
# The 0.90.134 comparison benchmark's tree-untar-rm extracts linux-6.8 (83,411 files, ~5,000
# directories) on each node into its own directory under one parent, then each node counts the
# other's tree (find -type f, 90 s bound) and removes its own (rm -rf).  After the create fixes of
# 0.90.135 untar and rm finish inside the benchmark's bounds but one cross-node count does not, and
# a synthetic 180-directory walk (tests/create_concurrent_stacks.sh DIRS=180) predicts ~25 s for the
# whole tree at ~5 ms a directory.  This lap measures the real tree and samples the walking and
# removing tasks' kernel stacks every 5 ms, so the frames the time goes to are counted:
#
#   untar   both nodes extract the tarball at once (timed, not sampled), each extract watched once a
#           second for progress (tar's rchar in /proc/<pid>/io): tar is one thread, so the longest
#           run of seconds in which it read nothing bounds the longest single file operation it
#           waited on (NOPROG max_s=, and how many runs reached 5 s and 30 s)
#   sync    both nodes sync at once right after the untar, timed: what the record's stall was (a
#           sync after a killed extract that did not return in 120 s)
#   count   each node in turn counts the OTHER node's tree (sampled), its caches dropped first: the
#           drop (sync, then echo 3 > drop_caches) timed and capped at 150 s on its own, with the
#           kernel's inode count before and after (DROP rc= us= inodes_before= inodes_after=)
#           and the module's dl_reclaim_batch_stats before and after it (RCB0, RCB1; absent on a
#           build without them).  Meanwhile the other node stats a fixed sample of the dropping
#           node's tree, every 16th regular file of the tarball's listing, once each, timed one
#           by one (PEERPROBE n= err= max_us= over1s= over5s= over30s= us=): what a peer's
#           first access to those files waits while their holder drops its caches and walks
#   rm      both nodes remove their own tree at once (sampled)
#
# D-2NETMESH-CONCURRENT-UNTAR-UNDER-SHARED-PARENT-OVER-450S-VS-XFS-9S-0-90-132 is rated stability for
# that sync: a run of 30 s or more with no extract progress, or a sync that fails or takes 30 s or
# more, is a file operation stalled past the release policy's 30 s limit and fails the lap.  So is
# a drop of caches that fails or takes 30 s or more: the benchmark's step ran the drop with the sync.
# So is a peer probe's stat of 30 s or more; a stat that fails (err= above 0: a file of the other
# node's whole extract that this node could not stat) fails the lap as well.
#
# The tarball is the benchmark's (/home/steve/cmpbench/linux-6.8.tar.zst), copied to each node's
# /dev/shm first as bench/cmpbench/wl/tree.sh does.
# Its two nodes are the VM pool's: a lap queue with '#@pool 2' (tests/lap_queue.sh) takes them for
# its life and hands them over in MXFS_POOL_NODES (the first is A, the second B), and the prep runs
# on them as run.sh --pool does.  A group of this script's own could name VMs another run holds, so
# GROUP is refused.
# KNOBS="name=value ..." writes mxfs module parameters on both nodes after the prep (read back).
# RM_BOUND_S=<s> bounds the rm step (default 450) and kills rm when it runs out; see the rm step.
#
#   PASS   every step finished inside the benchmark's bound (untar 450 s, count 90 s, rm 450 s),
#          each count equals the tarball's file count, no extract stalled 30 s, each sync and each
#          drop of caches returned rc 0 in under 30 s, no fault line in either kernel log
#   FAIL   otherwise, naming what failed (a step past its bound is a failure)
#   ABORT  the VMs could not be held, the pair could not be formed, or a knob did not read back
#
# Bound (derived): prep 37-84 s + tarball copies 2 x 60 + untar 480 (the extract's 450 plus the
# watcher's last second and ssh) + sync 170 (its own 150 s cap) + counts 2 x 340 + rm 450 + kernel
# logs 2 x 30 = 2044 s (each count step 340: the drop's own 150 s cap, find's 90, the sampler's
# tallies up to 80 and ssh; the peer probe runs inside it, capped at 330 s too), + ~15 s for the
# per-node steps not itemized (marks, knobs, parameter reads, the base directory) + ~10 s for the
# probe's list (a second listing of the tarball, copied to both nodes) = ~2070 s.  The pool's take
# comes before the queue's first line; the lap holds nothing itself (it took 15 s for its own hold
# when it ran on a group).
#
# Usage (from a '#@pool 2' lap queue): [CONFIG=2/net/mesh/direct4k] [KNOBS="..."]
#        tests/tree_walk_stacks_lap.sh <label>
# Exit: 0 PASS, 1 FAIL, 2 ABORT.  Leaves the pair mounted.
set -u
LABEL=${1:?label}
CONFIG=${CONFIG:-2/net/mesh/direct4k}
[ -z "${GROUP:-}" ] || { echo "LAP tree_walk ABORT: GROUP=$GROUP given: the nodes are the pool's (MXFS_POOL_NODES), never a group's"; exit 2; }
[ -n "${MXFS_POOL_NODES:-}" ] || { echo "LAP tree_walk ABORT: no pool nodes: run it from a lap queue with '#@pool 2' (tests/lap_queue.sh)"; exit 2; }
SRC_TAR=/home/steve/cmpbench/linux-6.8.tar.zst
NODE_TAR=/dev/shm/treewalk_linux.tar.zst
cd "$(dirname "$0")/.." || exit 2
SSH=tools/mxfs_sshpass.sh
. tools/mxfs_lab.sh
. tests/lib/rig.sh
. tests/lib/runlock.sh
IFS=, read -r A B extra <<<"$MXFS_POOL_NODES"
[ -n "${A:-}" ] && [ -n "${B:-}" ] && [ -z "${extra:-}" ] || { echo "LAP tree_walk ABORT: the pool handed [$MXFS_POOL_NODES], not two nodes"; exit 2; }
export MXFS_NODE_LIST="$A,$B"
MNT=/mnt/shared
OUT=/mxfs/evidence/$(date -u +%Y%m%dT%H%M%SZ)_treewalk_$LABEL
mkdir -p "$OUT"
FILES=$(tar --zstd -tvf "$SRC_TAR" | grep -c '^-')
# the peer probe's sample: every 16th regular file, by its path in the tarball
tar --zstd -tvf "$SRC_TAR" | awk '/^-/ { n++; if (n % 16 == 0) print $NF }' > "$OUT/peer_paths.txt"
PLIST=/root/treewalk.plist.$LABEL.$$
echo "LAP tree_walk start $(date -u +%FT%TZ) label=$LABEL at=$CONFIG pool=$MXFS_POOL_NODES A=$A B=$B files=$FILES knobs='${KNOBS:-}' rm_bound=${RM_BOUND_S:-450} out=$OUT"
t0=$SECONDS
MXFS_FORCE_PREP=1 ./run.sh "$CONFIG" --pool prep_cluster < /dev/null > "$OUT/prep.log" 2>&1 \
    || { echo "LAP tree_walk ABORT: prep_cluster failed: $(tail -2 "$OUT/prep.log" | tr '\n' ' ' | cut -c1-240)"; exit 2; }
echo "  prep_cluster rc=0 in $((SECONDS - t0)) s"
MARK="TREEWALK-$LABEL-$$"
KL=/root/treewalk.$LABEL.$$.kmsg
for n in "$A" "$B"; do
    timeout 60 "$SSH" "$n" SCP "$SRC_TAR" "$NODE_TAR" < /dev/null > /dev/null 2>&1 || { echo "LAP tree_walk ABORT: tarball copy to $n failed"; exit 2; }
    timeout 30 "$SSH" "$n" SCP "$OUT/peer_paths.txt" "$PLIST" < /dev/null > /dev/null 2>&1 || { echo "LAP tree_walk ABORT: the peer probe's list did not reach $n"; exit 2; }
    rs 20 "$n" "rm -f $KL $KL.pid; nohup setsid sh -c 'echo \$\$ > $KL.pid; exec cat /dev/kmsg > $KL' > /dev/null 2>&1 < /dev/null & echo started" > /dev/null
done
sleep 1
for n in "$A" "$B"; do
    v=$(rs 20 "$n" "echo '$MARK' > /dev/kmsg; echo m=\$(grep -c ' mxfs ' /proc/mounts)")
    [ "$v" = "m=1" ] || { echo "LAP tree_walk ABORT: $n is not mounted after the prep ($v)"; exit 2; }
    for kv in ${KNOBS:-}; do
        k=${kv%%=*}; val=${kv#*=}
        got=$(rs 20 "$n" "echo '$val' > /sys/module/mxfs/parameters/$k && cat /sys/module/mxfs/parameters/$k")
        [ "$got" = "$val" ] || { echo "LAP tree_walk ABORT: $n did not take $k=$val (reads '$got')"; exit 2; }
    done
    rs 20 "$n" "cat /sys/module/mxfs/srcversion; grep -H . /sys/module/mxfs/parameters/* 2>/dev/null" > "$OUT/${n}_params.txt"
done
echo "  module $(head -1 "$OUT/${A}_params.txt")"
BASE=$MNT/tw.$LABEL.$$
rs 20 "$A" "mkdir -p $BASE && echo ok" > /dev/null
fail=""
# untar: both at once.  Run on the node: $1 = tarball, $2 = directory.  The extract is watched once a
# second: rchar not moving for N seconds is tar waiting N seconds on one operation (it is one thread).
# Past 450 s it is killed and reads rc=124, as timeout would.  No single quote in this text.
UNTARP='t=$1; d=$2; s=${EPOCHREALTIME/./}
mkdir -p "$d" || { echo "UNTAR rc=mkdir us=0"; exit 0; }
tar --zstd -xf "$t" -C "$d" & p=$!
prev=; same=0; maxsame=0; o5=0; o30=0; el=0; killed=0
while kill -0 $p 2>/dev/null; do
    sleep 1; el=$((el + 1)); r=
    while read k v; do [ "$k" = rchar: ] && r=$v; done 2>/dev/null < /proc/$p/io
    if [ -n "$r" ] && [ "$r" = "$prev" ]; then same=$((same + 1)); else same=0; fi
    prev=$r
    [ $same -gt $maxsame ] && maxsame=$same
    [ $same -eq 5 ] && o5=$((o5 + 1))
    [ $same -eq 30 ] && o30=$((o30 + 1))
    [ $el -ge 450 ] && { kill $p 2>/dev/null; killed=1; break; }
done
wait $p; rc=$?; [ $killed = 1 ] && rc=124
e=${EPOCHREALTIME/./}
echo "UNTAR rc=$rc us=$((e - s))"
echo "NOPROG max_s=$maxsame over5=$o5 over30=$o30 secs=$el"'
t1=$SECONDS
for n in "$A" "$B"; do
    ( timeout 480 "$SSH" "$n" "bash -c '$UNTARP' u $NODE_TAR $BASE/$n" < /dev/null 2>/dev/null | filt > "$OUT/untar_$n.txt" ) &
done
wait
for n in "$A" "$B"; do
    r=$(grep -a '^UNTAR' "$OUT/untar_$n.txt"); echo "  untar $n: ${r:-no result}"
    case "$r" in "UNTAR rc=0 "*) ;; *) fail="$fail untar on $n: ${r:-no result};" ;; esac
    np=$(grep -a '^NOPROG' "$OUT/untar_$n.txt"); echo "  untar $n progress: ${np:-no watcher line}"
    o30=$(echo "$np" | sed -n 's/.* over30=\([0-9]*\).*/\1/p')
    case "${o30:-x}" in 0) ;; x) fail="$fail untar on $n: no progress-watcher line;" ;;
        *) fail="$fail untar on $n: $o30 run(s) of 30 s or more with no extract progress (a file operation stalled past 30 s);" ;; esac
done
echo "  untar wall $((SECONDS - t1)) s"
# sync: both at once, right after the untar, each capped at 150 s
t1=$SECONDS
for n in "$A" "$B"; do
    ( timeout 170 "$SSH" "$n" "s=\${EPOCHREALTIME/./}; timeout 150 sync; rc=\$?; e=\${EPOCHREALTIME/./}; echo SYNC rc=\$rc us=\$((e-s))" < /dev/null 2>/dev/null | filt > "$OUT/sync_$n.txt" ) &
done
wait
for n in "$A" "$B"; do
    r=$(grep -a '^SYNC' "$OUT/sync_$n.txt"); echo "  sync $n after the untar: ${r:-no result}"
    us=$(echo "$r" | sed -n 's/^SYNC rc=0 us=\([0-9]*\)$/\1/p')
    if [ -z "$us" ]; then fail="$fail sync on $n: ${r:-no result};"
    elif [ "$us" -ge 30000000 ]; then fail="$fail sync on $n took $((us / 1000)) ms (a file operation stalled past 30 s);"; fi
done
echo "  sync wall $((SECONDS - t1)) s"
# Sampled on the node: $1 = command (count|rm), $2 = dir, $3 = scratch prefix.  For count, every
# child of the pipeline subshell is sampled (find); for rm, the rm process.
SAMPLE='op=$1; d=$2; o=$3
if [ "$op" = count ]; then
    rcb=/sys/module/mxfs/parameters/dl_reclaim_batch_stats
    [ -r $rcb ] && echo "RCB0 $(cat $rcb)"
    read ni0 nf0 < /proc/sys/fs/inode-nr; ds=${EPOCHREALTIME/./}
    timeout 150 sh -c "sync; echo 3 > /proc/sys/vm/drop_caches"; drc=$?
    de=${EPOCHREALTIME/./}; read ni1 nf1 < /proc/sys/fs/inode-nr
    echo "DROP rc=$drc us=$((de - ds)) inodes_before=$ni0 inodes_after=$ni1"
    [ -r $rcb ] && echo "RCB1 $(cat $rcb)"
fi
s=${EPOCHREALTIME/./}
if [ "$op" = count ]; then ( timeout 90 find "$d" -type f | wc -l > "$o.res"; echo "${PIPESTATUS[0]}" > "$o.frc" ) & else ( rm -rf "$d"; echo "rc=$?" > "$o.res" ) & fi
p=$!; ns=0; : > "$o.stk"
while kill -0 $p 2>/dev/null; do for c in /proc/$p/task/*/children; do for k in $(cat $c 2>/dev/null); do cat /proc/$k/stack >> "$o.stk" 2>/dev/null; echo "--" >> "$o.stk"; ns=$((ns+1)); done; done; sleep 0.005; done
wait $p; e=${EPOCHREALTIME/./}; echo "RESULT op=$op $(cat "$o.res") us=$((e-s))$([ -s "$o.frc" ] && echo " find_rc=$(cat "$o.frc")")"; echo "SAMPLES=$ns"
awk "/^--\$/{ for (f in seen) c[f]++; delete seen; next }
     { sub(/^\[<[0-9a-f]+>\] /, \"\"); sub(/\+0x.*/, \"\"); if (\$0 ~ /^(xfs_|mxfs_|dlm_|caw_|xlog_|blk_|scsi_|submit_bio)/) seen[\$0]=1 }
     END { for (f in c) print \"FUNC\", c[f], f }" "$o.stk" | sort -k2,2rn | head -60
awk "/^--\$/{ if (k != \"\") c[k]++; k=\"\"; s=0; next }
     s { next }
     { sub(/^\[<[0-9a-f]+>\] /, \"\"); sub(/\+0x.*/, \"\"); k = k (k == \"\" ? \"\" : \" < \") \$0; if (\$0 ~ /^(vfs_statx|vfs_getattr|xfs_vn_getattr|xfs_vn_lookup|path_lookupat|iterate_dir|xfs_remove|xfs_vn_unlink|do_unlinkat|do_rmdir)\$/) s=1 }
     END { for (x in c) print \"FULL\", c[x], x }" "$o.stk" | sort -k2,2rn | head -30
rm -f "$o.stk" "$o.res" "$o.frc"'
# The peer probe, run on the node that is not dropping: $1 = its path list, $2 = the other node's
# extract.  Each path is stat-ed once, in the list's order, and timed alone.  No single quote here.
PROBE='l=$1; d=$2; n=0; err=0; max=0; o1=0; o5=0; o30=0; s0=${EPOCHREALTIME/./}
while read p; do
    a=${EPOCHREALTIME/./}; stat "$d/$p" > /dev/null 2>&1 || err=$((err + 1)); b=${EPOCHREALTIME/./}
    t=$((b - a)); n=$((n + 1)); [ $t -gt $max ] && max=$t
    [ $t -ge 1000000 ] && o1=$((o1 + 1)); [ $t -ge 5000000 ] && o5=$((o5 + 1)); [ $t -ge 30000000 ] && o30=$((o30 + 1))
done < "$l"
e=${EPOCHREALTIME/./}
echo "PEERPROBE n=$n err=$err max_us=$max over1s=$o1 over5s=$o5 over30s=$o30 us=$((e - s0))"'
# count: each node counts the other's tree, one after the other.  The 90 s bound is on find alone,
# inside the sampler, so a walk that runs out of it still returns its count and its samples; the
# outer 170 s leaves the tallies of 90 s of 5 ms samples up to 80 s (lap tw1 lost them at 110).
# find_rc= is find's own exit status: 124 means the bound stopped the walk, so its number is the part
# walked, not a count of the tree -- a walk that took longer than 90 s (pace), never a missing-file
# verdict.  Only a walk that finished (find_rc=0) with another number is a count that disagrees
# (lapq_utw1 lap 5 read a cut-off walk, 46572 in 90.03 s, as 'want 83411').
for pair in "$A:$B" "$B:$A"; do
    w=${pair%%:*}; o=${pair##*:}
    # the peer probe: o stats its sample of w's tree while w drops its caches and walks
    ( timeout 340 "$SSH" "$o" "timeout 330 bash -c '$PROBE' p $PLIST $BASE/$w" < /dev/null 2>/dev/null | filt > "$OUT/peer_$o.txt" ) &
    pp=$!
    timeout 340 "$SSH" "$w" "timeout 330 bash -c '$SAMPLE' s count $BASE/$o /root/treewalk.c.$$" < /dev/null 2>/dev/null | filt > "$OUT/count_$w.txt"
    wait $pp
    pr=$(grep -a '^PEERPROBE' "$OUT/peer_$o.txt")
    echo "  peer probe: $o's stat of its sample of $w's tree while $w dropped and walked: ${pr:-no result}"
    for rb in RCB0 RCB1; do
        r=$(grep -a "^$rb " "$OUT/count_$w.txt"); [ -n "$r" ] && echo "  $w $r"
    done
    po30=$(echo "$pr" | sed -n 's/.* over30s=\([0-9]*\).*/\1/p')
    perr=$(echo "$pr" | sed -n 's/^PEERPROBE n=[0-9]* err=\([0-9]*\) .*/\1/p')
    case "${po30:-x}" in 0) ;; x) fail="$fail peer probe on $o: ${pr:-no result};" ;;
        *) fail="$fail peer probe on $o: $po30 stat(s) of 30 s or more (a file operation stalled past 30 s);" ;; esac
    case "${perr:-x}" in 0|x) ;; *) fail="$fail peer probe on $o: $perr stat(s) of $w's files failed;" ;; esac
    # the drop of caches before the walk, timed on its own: the benchmark's stalled step was
    # 'sync; echo 3 > drop_caches' as one, timed out at 120 s, and the sync alone takes well
    # under a second after the untar (lapq_utw1); evicting the extract's inodes releases each
    # one's cluster lock
    d=$(grep -a '^DROP' "$OUT/count_$w.txt"); echo "  drop of caches on $w before its walk: ${d:-no result}"
    dus=$(echo "$d" | sed -n 's/^DROP rc=0 us=\([0-9]*\) .*/\1/p')
    if [ -z "$dus" ]; then fail="$fail drop of caches on $w: ${d:-no result};"
    elif [ "$dus" -ge 30000000 ]; then fail="$fail drop of caches on $w took $((dus / 1000)) ms (an operation stalled past 30 s);"; fi
    r=$(grep -a '^RESULT' "$OUT/count_$w.txt"); echo "  count $w over $o's tree: ${r:-did not finish inside 90 s} ($(grep -a '^SAMPLES=' "$OUT/count_$w.txt"))"
    case "$r" in
        "RESULT op=count $FILES "*" find_rc=0"*) ;;
        *" find_rc=124"*)
            fail="$fail $w's walk of $o's tree did not finish inside 90 s (walked $(echo "$r" | sed -n 's/^RESULT op=count \([0-9]*\) .*/\1/p') of $FILES before the bound; pace, the count was not taken);" ;;
        *) fail="$fail $w's count of $o's tree: ${r:-unfinished in 90 s} (want $FILES);" ;;
    esac
done
# rm: both remove their own tree at once.  RM_BOUND_S (default 450, the benchmark's bound) cuts it
# earlier: timeout's SIGTERM reaches the whole process group, so rm itself is killed mid-tree.  A
# shorter bound is how a lap forces a killed rm on both nodes in every arm (release-batch-holder-leak:
# the large shared-holder censuses followed only laps whose two rms were both killed at 450 s).
RMB=${RM_BOUND_S:-450}
case "$RMB" in ''|*[!0-9]*) echo "LAP tree_walk ABORT: RM_BOUND_S=$RMB is not a number of seconds"; exit 2 ;; esac
t1=$SECONDS
for n in "$A" "$B"; do
    ( timeout $((RMB + 30)) "$SSH" "$n" "timeout $RMB bash -c '$SAMPLE' s rm $BASE/$n /root/treewalk.r.$$" < /dev/null 2>/dev/null | filt > "$OUT/rm_$n.txt" ) &
done
wait
for n in "$A" "$B"; do
    r=$(grep -a '^RESULT' "$OUT/rm_$n.txt"); echo "  rm $n: ${r:-did not finish inside $RMB s} ($(grep -a '^SAMPLES=' "$OUT/rm_$n.txt"))"
    case "$r" in "RESULT op=rm rc=0 "*) ;; *) fail="$fail rm on $n: ${r:-unfinished};" ;; esac
done
echo "  rm wall $((SECONDS - t1)) s"
unread=""
for n in "$A" "$B"; do
    rs 20 "$n" "rm -f $NODE_TAR $PLIST; echo '$MARK-END' > /dev/kmsg" > /dev/null
    sleep 1
    rs 30 "$n" "kill \$(cat $KL.pid) 2>/dev/null; awk '/$MARK\$/{f=1} f' $KL; rm -f $KL $KL.pid" > "$OUT/${n}_kmsg.txt"
    grep -aq "$MARK-END" "$OUT/${n}_kmsg.txt" || unread="$unread $n;"
done
fault=$(grep -ah 'BUG:\|Oops\|hung_task\|blocked for more than\|Shutting down filesystem\|Corruption' "$OUT/${A}_kmsg.txt" "$OUT/${B}_kmsg.txt" | head -3)
[ -z "$fault" ] || fail="$fail fault line: $(echo "$fault" | tr '\n' ' ' | cut -c1-200);"
[ -z "$unread" ] || fail="$fail kernel log without both marks:$unread"
if [ -n "$fail" ]; then echo "LAP tree_walk FAIL:$fail evidence=$OUT"; exit 1; fi
echo "LAP tree_walk PASS evidence=$OUT"
exit 0
