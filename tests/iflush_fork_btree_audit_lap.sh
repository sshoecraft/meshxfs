#!/bin/bash
# tests/iflush_fork_btree_audit_lap.sh <label> <inject N> -- one arm of the verification of
# D-IFLUSH-FORK-STALE-DETECTOR-MISCOMPARES-BTREE-ROOTS-FIRES-ON-EVERY-ROUND.
#
# The flush-time fork audit (mxfs_iflush_fork_publish, xfs/xfs_inode.c) used to compare a BTREE-format data fork root
# as the prefix [0, xfs_bmap_bmdr_space(numrecs)): header, live keys, then numrecs * 8 bytes of UNUSED key slots, where
# xfs_bmbt_to_bmdr puts nothing.  Those slots hold whatever the inode slot held before (the extent records of an
# earlier extents-format flush) in the staged buffer and zeros in the re-encode, so it fired on correct roots, and it
# never read the pointers.  The fix compares the header, the keys and the pointers each at its own offset.
#
# This lap makes btree roots that the old compare would have flagged, on a 2-node mount (the audit runs on multi-node
# mounts only).  Per file, on node A:
#   phase 0: 16 sparse 4 KiB blocks (stride 8 KiB, so 16 extent records), fsync; B reads them, so A flushes the inode
#            while its data fork is still EXTENTS format, and the slot's fork area now holds 16 extent records;
#   phase 1: 96 more such blocks, fsync every 8: the fork converts to BTREE; B verifies, so A flushes a btree root
#            over the old extent records (the old compare's false hit);
#   phase 2: 32 more blocks; B verifies again (another flush of the grown root), then drops its caches and verifies a
#            final time from the platter.
#   phase 3: a core-only change on A (touch -m), then B drops its caches and verifies cold, so A flushes the btree
#            root UNLOGGED: the repair path of D-IFLUSH-UNLOGGED-BTREE-ROOT-POINTERS-NEVER-REPAIRED.  An injecting arm
#            arms one flip per file just before it, which the audit must report (logged=0 injected=1) and repair by
#            re-encoding the root; B's cold read then proves no flipped pointer reached the platter.
#   attr:    ATTR_FILES (4) more files, each with 2 x ATTR_N (40) remote 8 KiB xattrs of which every even one is then
#            removed, leaving ATTR_N attr extents (41 measured on XFS with 512-byte inodes, against at most 21 inline):
#            a BTREE attr root.  B verifies, B verifies cold, then the phase-3 shape (touch -m, B's cold verify) with an
#            injecting arm's one flip per file kept for the attr fork (dbg_iflush_fork_stale_ptr_fork=1).  This runs
#            the shared loop's attr-only parts, XFS_DFORK_APTR, the attr fork's own size and XFS_ILOG_ABROOT, which no
#            data-fork root reaches.  iflush_fork_attr_btree_audits must grow by >= ATTR_FILES.
# B's verify checks every written block's pattern and that every hole reads zero, so a pointer flip that reached the
# platter would show as bad blocks.
#
# Counters read on both nodes before and after (all read-only module parameters, xfs/xfs_inode.c):
#   iflush_fork_btree_audits  BTREE-root audits run (exposure: must grow by >= FILES on A)
#   iflush_fork_btree_oldfire audits where the staged unused key slots were non-zero (where the old compare fired)
#   iflush_fork_stale_total   P-IFLUSH-FORK-STALE hits, any format, injected ones included
# and on A, dbg_iflush_fork_stale_ptr_n before/after (the injector: the next N btree-root audits see their first
# pointer flipped, so the audit must report each one; the flip is repaired or put back, never written).
#
# READ, written before any lap runs:
#   VACUOUS: A's btree audits grew by < FILES, or the pre step found no mount / no counters.
#   inject 0 (correct roots): PASS when no node counted a hit, no P-IFLUSH-FORK-STALE line was logged in the window,
#     and every verify was clean.  FAIL otherwise; each hit's line (logged=, fmt=) is kept, and a logged=0 line on a
#     correct root is a real stale-fork finding, not a detector one.  oldfire > 0 is reported: it is the count of
#     audits on which the old compare would have fired.
#   inject N > 0: PASS when the injector was consumed (>= 1), A's hits equal the injections consumed (phases 0-2 plus
#     phase 3's one per file), B counted none, at least one injected hit was on an UNLOGGED root (logged=0
#     injected=1: the repair ran), and every verify was clean, the cold phase-3 re-reads included.  VACUOUS when no
#     phase-3 injection was consumed (the repair path never ran).  The attr section adds, for an injecting arm: >= 1
#     attr injection consumed and >= 1 'fork=1 ... logged=0 ... injected=1' line, its injections in A's hit count; for
#     every arm: attr btree audits >= ATTR_FILES (else VACUOUS) and every AVERIFY clean.  FAIL when an injection went unreported (hits < consumed), when hits exceed the
#     injections (a real hit), or when a verify was bad (the flip reached the platter).  injected=1 lines are counted
#     but the probe is rate-limited, so the counters, not the lines, decide.
# Bounds: each phase's ssh is capped at 60 s (16-96 4 KiB writes and up to 13 fsyncs; native XFS takes well under a
# second), each verify at 60 s, each counter read at 20 s.  Runs on the pool's first two nodes (MXFS_NODE_LIST).
set -u
cd "$(dirname "$0")/.." || exit 2
LABEL=${1:?usage: $0 <label> <inject N>}
INJ=${2:?usage: $0 <label> <inject N>}
case $INJ in ''|*[!0-9]*) echo "inject must be a count" >&2; exit 2 ;; esac
FILES=${FILES:-8}
MNT=${MXFS_MNT:-/mnt/shared}
NODES=${MXFS_NODE_LIST:?run from a lap queue with '#@pool 2'}
A=${NODES%%,*}; REST=${NODES#*,}; B=${REST%%,*}
[ -n "$B" ] && [ "$B" != "$A" ] || { echo "need two pool nodes in MXFS_NODE_LIST"; exit 2; }
SSH=tools/mxfs_sshpass.sh
P=/sys/module/mxfs/parameters
OUT=/mxfs/evidence/iflush_fork_btree/${LABEL}_$(date -u +%Y%m%dT%H%M%SZ)
mkdir -p "$OUT"
on() { timeout "$2" "$SSH" "$1" "$3" < /dev/null 2>&1 | grep -av -E 'Warning: Permanently|Unauthorized access|authorized user|^$'; }
result() { echo "RESULT: $1 label=$LABEL inject=$INJ a=$A b=$B $2 evidence=$OUT"; exit "${3:-0}"; }

# A's writer: blocks k0..k1-1 at k*8192, pattern "%08d"%k repeated, fsync every 8 and at the end
PYW='import os,sys,time
f,k0,k1=sys.argv[1],int(sys.argv[2]),int(sys.argv[3])
t=time.time(); fd=os.open(f,os.O_CREAT|os.O_RDWR,0o644)
for k in range(k0,k1):
    os.pwrite(fd,(b"%08d"%k)*512,k*8192)
    if (k+1)%8==0: os.fsync(fd)
os.fsync(fd); print("WROTE ino=%d k=%d..%d ms=%d"%(os.fstat(fd).st_ino,k0,k1,(time.time()-t)*1000),flush=True); os.close(fd)'
# B's verifier: blocks 0..n-1 hold their pattern, the 4 KiB hole after each reads zero
PYV='import os,sys,time
f,n=sys.argv[1],int(sys.argv[2])
t=time.time(); fd=os.open(f,os.O_RDONLY); bad=0; hole=0; z=bytes(4096)
for k in range(n):
    if os.pread(fd,4096,k*8192)!=(b"%08d"%k)*512: bad+=1
    if k<n-1 and os.pread(fd,4096,k*8192+4096)!=z: hole+=1
st=os.fstat(fd); os.close(fd)
print("VERIFY n=%d bad=%d holebad=%d size=%d blocks=%d ms=%d"%(n,bad,hole,st.st_size,st.st_blocks,(time.time()-t)*1000),flush=True)'
# A's attr-fork writer: 2n remote xattrs (8 KiB values, two 4 KiB blocks each), which XFS places contiguously, then
# every even one removed, so the n left sit in alternating runs and each is its own attr extent: the attr fork goes
# BTREE past its inline extent count (measured on the host's own XFS, 512-byte inodes: interleaving data writes left
# 10-12 attr extents, which can still fit inline).  The data fork holds one 4 KiB block.
PYA='import os,sys,time,errno
f,n=sys.argv[1],int(sys.argv[2])
t=time.time(); fd=os.open(f,os.O_CREAT|os.O_RDWR,0o644)
os.pwrite(fd,b"D"*4096,0)
try:
    for j in range(2*n):
        os.setxattr(f,"user.v%03d"%j,(b"A%07d"%j)*1024)
    for j in range(0,2*n,2):
        os.removexattr(f,"user.v%03d"%j)
except OSError as e:
    if e.errno in (errno.ENOTSUP,errno.EOPNOTSUPP): print("AWRITE_UNSUPPORTED %s"%e,flush=True); sys.exit(0)
    raise
os.fsync(fd); print("AWROTE ino=%d n=%d ms=%d"%(os.fstat(fd).st_ino,n,(time.time()-t)*1000),flush=True); os.close(fd)'
# B's attr-fork verifier: every odd value holds its pattern, every even one is gone, the data block holds its bytes
PYAV='import os,sys,time,errno
f,n=sys.argv[1],int(sys.argv[2])
t=time.time(); bad=0; dbad=0; why={}; first=[]
for j in range(2*n):
    k="user.v%03d"%j; t1=time.time()
    try:
        v=os.getxattr(f,k)
        if j%2==0: r="present-but-removed len=%d"%len(v)
        elif v!=(b"A%07d"%j)*1024: r="wrong len=%d head=%r"%(len(v),v[:16])
        else: r=""
    except OSError as e:
        r="" if (j%2==0 and e.errno==errno.ENODATA) else "%s(%s)"%(errno.errorcode.get(e.errno,e.errno),"removed" if j%2==0 else "live")
    if r:
        bad+=1; c=r.split(" ")[0].split("(")[0]; why[c]=why.get(c,0)+1
        if len(first)<5: first.append("%s:%s:%dms"%(k,r,(time.time()-t1)*1000))
try:
    fd=os.open(f,os.O_RDONLY)
    if os.pread(fd,4096,0)!=b"D"*4096: dbad+=1
    os.close(fd)
except OSError as e: dbad+=1; first.append("data:%s"%errno.errorcode.get(e.errno,e.errno))
print("AVERIFY n=%d bad=%d dbad=%d ms=%d why=%s first=%s"%(n,bad,dbad,(time.time()-t)*1000,",".join("%s:%d"%x for x in sorted(why.items())) or "-","|".join(first) or "-"),flush=True)'
ATTR_FILES=${ATTR_FILES:-4}
ATTR_N=${ATTR_N:-40}
CNT="for x in iflush_fork_btree_audits iflush_fork_attr_btree_audits iflush_fork_btree_oldfire iflush_fork_stale_total dbg_iflush_fork_stale_ptr_n dbg_iflush_fork_stale_ptr_fork; do printf '%s=%s ' \$x \$(cat $P/\$x 2>/dev/null || echo missing); done; echo"
DYN="c=/proc/dynamic_debug/control; [ -w \$c ] || c=/sys/kernel/debug/dynamic_debug/control; echo 'module mxfs format \"P-IFLUSH-FORK-STALE\" +p' > \$c 2>/dev/null || echo SETFAIL; grep -c ' =p .*P-IFLUSH-FORK-STALE' \$c"
num() { sed -n "s/.*\\b$1=\\([0-9-]*\\).*/\\1/p" <<<"$2"; }

for n in "$A" "$B"; do
    on "$n" 20 "grep -c ' $MNT mxfs ' /proc/mounts" | grep -q '^[1-9]' || result VACUOUS "stage=pre: $MNT not mounted on $n" 3
done
SRCV_A=$(on "$A" 20 "cat /sys/module/mxfs/srcversion"); SRCV_B=$(on "$B" 20 "cat /sys/module/mxfs/srcversion")
[ "$SRCV_A" = "$SRCV_B" ] || result VACUOUS "stage=pre: srcversion differs a=$SRCV_A b=$SRCV_B" 3
c0a=$(on "$A" 20 "$CNT"); c0b=$(on "$B" 20 "$CNT")
case "$c0a$c0b" in *missing*) result VACUOUS "stage=pre: the loaded module lacks the audit counters ($c0a | $c0b)" 3 ;; esac
echo "dyndbg a=$(on "$A" 20 "$DYN" | tr '\n' ' ') b=$(on "$B" 20 "$DYN" | tr '\n' ' ')" > "$OUT/dyndbg.txt"
MARK="IFB-$LABEL-$$"
on "$A" 20 "echo $MARK > /dev/kmsg" > /dev/null; on "$B" 20 "echo $MARK > /dev/kmsg" > /dev/null
# both nodes' kernel logs since the mark, kept the moment a verify reads bad: the arm's own capture runs at its
# end, and lapq_ifb1's laps 3-4 (killed at their bound after B's xattr reads went bad) lost theirs with the nodes
keepk() { on "$A" 30 "dmesg | sed -n '/$MARK/,\$p'" > "$OUT/kmsg_a_$1.txt"; on "$B" 30 "dmesg | sed -n '/$MARK/,\$p'" > "$OUT/kmsg_b_$1.txt"; }
# B's attr verify of file i: run it, and keep the logs if it read bad
# A's log head and tail around each of B's attr reads (/sys/fs/mxfs/<dev>/log/, pal/linux/xfs_sysfs.c): a tail
# behind the head that B's read does not move means A's AIL still held logged items (the attr leaf/node buffers
# among them) that B's grant did not make A write back; tail == head means everything A logged was on the platter,
# so a bad read is B's own (a cache that survived the grant)
# plus A's attr release-drain counters (D-2CAW-PEER-XATTR-READS-FAIL-UNTIL-THE-WRITER-FLUSHES; 'missing' on a build
# without them): undrained counts EX releases that found the inode's attr blocks unwritten, written the blocks the
# drain wrote (attr_release_drain=1 only), drain the switch
ALOG="for d in /sys/fs/mxfs/*/log; do [ -r \$d/log_tail_lsn ] && echo \"\${d%/log} head=\$(cat \$d/log_head_lsn) tail=\$(cat \$d/log_tail_lsn)\"; done; for x in attr_release_drain attr_release_undrained attr_release_written; do printf '%s=%s ' \$x \$(cat /sys/module/mxfs/parameters/\$x 2>/dev/null || echo missing); done"
averify() {  # <i> <file> <cold 0|1>
    local pre=""; [ "$3" = 1 ] && pre="echo 3 > /proc/sys/vm/drop_caches; "
    echo "ALOG pre $(on "$A" 20 "$ALOG" | tr '\n' ' ')" >> "$OUT/ba_$1.txt"
    on "$B" 60 "${pre}python3 -c '$PYAV' $2 $ATTR_N" >> "$OUT/ba_$1.txt"
    echo "ALOG post $(on "$A" 20 "$ALOG" | tr '\n' ' ')" >> "$OUT/ba_$1.txt"
    grep '^AVERIFY' "$OUT/ba_$1.txt" | tail -1 | grep -q ' bad=0 dbad=0 ' || keepk "g$1_v$(grep -c '^AVERIFY' "$OUT/ba_$1.txt")"
}
on "$A" 20 "echo -1 > $P/dbg_iflush_fork_stale_ptr_fork; echo $INJ > $P/dbg_iflush_fork_stale_ptr_n; cat $P/dbg_iflush_fork_stale_ptr_n" > "$OUT/inject_armed.txt"
c1a=$(on "$A" 20 "$CNT")

