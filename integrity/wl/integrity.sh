#!/bin/bash
# Data-integrity workload of the comparison benchmark (bench/README.md).
# Runs on clyde.
#
#   wl/integrity.sh <workload> <outdir> <mnt> <node>...
#
# Two real source trees, as the old rsync bench used them: node k copies
# open-gpu-kernel-modules (k even) or element-web (k odd) from a node-local
# copy (a tarball in /dev/shm) into its own directory on the shared
# filesystem, every node at once; a copy's time ends when a syncfs of the
# filesystem returns.  Then every node unmounts, mounts again and drops its
# caches, and each copy is hashed by the NEXT node (node/treehash.sh: one sha256 over
# every file's content and path and every symlink, plus the entry count).
# Every hash must equal the reference computed by the same script from the
# source tree on clyde (bench/cmpbench/integrity.ref); one that does not
# fails the run, which is a filesystem result.
#
# Every step is bounded on the node (inside the driver's CB_BOUND); a step
# that does not finish is DNF with its bound.

set -u
WL="$1"; OUT="$2"; MNT="$3"; shift 3
NODES=("$@"); N=${#NODES[@]}; NODE1=${NODES[0]}
: "${CB_SSH:?}" "${CB_NODE_CB:?}"
CB="$(cd "$(dirname "$(readlink -f "$0")")/.." && pwd)"
SRC="${CMPBENCH_INTEGRITY_DIR:-/home/steve/cmpbench/integrity}"
REF="$CB/integrity.ref"
TREES=(open-gpu-kernel-modules element-web)
BOUND=${CB_BOUND:-1500}

on() { local t="$1" h="$2"; shift 2; timeout "$t" "$CB_SSH" "$h" "$*" < /dev/null 2>&1 | grep -vE '^Warning:|^Unauthorized|^If you'; return "${PIPESTATUS[0]}"; }
fail() { echo "CMPBENCH_INTEGRITY_FAIL: $*"; exit 1; }

[ -f "$REF" ] || fail "no reference $REF"
tree_of() { echo "${TREES[$(( $1 % 2 ))]}"; }

# Node-local source: each node gets its tree as an uncompressed tar in RAM, decompressed before
# anything is timed.  With `tar --zstd` the timed copy was two processes joined by a pipe, zstd
# decompressing and tar writing files, on the two vCPUs the guest's processes have: six runs from
# the saved guest spent the same CPU every time (user 1.11-1.14 s, system 1.45-1.49 s) and
# extracted in 1.667-1.740 s, the four fast runs with zstd on one vCPU and tar on the other and
# the two slow ones with the pair sharing them (results-dev/integrity-instr, node/copy.sh's
# ext_* fields).  Where the guest's scheduler put a pipe's two ends was the result.  zstd's frame
# checksum verifies the decompressed tar.
# The tars hold node RAM (/dev/shm): they go when this workload ends, however it ends.
trap 'for n in "${NODES[@]}"; do on 60 "$n" "rm -f /dev/shm/cmpbench_open-gpu-kernel-modules.tar.zst /dev/shm/cmpbench_element-web.tar.zst /dev/shm/cmpbench_open-gpu-kernel-modules.tar /dev/shm/cmpbench_element-web.tar" > /dev/null; done' EXIT
trap 'exit 143' TERM
for ((i = 0; i < N; i++)); do
    n=${NODES[$i]}; t=$(tree_of "$i")
    want=$(md5sum "$SRC/$t.tar.zst" | cut -c1-32)
    timeout 600 "$CB_SSH" "$n" SCP "$SRC/$t.tar.zst" "/dev/shm/cmpbench_$t.tar.zst" < /dev/null > /dev/null 2>&1 \
        || fail "copy $t to $n"
    have=$(on 60 "$n" "md5sum /dev/shm/cmpbench_$t.tar.zst 2>/dev/null | cut -c1-32" | tail -1)
    [ "$have" = "$want" ] || fail "the copy of $t on $n does not match $SRC/$t.tar.zst"
    out=$(on 300 "$n" "zstd -d -q -f --rm /dev/shm/cmpbench_$t.tar.zst -o /dev/shm/cmpbench_$t.tar && echo UNZST_OK \$(stat -c %s /dev/shm/cmpbench_$t.tar)")
    grep -q UNZST_OK <<<"$out" || fail "decompress $t on $n: $(tail -2 <<<"$out" | tr '\n' ' ')"
    echo "SOURCE $t on $n: $(grep -o 'UNZST_OK.*' <<<"$out" | tail -1 | cut -d' ' -f2) bytes, uncompressed in /dev/shm"
done

base="$MNT/cmpbench/$WL.$(basename "$(dirname "$OUT")").$(basename "$OUT")"
on 60 "$NODE1" "mkdir -p $base && sync" > /dev/null || fail "cannot create $base"
bad=0; dnf=0
sb=$(( BOUND / 2 - 60 ))

# 1. every node copies its tree in, at once.
start=$(( $(date +%s) + 10 )); pids=()
for ((i = 0; i < N; i++)); do
    n=${NODES[$i]}; t=$(tree_of "$i")
    # tar_end and the dirty/writeback left at it split a copy's time into the extraction and
    # the syncfs that makes it durable; the extraction's CPU, vCPU shares, pressure stalls and
    # allocator counters say why one extraction took longer than another (node/copy.sh).
    ( on $((sb + 30)) "$n" "bash $CB_NODE_CB/node/copy.sh /dev/shm/cmpbench_$t.tar $base/$n $start $t $sb" > "$OUT/copy.$n" ) &
    pids+=($!)
done
for p in "${pids[@]}"; do wait "$p"; done
for n in "${NODES[@]}"; do
    grep -q 'COPY .* rc=0 ' "$OUT/copy.$n" && continue
    grep -q 'COPY .* rc=124 ' "$OUT/copy.$n" && { echo "DNF copy on $n within ${sb}s"; dnf=1; continue; }
    echo "copy failed on $n: $(grep -v '^$' "$OUT/copy.$n" | tail -2 | tr '\n' ' ')"; bad=1
done
[ "$dnf" = 1 ] && exit 124
[ "$bad" = 0 ] || exit 1

# 2. every node unmounted and mounted again, then caches dropped: the reads below come from the
#    storage, and no reader has to take a lock its writer kept (wl/remount.sh).  Without the
#    remount the cross-node hash ran 14.3 s in one run and 16.3 s in the next (2-node GFS2).
"$CB/../harness/wl/remount.sh" "$OUT" "$MNT" "${NODES[@]}" || fail "remount"
for n in "${NODES[@]}"; do on 120 "$n" "sync; echo 3 > /proc/sys/vm/drop_caches" > /dev/null; done

# 3. each copy hashed by the next node over, all at once.  Both steps start every node at one
#    shared instant to the sub-second: whole-second sleeps from each node's own clock start two
#    nodes a second apart whenever their commands straddle a second boundary.  The hash starts
#    3 s after the remount and cache drop: the drive under the v-sata LUN starts moving freshly
#    written data from its SLC cache into TLC once it has had no command for ~6.8 s, at a pace
#    that differs run to run (wl/tree.sh, soon), and a read started inside that window finds the
#    copy where the writes left it.
start=$(awk -v n="$(date +%s.%N)" 'BEGIN{printf "%.3f", n + 3}'); pids=()
for ((i = 0; i < N; i++)); do
    owner=${NODES[$i]}; reader=${NODES[$(( (i + 1) % N ))]}; t=$(tree_of "$i")
    ( on $((sb + 30)) "$reader" "sleep \$(awk -v s=$start -v n=\$(date +%s.%N) 'BEGIN{d=s-n; print (d>0?d:0)}'); t0=\$(date +%s.%N); timeout -k 10 $sb bash $CB_NODE_CB/node/treehash.sh $base/$owner/$t; echo HASH_RC=\$? s=\$(awk -v a=\$(date +%s.%N) -v b=\$t0 'BEGIN{printf \"%.3f\", a-b}')" > "$OUT/hash.$owner" ) &
    pids+=($!)
done
for p in "${pids[@]}"; do wait "$p"; done
for ((i = 0; i < N; i++)); do
    owner=${NODES[$i]}; reader=${NODES[$(( (i + 1) % N ))]}; t=$(tree_of "$i")
    got=$(grep -o 'TREEHASH .*' "$OUT/hash.$owner" | head -1)
    want=$(grep "^$t " "$REF" | cut -d' ' -f2-)
    secs=$(sed -n 's/.*HASH_RC=[0-9]* s=//p' "$OUT/hash.$owner")
    if grep -q 'HASH_RC=124' "$OUT/hash.$owner"; then
        echo "DNF hash of $t written by $owner, read on $reader, within ${sb}s"; dnf=1
    elif [ "$got" = "$want" ]; then
        echo "INTEGRITY tree=$t writer=$owner reader=$reader ok=1 copy_s=$(sed -n 's/.* s=\([0-9.]*\).*/\1/p' "$OUT/copy.$owner") hash_s=$secs"
    else
        echo "INTEGRITY tree=$t writer=$owner reader=$reader ok=0 got=[$got] want=[$want]"; bad=1
    fi
done
[ "$dnf" = 1 ] && exit 124
exit $bad
