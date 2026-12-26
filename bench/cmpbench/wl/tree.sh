#!/bin/bash
# Kernel-tree workloads of the comparison benchmark (bench/README.md).
# Runs on clyde.
#
#   wl/tree.sh <workload> <outdir> <mnt> <node>...
#
# tree-untar-rm  every node extracts the same tree into its own directory under
#                one shared parent at once; each tree's file count is then
#                read from ANOTHER node; then every node removes its tree at once
# tree-walk      node 1 extracts one tree; every node unmounts, mounts again and
#                drops its caches; every node runs find over it at once, then,
#                started together again, ls -lR; every count must match
#
# The tarball is node-local in RAM (/dev/shm), so neither the NFS export nor
# the node's root disk is in the measurement; most rig nodes' 6 GiB roots have
# no room for it.  It is zstd-compressed (~170 MB): decompression costs the
# same CPU on every row.
#
# Every step runs under a bound on the node itself (inside the driver's
# CB_BOUND), so a step that does not finish is stopped there and reported as
# DNF with its bound.

set -u
WL="$1"; OUT="$2"; MNT="$3"; shift 3
NODES=("$@"); N=${#NODES[@]}; NODE1=${NODES[0]}
: "${CB_SSH:?}" "${CB_NODE_CB:?}"
SRC_TAR="${CMPBENCH_TREE_TAR:-/home/steve/cmpbench/linux-6.8.tar.zst}"
NODE_TAR=/dev/shm/cmpbench_linux.tar.zst
BOUND=${CB_BOUND:-1200}

on() { local t="$1" h="$2"; shift 2; timeout "$t" "$CB_SSH" "$h" "$*" < /dev/null 2>&1 | grep -vE '^Warning:|^Unauthorized|^If you'; return "${PIPESTATUS[0]}"; }
fail() { echo "CMPBENCH_TREE_FAIL: $*"; exit 1; }

[ -f "$SRC_TAR" ] || fail "tarball $SRC_TAR missing"
want_md5=$(md5sum "$SRC_TAR" | awk '{print $1}')
FILES=$(tar --zstd -tvf "$SRC_TAR" | grep -c '^-')
echo "TARBALL $SRC_TAR md5=$want_md5 files=$FILES"
for n in "${NODES[@]}"; do
    have=$(on 60 "$n" "md5sum $NODE_TAR 2>/dev/null | cut -c1-32" | tail -1)
    if [ "$have" != "$want_md5" ]; then
        timeout 300 "$CB_SSH" "$n" SCP "$SRC_TAR" "$NODE_TAR" < /dev/null > /dev/null 2>&1 || fail "copy tarball to $n"
    fi
done

# A fresh directory per run; leftovers from a run that did not finish are
# never removed inside a measured window, and go with the next mkfs.
base="$MNT/cmpbench/$WL.$(basename "$(dirname "$OUT")").$(basename "$OUT")"
on 60 "$NODE1" "mkdir -p $base && sync" > /dev/null || fail "cannot create $base"
bad=0
# The tarball holds node RAM (/dev/shm): it goes when this workload ends, so
# no later workload runs with less memory for its page cache.
trap 'for n in "${NODES[@]}"; do on 60 "$n" "rm -f $NODE_TAR" > /dev/null; done' EXIT
trap 'exit 143' TERM

# soon: the shared start time of a phase that reads back what the workload wrote, READ_START_S
# from now, to the millisecond.  The drive under the v-sata LUN (Samsung 870 EVO) takes writes into
# an SLC cache and, once it has had no command for ~6.8 s, moves them into TLC oldest first at
# ~49 MB/s, never the last ~12% of a burst (bench/cmpbench/drivefold.py: 1 GiB written, then read
# back in write order, all at ~86 us after 1-6 s idle, the first 25% at ~117 us after 12 s, 80%
# after 24 s).  A walk started 10 s after its remount read the tree in about the order the untar
# wrote it, so its first 150-1,550 of 3,228 reads came from TLC at ~115 us and the rest from SLC at
# ~89 us, the boundary wherever the drive had got to: find took 0.846-0.962 s over four runs from
# the saved guest (results-dev/treewalk-hostdisk/S, treewalk-blktrace; bench/cmpbench/blklat.py).
# Started within a few seconds of the remount's last command, every read finds the tree where the
# untar left it.  The nodes need well under a second to receive the command.
READ_START_S=3
soon() { awk -v n="$(date +%s.%N)" -v d="$READ_START_S" 'BEGIN{printf "%.3f", n + d}'; }

# step <tag> <node-bound-s> <cmd-with-@HOST@>: on every node at once, each
# bounded on the node; one output file per node.
step() {
    local tag="$1" nb="$2" cmd="$3" n pids=()
    for n in "${NODES[@]}"; do
        ( on $((nb + 30)) "$n" "timeout -k 10 $nb ${cmd//@HOST@/$n}; echo STEP_RC=\$?" > "$OUT/$tag.$n" ) &
        pids+=($!)
    done
    for n in "${pids[@]}"; do wait "$n"; done
    for n in "${NODES[@]}"; do
        if grep -q '^STEP_RC=124' "$OUT/$tag.$n"; then
            echo "DNF $tag on $n: not finished within ${nb}s"; bad=1
        elif ! grep -q '^TREE ' "$OUT/$tag.$n"; then
            echo "$tag failed on $n: $(grep -v '^$' "$OUT/$tag.$n" | tail -2 | tr '\n' ' ')"; bad=1
        fi
    done
}

# count_verdict <files found> <exit> <errors>: what a count of another node's tree says about the run.
# ok: every file was there.  dnf: its bound stopped it before the end, and nothing it had read by then
# was wrong, so the run did not finish.  bad: it ended short, or a read failed, so the run failed.
count_verdict() {
    if [ "$1" = "$FILES" ]; then echo ok
    elif [ "$2" = 124 ] && [ "$3" = 0 ]; then echo dnf
    else echo bad
    fi
}

late=0      # a count was stopped by its bound with no error
case "$WL" in
tree-untar-rm)
    # The bound is split: untar and rm get 40% each, the counts the rest.
    sb=$(( BOUND * 2 / 5 - 30 ))
    start=$(( $(date +%s) + 10 ))
    step untar "$sb" "bash $CB_NODE_CB/node/tree.sh untar $NODE_TAR $base/@HOST@ $start"
    [ "$bad" = 0 ] || exit 124
    # Each tree is counted from the next node over, so a count is a cross-node read.  Its whole
    # output is kept (count_<owner>_<reader>): the count's time, its exit (124: not finished within
    # its 90 s) and the errors find printed.  A files= alone could not tell a count that overran
    # from one that failed (D-CMPBENCH-TCP-CROSS-NODE-TREE-COUNT-RETURNS-NOTHING-IN-90S).  No dot
    # in the name: the DNF scan at the end reads every $OUT/*.*, and an overrun is only that when
    # the count had no error either (count_verdict).
    for ((i = 0; i < N; i++)); do
        owner=${NODES[$i]}; reader=${NODES[$(( (i + 1) % N ))]}
        cf="$OUT/count_${owner}_${reader}"
        on 120 "$reader" "timeout -k 10 90 bash $CB_NODE_CB/node/tree.sh count $base/$owner; echo STEP_RC=\$?" > "$cf"
        tl=$(grep -a '^TREE op=count ' "$cf" | tail -1)
        got=$(sed -n 's/.* files=\([0-9]*\).*/\1/p' <<<"$tl")
        crc=$(sed -n 's/^STEP_RC=\([0-9]*\).*/\1/p' "$cf" | tail -1)
        # killed=1: files= is what the count had found when its bound killed it, not a short count
        echo "COUNT tree=$owner reader=$reader files=$got want=$FILES rc=${crc:-none} $(sed -n 's/.* \(s=[0-9.]*\) .* \(errors=[0-9]*\).*/\1 \2/p' <<<"$tl") $(grep -o 'killed=1' <<<"$tl")"
        [ "$crc" = 124 ] && echo "DNF count of $owner's tree on $reader: not finished within 90s"
        grep -a '^COUNT_ERROR ' "$cf" | sed "s/^/  $reader: /"
        case "$(count_verdict "$got" "${crc:-none}" "$(sed -n 's/.* errors=\([0-9]*\).*/\1/p' <<<"$tl")")" in
        dnf) late=1 ;;
        bad) bad=1 ;;
        esac
    done
    # The lock network's round trip before rm, from each node to the next: rm's time is mostly
    # waits (every node's DLM requests, reads and CPU are the same in every run), and a glock
    # request whose resource another node directs is a round trip on this network.  Taken before
    # the remount, so nothing stands between the remount and rm but the cache drop (soon above).
    if [ -n "${CB_NODE_IPS:-}" ] && [ "$N" -gt 1 ]; then
        read -r -a ips <<<"$CB_NODE_IPS"
        for ((i = 0; i < N; i++)); do
            echo "PING ${NODES[$i]} -> ${ips[$(( (i + 1) % N ))]} $(on 30 "${NODES[$i]}" "ping -q -c 500 -i 0.002 ${ips[$(( (i + 1) % N ))]}" | grep -E 'rtt|loss' | tr '\n' ' ')"
        done
    fi
    # Every node removes its tree from the same cold state: unmounted and mounted again
    # (wl/remount.sh), then caches dropped.  The counts' readdirs update the atime of every
    # directory they read (relatime: the directories were just written), so on GFS2 each reader
    # ended up holding the other tree's directory locks exclusive, with the atime changes in its
    # journal; each owner's rm then recalled all 5,457 of them, at a cost that depended on
    # whether the reader had flushed its journal yet.  rm, without the remount: 10.3-15.2 s
    # across five rows of the same work; with it: 36.1-37.6 s (it now reads every inode back).
    "$(dirname "$(readlink -f "$0")")/../../../harness/wl/remount.sh" "$OUT" "$MNT" "${NODES[@]}" || fail "remount"
    for n in "${NODES[@]}"; do on 120 "$n" "sync; echo 3 > /proc/sys/vm/drop_caches" > /dev/null; done
    start=$(soon)
    step rm "$sb" "bash $CB_NODE_CB/node/tree.sh rm $base/@HOST@ $start" ;;