vbad=0; nverify=0
d="$MNT/ifb_${LABEL}_$$"
on "$A" 20 "mkdir -p $d" > /dev/null
for i in $(seq "$FILES"); do
    f="$d/f$i"
    for ph in "0 16" "16 112" "112 144"; do
        set -- $ph
        on "$A" 60 "python3 -c '$PYW' $f $1 $2" >> "$OUT/a_$i.txt"
        on "$B" 60 "python3 -c '$PYV' $f $2" >> "$OUT/b_$i.txt"
    done
    on "$B" 60 "echo 3 > /proc/sys/vm/drop_caches; python3 -c '$PYV' $f 144" >> "$OUT/b_$i.txt"
done
# phase 3, the REPAIR (D-IFLUSH-UNLOGGED-BTREE-ROOT-POINTERS-NEVER-REPAIRED): phases 0-2 flush roots that were just
# logged (DBROOT), so an injected flip there is put back, never repaired.  Here A makes a core-only change to each
# btree-format file (touch -m: timestamps, the core logged and the root not), and B's cold read makes A flush the
# inode with its root UNLOGGED, the path the 0.75.46 repair exists for.  An I arm arms one injection per file right
# before: the staged root's first pointer is flipped, the audit must report it (logged=0 injected=1) and re-encode the
# root, and B's cold re-read must still find every block; a flip that reached the platter reads as bad blocks.  A C
# arm does the same with nothing armed: no hit on an unlogged correct root.
cmid=$(on "$A" 20 "$CNT")
core_consumed=0
for i in $(seq "$FILES"); do
    f="$d/f$i"
    if [ "$INJ" != 0 ]; then
        on "$A" 20 "echo 1 > $P/dbg_iflush_fork_stale_ptr_n; touch -m $f; echo TOUCHED" >> "$OUT/a_$i.txt"
    else
        on "$A" 20 "touch -m $f; echo TOUCHED" >> "$OUT/a_$i.txt"
    fi
    on "$B" 60 "echo 3 > /proc/sys/vm/drop_caches; python3 -c '$PYV' $f 144" >> "$OUT/b_$i.txt"
    if [ "$INJ" != 0 ]; then
        l3=$(on "$A" 20 "cat $P/dbg_iflush_fork_stale_ptr_n")
        [ "$l3" = 0 ] && core_consumed=$((core_consumed + 1))
        echo "PHASE3 armed=1 left=${l3:-?}" >> "$OUT/a_$i.txt"
    fi
