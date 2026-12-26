#!/bin/bash
# Development-tree integrity workload of the comparison benchmark
# (bench/README.md): what an administrator does to trust a filesystem with real
# data.  Runs on clyde.
#
#   wl/devtree.sh <workload> <outdir> <mnt> <node>...
#
# The trees are real development trees from a share every machine can reach
# (CMPBENCH_DEVTREE_SRC, default /mnt: the QNAP's /src export as clyde mounts
# it), copied the way an administrator copies a tree: rsync -a over ssh, from
# clyde onto the filesystem under test.  Per run:
#   1. reference: node/devtree_check.sh on each source tree, on clyde (sha256
#      of every file; type, mode, numeric owner, size, mtime, symlink target of
#      every name);
#   2. copy: every node receives every tree at once, each into its own
#      directory under one shared parent (rsync -a --numeric-ids --delete);
#   3. verify: caches dropped on every node, then each node's copies are
#      checked from the NEXT node: both manifests must equal the reference, and
#      rsync -anci --delete from the source to that copy must list nothing;
#   4. churn: every node rsyncs the second tree over its copy of the first
#      (--delete: files replaced, removed and created), then the first tree
#      back, and step 3 is repeated for the first tree;
#   5. the source again: if any tree's reference changed during the run, the
#      run is void (exit 3), a change in the share and not a filesystem result.
# Any difference in content, metadata or rsync's comparison fails the run
# (exit 1): that is a filesystem result.  A step past its share of the bound
# is DNF (exit 124).
# While the trees are copied and checked, integrity/node/opwatch.py times every file operation of
# rsync, sha256sum and find on every node: one slower than the release's stall limit (stall_limit_s in
# data/release_policy.json) fails the run, and so does a node whose watch did not report.
# A diagnostic run (CMPBENCH_MXFS_PROBES set) also follows each node's kernel log into
# kmsg.<node>: the log ring holds only the last minutes of a run with probes on.

