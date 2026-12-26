#!/bin/bash
# node_btree_join.sh — runs ON A RIG NODE (launched as /src/mxfs/tests/lib/
# node_btree_join.sh; nodes mount the tree only at /src/mxfs).  Makes a btree
# join free a block whose log item was retired by writeback, on purpose instead
# of by chance: the state D-BTREE-BLOCK-FREED-UNLOGGED-CARRIES-AN-UNTYPED-
# CANCEL-SURVIVOR-REFUSES-SLICE needs at the free.
#
# Why the natural race is rare.  xfs_btree_delrec frees the block it deletes
# from (already logged by that delete, so typed) in every join but one: when the
# underfull block has NO left sibling and its right sibling holds exactly minrecs,
# the right sibling is absorbed and freed after only being read.  That block is
# untyped only if its previous log item was retired by writeback before the
# read.  A burst of removals keeps its btree blocks in the CIL, where an AIL push
# cannot reach them (one capture in ~270000 in the ksctlA lap; none in five laps
# with a 20 ms AIL push loop, /mxfs/evidence/lapq_bv1.log).
#
# How this makes it certain.  A file written in increasing offset order, one
# block every other block with O_DIRECT (no speculative preallocation, so one
# extent per write), has a bmbt whose leaves fill by left shifts before any
# split: leaf 1 holds extents [0, maxrecs), leaf 2 [maxrecs, 2*maxrecs), both
# full once the file has more than 3*maxrecs extents.  Then:
#   phase A  punch leaf 2's first (maxrecs - minrecs) extents and leaf 1's
#            first (maxrecs - minrecs): both at exactly minrecs, no rebalance;
#   shot     fsync the file (its punches checkpointed), push the whole AIL,
#            settle, then punch leaf 1's next extent: leaf 1 underflows, has no
#            left sibling, its right sibling cannot lend, so the right sibling,
#            read with a fresh item, is joined into leaf 1 and freed unlogged.
# After the last shot the file is fsync'd again, so that shot's transaction (the
# join and the freed leaf's CANCEL) is in the journal before the caller destroys
# the node: unforced, it sits in the CIL and a survivor's replay never meets it.
# The kernel's own line is the evidence that the freed block was untyped:
# P-BINVAL-TYPED (mxfs.binval_type_freed=1) or P-BINVAL-UNTYPED-CTL (=0) prints
# only for an item with no type (pal/linux/xfs_buf_item.c
# mxfs_binval_type_freed_block).  A shot that frees a typed block prints nothing;
# the next shot is taken, up to <shots>.
#
# Usage: node_btree_join.sh build <file> <extents>
#          prints 'BTJ-BUILD ok ino=N extents=E bs=B' (or 'BTJ-BUILD fail ...')
#        node_btree_join.sh join <file> <extents> <shots> [settle_s=1]
#          prints one 'BTJ-PHASEA ...' line, one 'BTJ-SHOT ...' line per shot
#          and 'BTJ-RESULT hit=0|1 shots=N lines=...' last.
# Each call is bounded by its caller (rs <seconds>); it starts nothing that
# outlives it.
set -u
cmd=${1:?build|join}; file=${2:?file}; n=${3:?extents}
case "$n" in ''|*[!0-9]*) echo "BTJ-ERROR extents must be a number" ; exit 2 ;; esac
probe_count() { dmesg | grep -ac 'P-BINVAL-TYPED\|P-BINVAL-UNTYPED-CTL'; }
case "$cmd" in
build)
    python3 - "$file" "$n" <<'EOF'
import mmap, os, sys
p, n = sys.argv[1], int(sys.argv[2])
bs = os.statvfs(os.path.dirname(p) or '.').f_frsize
buf = mmap.mmap(-1, bs)
buf.write(b'\x6b' * bs)
try:
    fd = os.open(p, os.O_CREAT | os.O_WRONLY | os.O_TRUNC | os.O_DIRECT, 0o644)
    for i in range(n):
        if os.pwrite(fd, buf, i * 2 * bs) != bs:
            raise OSError('short write at extent %d' % i)
    os.fsync(fd)
    os.close(fd)
except OSError as e:
    print('BTJ-BUILD fail err=%s' % e)
    sys.exit(1)
print('BTJ-BUILD ok ino=%d bs=%d' % (os.stat(p).st_ino, bs))
EOF
    rc=$?
    [ $rc = 0 ] || exit $rc
    echo "BTJ-BUILD extents=$(filefrag -v "$file" 2>/dev/null | grep -ac '^ *[0-9][0-9]*:')"
    ;;
join)
    shots=${4:?shots}; settle=${5:-1}
    bs=$(python3 -c "import os,sys; print(os.statvfs(sys.argv[1]).f_frsize)" "$(dirname "$file")")
    maxrecs=$(( (bs - 72) / 16 )); minrecs=$(( maxrecs / 2 ))
    if [ "$n" -le $(( 3 * maxrecs )) ]; then
        echo "BTJ-RESULT hit=0 shots=0 why=too-few-extents n=$n needs>$((3 * maxrecs))"
        exit 2
    fi
    drop=$(( maxrecs - minrecs ))
    c0=$(probe_count)
    e0=$(filefrag -v "$file" 2>/dev/null | grep -ac '^ *[0-9][0-9]*:')
    fallocate -p -o $(( maxrecs * 2 * bs )) -l $(( drop * 2 * bs )) "$file" || { echo "BTJ-RESULT hit=0 shots=0 why=punch-leaf2-failed"; exit 1; }
    fallocate -p -o 0 -l $(( drop * 2 * bs )) "$file" || { echo "BTJ-RESULT hit=0 shots=0 why=punch-leaf1-failed"; exit 1; }
    c1=$(probe_count)
    e1=$(filefrag -v "$file" 2>/dev/null | grep -ac '^ *[0-9][0-9]*:')
    echo "BTJ-PHASEA bs=$bs maxrecs=$maxrecs minrecs=$minrecs dropped=$drop+$drop extents=$e0->$e1 probe_lines=$c0->$c1"
    hit=0; s=0; k=$drop
    while [ $s -lt "$shots" ]; do
        s=$((s + 1))
        sync "$file"
        for f in /sys/kernel/debug/mxfs/*/ail_push; do [ -w "$f" ] && echo 1 > "$f" 2>/dev/null; done
        sleep "$settle"
        b=$(probe_count)
        fallocate -p -o $(( k * 2 * bs )) -l "$bs" "$file" || { echo "BTJ-SHOT n=$s extent=$k punch-failed"; break; }
        a=$(probe_count)
        echo "BTJ-SHOT n=$s extent=$k probe_lines=$b->$a"
        k=$((k + 1))
        if [ "$a" -gt "$b" ]; then hit=1; break; fi
    done
    # the last punch's transaction (the join, and the freed leaf's CANCEL) is
    # only in the CIL until something forces the log; a node destroyed before
    # then leaves it out of its journal, and the survivor's replay never meets it
    sync "$file"; frc=$?
    lines=$(dmesg | grep -a 'P-BINVAL-TYPED\|P-BINVAL-UNTYPED-CTL' | tail -n +$((c0 + 1)) | cut -c1-200 | tr '\n' '|')
    echo "BTJ-RESULT hit=$hit shots=$s forced=$([ $frc = 0 ] && echo 1 || echo 0) lines=$lines"
    ;;
*)
    echo "BTJ-ERROR unknown command $cmd"; exit 2 ;;
esac