done
# the ATTR FORK (the same loop in mxfs_iflush_fork_publish, reached through XFS_DFORK_APTR, the attr fork's own size
# and XFS_ILOG_ABROOT, none of which a data-fork root executes): per file, A writes ATTR_N remote xattrs interleaved
# with data blocks, B verifies (A flushes the attr root logged), B verifies cold, then the phase-3 shape: a core-only
# change and B's cold verify, so the attr root is flushed UNLOGGED.  An I arm keeps one injection for the attr fork
# (dbg_iflush_fork_stale_ptr_fork=1) right before it: the audit must report fork=1 logged=0 injected=1 and re-encode
# the root, and B's cold read of every xattr must still match.
cattr0=$(on "$A" 20 "$CNT")
attr_consumed=0; aunsup=0
for i in $(seq "$ATTR_FILES"); do
    g="$d/g$i"
    on "$A" 60 "python3 -c '$PYA' $g $ATTR_N" >> "$OUT/aa_$i.txt"
    grep -q '^AWRITE_UNSUPPORTED' "$OUT/aa_$i.txt" && { aunsup=1; break; }
    averify "$i" "$g" 0
    averify "$i" "$g" 1
    if [ "$INJ" != 0 ]; then
        on "$A" 20 "echo 1 > $P/dbg_iflush_fork_stale_ptr_fork; echo 1 > $P/dbg_iflush_fork_stale_ptr_n; touch -m $g; echo TOUCHED" >> "$OUT/aa_$i.txt"
    else
        on "$A" 20 "touch -m $g; echo TOUCHED" >> "$OUT/aa_$i.txt"
    fi
    averify "$i" "$g" 1
    if [ "$INJ" != 0 ]; then
        la3=$(on "$A" 20 "cat $P/dbg_iflush_fork_stale_ptr_n; echo 0 > $P/dbg_iflush_fork_stale_ptr_n; echo -1 > $P/dbg_iflush_fork_stale_ptr_fork" | head -1)
        [ "$la3" = 0 ] && attr_consumed=$((attr_consumed + 1))
        echo "ATTRPHASE3 armed=1 left=${la3:-?}" >> "$OUT/aa_$i.txt"
    fi