set -u
WL="$1"; OUT="$2"; MNT="$3"; shift 3
NODES=("$@"); N=${#NODES[@]}; NODE1=${NODES[0]}
: "${CB_SSH:?}" "${CB_NODE_CB:?}"
CB="$(cd "$(dirname "$(readlink -f "$0")")/.." && pwd)"
SRC="${CMPBENCH_DEVTREE_SRC:-/mnt}"
# TensorRT (416 MB, 2,047 files) is the tree the churn step replaces with
# OrcaSlicer (1.4 GB, 17,157 files) and restores; ccenv is 1,417 small files
read -r -a TREES <<< "${CMPBENCH_DEVTREES:-TensorRT OrcaSlicer ccenv}"
BOUND=${CB_BOUND:-1800}
CHECK="$CB/node/devtree_check.sh"
NCHECK="$CB_NODE_CB/node/devtree_check.sh"
NCB_WATCH="$CB_NODE_CB/node/opwatch.py"
# Each of the four timed phases (copy, verify, churn, verify) gets a quarter.
sb=$(( BOUND / 4 - 30 ))

on() { local t="$1" h="$2"; shift 2; timeout "$t" "$CB_SSH" "$h" "$*" < /dev/null 2>&1 | grep -avE '^Warning:|^Unauthorized|^If you'; return "${PIPESTATUS[0]}"; }
fail() { echo "CMPBENCH_DEVTREE_FAIL: $*"; exit 1; }
now() { date +%s.%N; }
since() { echo "$(now) $1" | awk '{printf "%.2f", $1 - $2}'; }
field() { sed -n "s/.* $1=\([^ ]*\).*/\1/p" <<< "$2"; }

[ "${#TREES[@]}" -ge 2 ] || fail "CMPBENCH_DEVTREES needs two trees (the churn step swaps them)"
mkdir -p "$OUT/ref" || exit 2

# 1. reference at the source.
for t in "${TREES[@]}"; do
    [ -d "$SRC/$t" ] || fail "no source tree $SRC/$t"
    bash "$CHECK" "$SRC/$t" "$OUT/ref/$t" > "$OUT/ref.$t.before" 2>&1
    grep -q '^DEVTREE files=' "$OUT/ref.$t.before" || fail "reference of $t: $(tail -1 "$OUT/ref.$t.before")"
    echo "SOURCE $t $(cat "$OUT/ref.$t.before")"
done

base="$MNT/cmpbench/$WL.$(basename "$(dirname "$OUT")").$(basename "$OUT")"
on 60 "$NODE1" "mkdir -p $base && sync" > /dev/null || fail "cannot create $base"
# the copies' manifests live in each node's RAM only while this workload runs
STALL_S=$(python3 -c "import json; print(json.load(open('$CB/../data/release_policy.json'))['stall_limit_s'])") \
    || fail "no stall_limit_s in data/release_policy.json"
echo "DEVTREE stall limit ${STALL_S}s, each step ${sb}s"
wpids=()
for n in "${NODES[@]}"; do
    on "$BOUND" "$n" "echo \$\$ > /run/devtree_opwatch.pid; exec python3 $NCB_WATCH --stall-s $STALL_S" > "$OUT/opwatch.$n" &
    wpids+=($!)
    [ -n "${CMPBENCH_MXFS_PROBES:-}" ] || continue
    timeout "$BOUND" "$CB_SSH" "$n" "echo \$\$ > /run/devtree_kmsg.pid; exec dmesg --follow" < /dev/null > "$OUT/kmsg.$n" 2> /dev/null &
    wpids+=($!)
done
finish() {
    local rc=$? n p
    trap - EXIT
    for n in "${NODES[@]}"; do
        ( on 60 "$n" "kill \$(cat /run/devtree_opwatch.pid /run/devtree_kmsg.pid 2>/dev/null); rm -rf /dev/shm/cmpbench_devtree" > /dev/null ) &
    done
    for p in "${wpids[@]}"; do wait "$p"; done
    for n in "${NODES[@]}"; do
        line=$(grep -a '^OPWATCH samples=' "$OUT/opwatch.$n")
        echo "INTEG devtree-opwatch node=$n ok=$([[ $line == *" stalls=0 "* ]] && echo 1 || echo 0) ${line:-no result}"
        [[ $line == *" stalls=0 "* ]] && continue
        grep -a '^OPSTALL' "$OUT/opwatch.$n" | head -5 | cut -c1-600 | sed 's/^/    /'
        [ "$rc" = 0 ] && rc=1
    done
    exit "$rc"
}
trap finish EXIT
trap 'exit 143' TERM
bad=0; dnf=0

# rsync_to <node> <src dir> <dest dir> <log>: one tree onto a node, bounded
rsync_to() {
    timeout -k 10 "$sb" rsync -a --numeric-ids --delete --mkpath -e "$CB_SSH" "$2/" "$1:$3/" > "$4" 2>&1
}

# copy phase <tag> <tree-for-node-fn>: every node at once, each tree in turn
copy_all() {
    local tag="$1" n pids=() t
    for n in "${NODES[@]}"; do
        ( for t in "${@:2}"; do
              t0=$(now)
              rsync_to "$n" "$SRC/$t" "$base/$n/${DEST:-$t}" "$OUT/$tag.$n.$t.log"; rc=$?
              echo "COPY $tag tree=$t node=$n rc=$rc s=$(since "$t0")"
          done > "$OUT/$tag.$n"
          on 120 "$n" "sync" > /dev/null ) &
        pids+=($!)
    done
    for p in "${pids[@]}"; do wait "$p"; done
    for n in "${NODES[@]}"; do
        if grep -q ' rc=124 ' "$OUT/$tag.$n"; then echo "DNF $tag on $n within ${sb}s"; dnf=1
        elif grep -qv ' rc=0 ' "$OUT/$tag.$n"; then echo "$tag failed on $n: $(grep -v ' rc=0 ' "$OUT/$tag.$n" | tr '\n' ' ')"; bad=1
            # a copy refused for space with the volume nowhere near full leaves
            # no gate hit, so the node's space and its refusal probes go here
            on 60 "$n" "df -k $MNT; df -i $MNT; dmesg | grep -E 'P-ENOSPC|P-FREECNT|ENOSPC|Shutting down' | tail -200" > "$OUT/$tag.$n.enospc.txt"
        else sed 's/^/  /' "$OUT/$tag.$n"; fi
    done
}

drop_all() { for n in "${NODES[@]}"; do on 120 "$n" "sync; echo 3 > /proc/sys/vm/drop_caches" > /dev/null; done; }

# verify <tag> <tree>...: each node's copies checked from the next node
verify_all() {
    local tag="$1" i owner reader t got pids=(); shift
    for ((i = 0; i < N; i++)); do
        owner=${NODES[$i]}; reader=${NODES[$(( (i + 1) % N ))]}
        ( for t in "$@"; do
              t0=$(now)
              got=$(on "$sb" "$reader" "timeout -k 10 $sb bash $NCHECK $base/$owner/$t /dev/shm/cmpbench_devtree/$owner.$t" | grep '^DEVTREE' | tail -1)
              diffs=$(timeout -k 10 "$sb" rsync -anci --numeric-ids --delete -e "$CB_SSH" "$SRC/$t/" "$reader:$base/$owner/$t/" 2>&1 | grep -avE '^Warning:|^Unauthorized|^If you|^$')
              rrc=$?
              echo "CHECK $tag tree=$t writer=$owner reader=$reader $got rsync_diffs=$(grep -c . <<< "$diffs") s=$(since "$t0")"
              [ -n "$diffs" ] && head -50 <<< "$diffs" | sed "s/^/RSYNC_DIFF $owner $t: /"
          done > "$OUT/$tag.$owner" ) &
        pids+=($!)
    done
    for p in "${pids[@]}"; do wait "$p"; done
    for ((i = 0; i < N; i++)); do
        owner=${NODES[$i]}; reader=${NODES[$(( (i + 1) % N ))]}
        for t in "$@"; do
            line=$(grep "^CHECK $tag tree=$t " "$OUT/$tag.$owner")
            ref=$(cat "$OUT/ref.$t.before")
            if ! grep -q 'DEVTREE files=' <<< "$line"; then
                echo "DNF or failure checking $t written by $owner on $reader: $line"; dnf=1; continue
            fi
            if [ "$(field sha "$line")" = "$(field sha "$ref")" ] && [ "$(field meta "$line")" = "$(field meta "$ref")" ] \
               && [ "$(field rsync_diffs "$line")" = 0 ]; then
                echo "INTEGRITY $tag tree=$t writer=$owner reader=$reader ok=1 files=$(field files "$line")"
            else
                echo "INTEGRITY $tag tree=$t writer=$owner reader=$reader ok=0 $line"
                # what differs: the reader's manifests against the reference
                for k in sha256 meta; do
                    on 120 "$reader" "cat /dev/shm/cmpbench_devtree/$owner.$t.$k" > "$OUT/$tag.$owner.$t.$k"
                    diff "$OUT/ref/$t.$k" "$OUT/$tag.$owner.$t.$k" | head -100 > "$OUT/$tag.$owner.$t.$k.diff"
                    echo "  $k differences: $(grep -c '^[<>]' "$OUT/$tag.$owner.$t.$k.diff") (first: $(grep -m1 '^[<>]' "$OUT/$tag.$owner.$t.$k.diff" | cut -c1-160))"
                done
                grep '^RSYNC_DIFF' "$OUT/$tag.$owner" | head -5
                bad=1
            fi
        done
    done
}

# 2. copy, 3. verify
copy_all copy "${TREES[@]}"
[ "$dnf" = 1 ] && exit 124; [ "$bad" = 0 ] || exit 1
drop_all
verify_all verify "${TREES[@]}"
[ "$dnf" = 1 ] && exit 124; [ "$bad" = 0 ] || exit 1

# 4. churn: the second tree over each node's copy of the first, then the
#    first back, and the first verified again
DEST=${TREES[0]} copy_all churn_over "${TREES[1]}"
DEST=${TREES[0]} copy_all churn_back "${TREES[0]}"
[ "$bad" = 0 ] || exit 1
# An overwrite that ran out its share is a DNF, and the run still ends as one.  When every node's
# copy of the first tree was put back whole, its content is checked all the same: a slow run must
# not hide a wrong one.
if [ "$dnf" = 1 ]; then
    for n in "${NODES[@]}"; do
        grep -q ' rc=0 ' "$OUT/churn_back.$n" || { echo "NOT_REVERIFIED: $n did not get ${TREES[0]} back"; exit 124; }
    done
fi
drop_all
verify_all reverify "${TREES[0]}"
[ "$bad" = 0 ] || exit 1            # wrong content is the result, whatever else ran late
[ "$dnf" = 1 ] && exit 124

# 5. the source again: a change there voids the run
for t in "${TREES[@]}"; do
    bash "$CHECK" "$SRC/$t" "$OUT/ref/$t.after" > "$OUT/ref.$t.after" 2>&1
    if [ "$(field sha "$(cat "$OUT/ref.$t.after")")" != "$(field sha "$(cat "$OUT/ref.$t.before")")" ] ||
       [ "$(field meta "$(cat "$OUT/ref.$t.after")")" != "$(field meta "$(cat "$OUT/ref.$t.before")")" ]; then
        echo "SOURCE_CHANGED $t during the run: the run is void"; exit 3
    fi
done
exit $bad