tree-walk)
    sb=$(( BOUND / 3 - 30 ))
    on $((sb + 30)) "$NODE1" "timeout -k 10 $sb tar --zstd -xf $NODE_TAR -C $base && sync" > /dev/null || { echo "DNF extract on $NODE1 within ${sb}s"; exit 124; }
    # Every node walks from the same cold state: unmounted and mounted again (wl/remount.sh).
    # Dropping caches leaves a clustered filesystem's locks where they were, so node 1 kept the
    # locks it took creating the tree and walked part of it at local speed.
    "$(dirname "$(readlink -f "$0")")/../../../harness/wl/remount.sh" "$OUT" "$MNT" "${NODES[@]}" || fail "remount"
    for n in "${NODES[@]}"; do on 120 "$n" "sync; echo 3 > /proc/sys/vm/drop_caches" > /dev/null; done
    start=$(soon)
    step find "$sb" "bash $CB_NODE_CB/node/tree.sh find $base $start"
    [ "$bad" = 0 ] || exit 124
    start=$(soon)
    step ls "$sb" "bash $CB_NODE_CB/node/tree.sh ls $base $start"
    # find must count exactly the tarball's regular files.  ls -lR's count of
    # '-' lines is a different measure of the same tree (it is lower by the
    # same amount on every filesystem), so it must only agree across nodes.
    for n in "${NODES[@]}"; do
        f=$(sed -n 's/^TREE op=find .*files=\([0-9]*\).*/\1/p' "$OUT/find.$n")
        [ "$f" = "$FILES" ] || { echo "COUNT_MISMATCH $n find files=$f want=$FILES"; bad=1; }
    done
    if [ "$(sed -n 's/^TREE op=ls .*files=\([0-9]*\).*/\1/p' "$OUT"/ls.* | sort -u | wc -l)" != 1 ]; then
        echo "LS_COUNTS_DIFFER $(grep -h '^TREE op=ls' "$OUT"/ls.* | tr '\n' ' ')"; bad=1
    fi ;;
*) fail "unknown workload $WL" ;;
esac
grep -h '^TREE ' "$OUT"/untar.* "$OUT"/rm.* "$OUT"/find.* "$OUT"/ls.* 2>/dev/null
grep -q '^DNF' <(grep -h '^STEP_RC=124' "$OUT"/*.* 2>/dev/null | sed 's/^/DNF/') && exit 124
[ "$late" = 1 ] && [ "$bad" = 0 ] && exit 124
exit $bad