done
on "$A" 20 "echo 0 > $P/dbg_iflush_fork_stale_ptr_n; echo -1 > $P/dbg_iflush_fork_stale_ptr_fork" > /dev/null
cattr1=$(on "$A" 20 "$CNT")
nverify_attr=0
if [ "$aunsup" = 0 ]; then
    for i in $(seq "$ATTR_FILES"); do
        nv=$(grep -c '^AVERIFY' "$OUT/ba_$i.txt" 2>/dev/null); nverify_attr=$((nverify_attr + nv))
        [ "$nv" = 3 ] || vbad=$((vbad + 1))
        vbad=$((vbad + $(grep '^AVERIFY' "$OUT/ba_$i.txt" 2>/dev/null | grep -cv 'bad=0 dbad=0')))
        grep -q '^AWROTE' "$OUT/aa_$i.txt" || vbad=$((vbad + 1))
        grep -q '^TOUCHED' "$OUT/aa_$i.txt" || vbad=$((vbad + 1))
    done
fi
for i in $(seq "$FILES"); do
    nv=$(grep -c '^VERIFY' "$OUT/b_$i.txt"); nverify=$((nverify + nv))
    [ "$nv" = 5 ] || vbad=$((vbad + 1))
    grep -q '^TOUCHED' "$OUT/a_$i.txt" || vbad=$((vbad + 1))
    vbad=$((vbad + $(grep '^VERIFY' "$OUT/b_$i.txt" | grep -cv 'bad=0 holebad=0')))
    nw=$(grep -c '^WROTE' "$OUT/a_$i.txt"); [ "$nw" = 3 ] || vbad=$((vbad + 1))
