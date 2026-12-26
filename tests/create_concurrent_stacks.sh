#!/bin/bash
# create_concurrent_stacks.sh -- where a create's time goes, one node alone and two at once.
#
# The comparison benchmark measured MeshXFS creates at ~84 a second a node with both nodes of a
# 2-node TCP cluster creating in their own directories (mdtest md-private; XFS 1 node 35,221/s),
# and a lone writer on the same transport at ~2.4 ms a create.  This lap measures both shapes on
# one freshly formed pair and samples the creating task's kernel stack throughout, so the per-create
# cost can be attributed to the frames it waits in rather than guessed:
#
#   solo   A creates NFILES empty files in a fresh directory; B is mounted and idle
#   pair   A and B each create NFILES empty files in their own fresh directory, at the same time
#
# Each create is timed alone (bash $EPOCHREALTIME around the one redirection, no fork per create);
# one over 100 ms writes a CREATESLOW line naming it into the node's kernel log, after it returns.
# The creating task's /proc/<pid>/stack is read every 5 ms; each node prints the sample count, the
# empty (on-CPU) count, a tally of the six innermost frames, a tally of every xfs_/mxfs_/dlm_
# function seen anywhere in a sample (counted once a sample), and a tally of whole chains from the
# innermost frame up to xfs_create.  The module's parameters are recorded
# on both nodes, so a debug site left on is visible next to the numbers.
#
#   PASS   every create returned 0 in both arms, each lister saw every name, no fault signature in
#          either node's followed kernel log, and both logs hold the lap's start and end marks
#   FAIL   otherwise, naming what failed
#   ABORT  the pair could not be formed
#
# Bound, derived: 18.2 ms a create is the worst pace measured (create_pace_lap.sh's header), so a
# stage of NFILES creates takes at most NFILES x 18.2 ms; twice that is the stage bound (3000 files:
# 108 s).  prep_cluster 37-58 s; listings, parameter dumps and kernel-log reads under 30 s.  A
# caller bounds the lap at 58 + 2 x stage + 30 (3000 files: 304 s).
#
# KNOBS="name=value ..." writes those mxfs module parameters on both nodes after the prep (each read
# back, the lap aborts if one does not take), before the parameters are recorded.
#
# DIRS=N spreads each run's files round-robin over N subdirectories made first, so the walk arm
# (each node finds every file the other created, caches dropped) crosses N directories the other
# node created, the shape of a source tree; DIRS=1 (default) keeps one flat directory.
#
# Usage: [NFILES=3000] [DIRS=1] [GROUP=g2] [CONFIG=2/net/mesh/direct] [KNOBS="..."] tests/create_concurrent_stacks.sh <label>
# Leaves the pair mounted.  Exit: 0 PASS, 1 FAIL, 2 ABORT.
set -u
LABEL=${1:?label}
GROUP=${GROUP:-g2}
CONFIG=${CONFIG:-2/net/mesh/direct}
cd "$(dirname "$0")/.." || exit 2
SSH=tools/mxfs_sshpass.sh
. tests/lib/rig.sh
NODES=${MXFS_NODE_LIST:-test1,test2}
A=${NODES%%,*}; B=${NODES##*,}
MNT=${MXFS_MNT:-/mnt/shared}
NFILES=${NFILES:-3000}
DIRS=${DIRS:-1}
STAGE_S=$(( NFILES * 182 / 10000 * 2 )); [ "$STAGE_S" -ge 60 ] || STAGE_S=60
OUT=/mxfs/evidence/$(date -u +%Y%m%dT%H%M%SZ)_createstacks_$LABEL
mkdir -p "$OUT"
echo "LAP create_stacks start $(date -u +%FT%TZ) label=$LABEL at=$CONFIG group=$GROUP A=$A B=$B nfiles=$NFILES stage_bound_s=$STAGE_S knobs='${KNOBS:-}' out=$OUT"
t0=$SECONDS
prep=$(MXFS_FORCE_PREP=1 ./run.sh "$CONFIG" --group "$GROUP" prep_cluster < /dev/null 2>&1)
rc=$?
echo "$prep" > "$OUT/prep.log"
[ "$rc" = 0 ] || { echo "LAP create_stacks ABORT: prep_cluster rc=$rc: $(echo "$prep" | tail -2 | tr '\n' ' ' | cut -c1-240)"; exit 2; }
echo "  prep_cluster rc=0 in $((SECONDS - t0)) s"
MARK="CREATESTACKS-$LABEL-$$"
KL=/root/createstacks.$LABEL.$$.kmsg
for n in "$A" "$B"; do
    rs 20 "$n" "rm -f $KL $KL.pid; nohup setsid sh -c 'echo \$\$ > $KL.pid; exec cat /dev/kmsg > $KL' > /dev/null 2>&1 < /dev/null & echo started" > /dev/null
done
sleep 1
for n in "$A" "$B"; do
    v=$(rs 20 "$n" "echo '$MARK' > /dev/kmsg; echo m=\$(grep -c ' mxfs ' /proc/mounts)")
    [ "$v" = "m=1" ] || { echo "LAP create_stacks ABORT: $n is not mounted after the prep ($v)"; exit 2; }
    for kv in ${KNOBS:-}; do
        k=${kv%%=*}; val=${kv#*=}
        got=$(rs 20 "$n" "echo '$val' > /sys/module/mxfs/parameters/$k && cat /sys/module/mxfs/parameters/$k")
        [ "$got" = "$val" ] || { echo "LAP create_stacks ABORT: $n did not take $k=$val (reads '$got')"; exit 2; }
    done
    rs 20 "$n" "cat /sys/module/mxfs/srcversion; grep -H . /sys/module/mxfs/parameters/* 2>/dev/null" > "$OUT/${n}_params.txt"
done
echo "  module $(head -1 "$OUT/${A}_params.txt") on $A, $(head -1 "$OUT/${B}_params.txt") on $B"

# Run on the node: the create loop in a subshell (the creating task), its stack sampled every 5 ms.
NODE='d=$1; n=$2; o=$3; nd=$4
mkdir -p "$d" || { echo "MKDIR_FAILED"; exit 1; }
[ "$nd" -gt 1 ] && { mkdir -p $(seq -f "$d/d%g" 0 $((nd-1))) || { echo "MKDIR_FAILED"; exit 1; }; }
( bad=0; max=0; tot=0; i=0
  while [ $i -lt $n ]; do f="$d/f$i"; [ "$nd" -gt 1 ] && f="$d/d$((i % nd))/f$i"
    s=${EPOCHREALTIME/./}; : > "$f" || bad=$((bad+1)); e=${EPOCHREALTIME/./}
    t=$((e-s)); tot=$((tot+t)); [ $t -gt $max ] && max=$t
    [ $t -gt 100000 ] && echo "CREATESLOW file=$d/f$i us=$t" > /dev/kmsg; i=$((i+1)); done
  echo "CREATED=$i failed=$bad total_us=$tot mean_us=$((tot/(i>0?i:1))) worst_us=$max" > "$o.res" ) &
p=$!; ns=0; : > "$o.stk"
while kill -0 $p 2>/dev/null; do cat /proc/$p/stack >> "$o.stk" 2>/dev/null; echo "--" >> "$o.stk"; ns=$((ns+1)); sleep 0.005; done
wait $p; cat "$o.res"; echo "SAMPLES=$ns"
awk "/^--\$/{ c[k==\"\" ? \"(empty: on CPU)\" : k]++; k=\"\"; d=0; next }
     { sub(/^\[<[0-9a-f]+>\] /, \"\"); sub(/\+0x.*/, \"\"); if (d < 6) { k = k (d ? \" < \" : \"\") \$0; d++ } }
     END { for (x in c) print \"CHAIN\", c[x], x }" "$o.stk" | sort -k2,2rn | head -30
awk "/^--\$/{ for (f in seen) c[f]++; delete seen; next }
     { sub(/^\[<[0-9a-f]+>\] /, \"\"); sub(/\+0x.*/, \"\"); if (\$0 ~ /^(xfs_|mxfs_|dlm_|caw_|xlog_|blk_|scsi_|submit_bio)/) seen[\$0]=1 }
     END { for (f in c) print \"FUNC\", c[f], f }" "$o.stk" | sort -k2,2rn | head -60
awk "/^--\$/{ if (k != \"\") c[k]++; k=\"\"; s=0; next }
     s { next }
     { sub(/^\[<[0-9a-f]+>\] /, \"\"); sub(/\+0x.*/, \"\"); k = k (k == \"\" ? \"\" : \" < \") \$0; if (\$0 == \"xfs_create\") s=1 }
     END { for (x in c) print \"FULL\", c[x], x }" "$o.stk" | sort -k2,2rn | head -40
rm -f "$o.stk" "$o.res"'
run_node() {   # <node> <dir> <outfile>
    timeout "$(( STAGE_S + 15 ))" "$SSH" "$1" "timeout $STAGE_S bash -c '$NODE' node '$2' $NFILES /root/createstacks.$$ $DIRS" < /dev/null 2>/dev/null | filt > "$3"
}
fail=""
# solo: A alone, B mounted and idle
t1=$SECONDS
run_node "$A" "$MNT/.ccs.$LABEL.$$.solo" "$OUT/solo_$A.txt"
res=$(grep -a '^CREATED=' "$OUT/solo_$A.txt")
echo "  solo  $A: ${res:-did not finish inside ${STAGE_S} s} ($(grep -a '^SAMPLES=' "$OUT/solo_$A.txt"), wall $((SECONDS - t1)) s)"
case "$res" in "CREATED=$NFILES failed=0 "*) ;; *) fail="$fail solo creates on $A: ${res:-unfinished};" ;; esac
l=$(rs 60 "$B" "find '$MNT/.ccs.$LABEL.$$.solo' -type f 2>/dev/null | wc -l")
[ "${l:-0}" = "$NFILES" ] || fail="$fail $B listed ${l:-none} of $A's $NFILES solo files;"
# pair: A and B at once, each in its own directory
t1=$SECONDS
run_node "$A" "$MNT/.ccs.$LABEL.$$.pair.$A" "$OUT/pair_$A.txt" &
pa=$!
run_node "$B" "$MNT/.ccs.$LABEL.$$.pair.$B" "$OUT/pair_$B.txt" &
pb=$!
wait $pa; wait $pb
for n in "$A" "$B"; do
    res=$(grep -a '^CREATED=' "$OUT/pair_$n.txt")
    echo "  pair  $n: ${res:-did not finish inside ${STAGE_S} s} ($(grep -a '^SAMPLES=' "$OUT/pair_$n.txt"))"
    case "$res" in "CREATED=$NFILES failed=0 "*) ;; *) fail="$fail pair creates on $n: ${res:-unfinished};" ;; esac
done
echo "  pair wall $((SECONDS - t1)) s"
l=$(rs 60 "$A" "find '$MNT/.ccs.$LABEL.$$.pair.$B' -type f 2>/dev/null | wc -l")
[ "${l:-0}" = "$NFILES" ] || fail="$fail $A listed ${l:-none} of $B's $NFILES pair files;"
l=$(rs 60 "$B" "find '$MNT/.ccs.$LABEL.$$.pair.$A' -type f 2>/dev/null | wc -l")
[ "${l:-0}" = "$NFILES" ] || fail="$fail $B listed ${l:-none} of $A's $NFILES pair files;"
# walk: each node stats every file the OTHER created (find -type f), caches dropped first, the
# walking task's stack sampled as the creates' were.  Bounded like a create stage.
WALK='d=$1; o=$2
sync; echo 3 > /proc/sys/vm/drop_caches
s=${EPOCHREALTIME/./}
( find "$d" -type f | wc -l > "$o.res" ) &
p=$!; ns=0; : > "$o.stk"
while kill -0 $p 2>/dev/null; do for c in /proc/$p/task/*/children; do for k in $(cat $c 2>/dev/null); do cat /proc/$k/stack >> "$o.stk" 2>/dev/null; echo "--" >> "$o.stk"; ns=$((ns+1)); done; done; sleep 0.005; done
wait $p; e=${EPOCHREALTIME/./}; echo "WALKED=$(cat "$o.res") us=$((e-s)) per_file_us=$(( (e-s) / ($(cat "$o.res")+1) ))"; echo "SAMPLES=$ns"
awk "/^--\$/{ if (k != \"\") c[k]++; k=\"\"; s=0; next }
     s { next }
     { sub(/^\[<[0-9a-f]+>\] /, \"\"); sub(/\+0x.*/, \"\"); k = k (k == \"\" ? \"\" : \" < \") \$0; if (\$0 ~ /^(vfs_statx|vfs_getattr|xfs_vn_getattr|xfs_vn_lookup|path_lookupat|vfs_readlink|iterate_dir)\$/) s=1 }
     END { for (x in c) print \"FULL\", c[x], x }" "$o.stk" | sort -k2,2rn | head -20
rm -f "$o.stk" "$o.res"'
t1=$SECONDS
for pair in "$A:$B" "$B:$A"; do
    w=${pair%%:*}; o=${pair##*:}
    timeout "$(( STAGE_S + 15 ))" "$SSH" "$w" "timeout $STAGE_S bash -c '$WALK' walk '$MNT/.ccs.$LABEL.$$.pair.$o' /root/createstacks.walk.$$" < /dev/null 2>/dev/null | filt > "$OUT/walk_$w.txt"
    res=$(grep -a '^WALKED=' "$OUT/walk_$w.txt")
    echo "  walk  $w over $o's files: ${res:-did not finish inside ${STAGE_S} s} ($(grep -a '^SAMPLES=' "$OUT/walk_$w.txt"))"
    case "$res" in "WALKED=$NFILES "*) ;; *) fail="$fail $w's walk of $o's files: ${res:-unfinished};" ;; esac
done
echo "  walk wall $((SECONDS - t1)) s"
# rm: each node unlinks the files it created, as the benchmark's tree-untar-rm does -- first A alone
# (its solo files, B mounted and idle), then both at once (each its own pair files).  Each unlink is
# timed alone in one python process (no fork per file), the unlinking task's stack sampled every
# 5 ms; chains are cut at the unlink entry.  Bounded like a create stage.
RM='d=$1; o=$2
s=${EPOCHREALTIME/./}
python3 -c "
import os, sys, time
d = sys.argv[1]; tot = mx = n = bad = 0
for root, dirs, files in os.walk(d):
    for f in files:
        t = time.perf_counter_ns()
        try:
            os.unlink(os.path.join(root, f))
        except OSError:
            bad += 1
        t = (time.perf_counter_ns() - t) // 1000
        tot += t; mx = max(mx, t); n += 1
print(\"REMOVED=%d failed=%d total_us=%d mean_us=%d worst_us=%d\" % (n, bad, tot, tot // max(n, 1), mx))
" "$d" > "$o.res" &
p=$!; ns=0; : > "$o.stk"
while kill -0 $p 2>/dev/null; do cat /proc/$p/stack >> "$o.stk" 2>/dev/null; echo "--" >> "$o.stk"; ns=$((ns+1)); sleep 0.005; done
wait $p; e=${EPOCHREALTIME/./}; cat "$o.res"; echo "SAMPLES=$ns wall_us=$((e-s))"
awk "/^--\$/{ for (f in seen) c[f]++; delete seen; next }
     { sub(/^\[<[0-9a-f]+>\] /, \"\"); sub(/\+0x.*/, \"\"); if (\$0 ~ /^(xfs_|mxfs_|dlm_|caw_|xlog_|blk_|scsi_|submit_bio)/) seen[\$0]=1 }
     END { for (f in c) print \"FUNC\", c[f], f }" "$o.stk" | sort -k2,2rn | head -60
awk "/^--\$/{ if (k != \"\") c[k]++; k=\"\"; s=0; next }
     s { next }
     { sub(/^\[<[0-9a-f]+>\] /, \"\"); sub(/\+0x.*/, \"\"); k = k (k == \"\" ? \"\" : \" < \") \$0; if (\$0 ~ /^(xfs_remove|xfs_vn_unlink|do_unlinkat)\$/) s=1 }
     END { for (x in c) print \"FULL\", c[x], x }" "$o.stk" | sort -k2,2rn | head -40
rm -f "$o.stk" "$o.res"'
rm_node() {   # <node> <dir> <outfile>
    timeout "$(( STAGE_S + 15 ))" "$SSH" "$1" "timeout $STAGE_S bash -c '$RM' rm '$2' /root/createstacks.rm.$$" < /dev/null 2>/dev/null | filt > "$3"
}
t1=$SECONDS
rm_node "$A" "$MNT/.ccs.$LABEL.$$.solo" "$OUT/rmsolo_$A.txt"
res=$(grep -a '^REMOVED=' "$OUT/rmsolo_$A.txt")
echo "  rm solo $A: ${res:-did not finish inside ${STAGE_S} s} ($(grep -a '^SAMPLES=' "$OUT/rmsolo_$A.txt"))"
case "$res" in "REMOVED=$NFILES failed=0 "*) ;; *) fail="$fail solo rm on $A: ${res:-unfinished};" ;; esac
t1=$SECONDS
rm_node "$A" "$MNT/.ccs.$LABEL.$$.pair.$A" "$OUT/rmpair_$A.txt" &
pa=$!
rm_node "$B" "$MNT/.ccs.$LABEL.$$.pair.$B" "$OUT/rmpair_$B.txt" &
pb=$!
wait $pa; wait $pb
for n in "$A" "$B"; do
    res=$(grep -a '^REMOVED=' "$OUT/rmpair_$n.txt")
    echo "  rm pair $n: ${res:-did not finish inside ${STAGE_S} s} ($(grep -a '^SAMPLES=' "$OUT/rmpair_$n.txt"))"
    case "$res" in "REMOVED=$NFILES failed=0 "*) ;; *) fail="$fail pair rm on $n: ${res:-unfinished};" ;; esac
done
echo "  rm pair wall $((SECONDS - t1)) s"
unread=""
for n in "$A" "$B"; do
    rs 20 "$n" "echo '$MARK-END' > /dev/kmsg" > /dev/null
    sleep 1
    rs 30 "$n" "kill \$(cat $KL.pid) 2>/dev/null; awk '/$MARK\$/{f=1} f' $KL; rm -f $KL $KL.pid" > "$OUT/${n}_kmsg.txt"
    grep -aq "$MARK\$" "$OUT/${n}_kmsg.txt" && grep -aq "$MARK-END" "$OUT/${n}_kmsg.txt" \
        || unread="$unread $n's kernel log read holds $(wc -l < "$OUT/${n}_kmsg.txt") line(s) and not both marks;"
done
fault=$(grep -ah 'BUG:\|Oops\|hung_task\|blocked for more than\|Shutting down filesystem\|Corruption' "$OUT/${A}_kmsg.txt" "$OUT/${B}_kmsg.txt" | head -3)
[ -z "$fault" ] || fail="$fail fault signature: $(echo "$fault" | tr '\n' ' ' | cut -c1-200);"
[ -z "$unread" ] || fail="$fail the fault check read no whole kernel log:$unread"
if [ -n "$fail" ]; then
    echo "LAP create_stacks FAIL:$fail evidence=$OUT"; exit 1
fi
echo "LAP create_stacks PASS evidence=$OUT"
exit 0