done
c2a=$(on "$A" 20 "$CNT"); c2b=$(on "$B" 20 "$CNT")
on "$A" 20 "echo 0 > $P/dbg_iflush_fork_stale_ptr_n" > /dev/null
on "$A" 30 "rm -rf $d" > /dev/null
on "$A" 30 "dmesg | sed -n '/$MARK/,\$p'" > "$OUT/kmsg_a.txt"
on "$B" 30 "dmesg | sed -n '/$MARK/,\$p'" > "$OUT/kmsg_b.txt"
printf 'a pre=%s\na armed=%s\na before-phase3=%s\na post=%s\nb pre=%s\nb post=%s\n' "$c0a" "$c1a" "$cmid" "$c2a" "$c0b" "$c2b" > "$OUT/counters.txt"

aud=$(( $(num iflush_fork_btree_audits "$c2a") - $(num iflush_fork_btree_audits "$c1a") ))
audb=$(( $(num iflush_fork_btree_audits "$c2b") - $(num iflush_fork_btree_audits "$c0b") ))
old=$(( $(num iflush_fork_btree_oldfire "$c2a") - $(num iflush_fork_btree_oldfire "$c1a") ))
hits=$(( $(num iflush_fork_stale_total "$c2a") - $(num iflush_fork_stale_total "$c1a") ))
hitsb=$(( $(num iflush_fork_stale_total "$c2b") - $(num iflush_fork_stale_total "$c0b") ))
# injections consumed: phases 0-2 (armed INJ, what was left before phase 3), plus one per file in phase 3
armed=$(num dbg_iflush_fork_stale_ptr_n "$c1a"); left=$(num dbg_iflush_fork_stale_ptr_n "$cmid")
consumed12=$(( ${armed:-0} - ${left:-0} ))
consumed=$(( consumed12 + core_consumed + attr_consumed ))
# attr-fork btree roots audited on A during the attr section (exposure of the attr path)
aaud=$(( $(num iflush_fork_attr_btree_audits "$cattr1") - $(num iflush_fork_attr_btree_audits "$cattr0") ))
# the repair path itself: an injected flip reported on an UNLOGGED root, per fork (lines are rate-limited, so >= 1 is
# asked, not one per file; the cold re-read of every file decides whether any flip reached the platter)
lrep=$(grep -a 'P-IFLUSH-FORK-STALE.*fork=0 .*injected=1' "$OUT/kmsg_a.txt" | grep -ac 'logged=0')
lrepa=$(grep -a 'P-IFLUSH-FORK-STALE.*fork=1 .*injected=1' "$OUT/kmsg_a.txt" | grep -ac 'logged=0')
la=$(grep -ac 'P-IFLUSH-FORK-STALE' "$OUT/kmsg_a.txt"); lb=$(grep -ac 'P-IFLUSH-FORK-STALE' "$OUT/kmsg_b.txt")
linj=$(grep -ac 'P-IFLUSH-FORK-STALE.*injected=1' "$OUT/kmsg_a.txt")
lnot=$(grep -a 'P-IFLUSH-FORK-STALE' "$OUT/kmsg_a.txt" "$OUT/kmsg_b.txt" | grep -vc 'injected=1')
grep -a 'P-IFLUSH-FORK-STALE' "$OUT/kmsg_a.txt" "$OUT/kmsg_b.txt" > "$OUT/stale_lines.txt"
m="srcversion=$SRCV_A files=$FILES btree_audits_a=$aud btree_audits_b=$audb oldfire_a=$old hits_a=$hits hits_b=$hitsb injected_armed=${armed:-?} consumed=$consumed consumed_logged_phases=$consumed12 consumed_unlogged_phase3=$core_consumed consumed_attr=$attr_consumed attr_files=$ATTR_FILES attr_btree_audits_a=$aaud attr_unsupported=$aunsup lines_unlogged_repaired_data=$lrep lines_unlogged_repaired_attr=$lrepa lines_a=$la lines_b=$lb lines_injected=$linj lines_not_injected=$lnot verifies=$nverify attr_verifies=$nverify_attr verify_bad=$vbad"
echo "$m" > "$OUT/summary.txt"
[ "$aud" -ge "$FILES" ] || result VACUOUS "$m (fewer btree-root audits on A than files)" 3
[ "$aunsup" = 0 ] || result VACUOUS "$m (the mount refused user xattrs: no attr fork was made)" 3
[ "$aaud" -ge "$ATTR_FILES" ] || result VACUOUS "$m (fewer attr-fork btree-root audits on A than attr files: the attr forks did not go btree)" 3
if [ "$INJ" = 0 ]; then
    [ "$hits" = 0 ] && [ "$hitsb" = 0 ] && [ "$la" = 0 ] && [ "$lb" = 0 ] && [ "$vbad" = 0 ] && result PASS "$m"
    result FAIL "$m" 1
fi
[ "$core_consumed" -ge 1 ] || result VACUOUS "$m (no phase-3 injection was consumed: the unlogged-root repair was never exercised)" 3
[ "$attr_consumed" -ge 1 ] || result VACUOUS "$m (no attr-fork injection was consumed: the attr root's compare and repair were never exercised)" 3
[ "$consumed" -ge 1 ] && [ "$hits" = "$consumed" ] && [ "$hitsb" = 0 ] && [ "$lnot" = 0 ] && [ "$vbad" = 0 ] \
    || result FAIL "$m" 1
# every injection was reported and every read was clean; the repair is shown only by a report on an unlogged root
[ "$lrep" -ge 1 ] || result VACUOUS "$m (no injected hit on an UNLOGGED data root was logged: the core-only change logged the root too, or the rate limit dropped every such line; the repair path is not shown)" 3
[ "$lrepa" -ge 1 ] || result VACUOUS "$m (no injected hit on an UNLOGGED attr root was logged: the attr repair path is not shown)" 3
result PASS "$m"
