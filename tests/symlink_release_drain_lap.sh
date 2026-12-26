#!/bin/bash
# tests/symlink_release_drain_lap.sh <label> <target|attr|both> -- 2-node reproducer for the symlink members of the
# release-drain class:
#   D-SYMLINK-REMOTE-TARGET-BLOCK-NOT-LANDED-BEFORE-THE-EX-RELEASE  (part 'target')
#   D-SYMLINK-ATTR-FORK-BLOCKS-NOT-LANDED-BEFORE-THE-EX-RELEASE     (part 'attr')
#
# The class: an inode-owned metadata block that the holder logged but never wrote is still only in its memory and
# AIL when a peer is granted the inode; the peer reads the platter.  The EX release drain lands the inode item, the
# bmbt, the directory blocks and (for files and directories) the attr tree, but its release block
# (mxfs_bast_flush_inode_core_for_release, xfs/xfs_mxfs_bast.c) admits only regular files, directories and freed
# inodes, and no release scan matches a symlink's remote target block (xfs_symlink_buf_ops).  For S_ISLNK the release
# forces the log and waits for the inode's own log item only.  tests/release_drain_coverage_check.sh lists both gaps.
#
# Modelled on the attr-only lap of tests/iflush_fork_btree_audit_lap.sh, which reproduced the file/directory sibling
# (D-2CAW-PEER-XATTR-READS-FAIL-UNTIL-THE-WRITER-FLUSHES): the writer changes and syncs, the peer reads cold under the
# lock, before any writer flush.  Per part, on the pool's first two nodes A and B:
#   target: ROUNDS (4) rounds; each, A makes a fresh directory with NL (32) symlinks whose targets are TLEN (1000)
#           bytes (remote: an inline target fits in the inode's literal area, ~330 bytes at 512-byte inodes), fsyncs
#           the directory and syncs the filesystem (log forced; nothing written in place); then B drops its caches
#           and readlinks every link, comparing each target byte for byte.  A's lstat st_blocks per link proves the
#           target is remote (st_blocks > 0).
#   attr:   ATTR_FILES (4) symlinks with a short (inline) target; on each A sets 2 x ATTR_N (40) trusted.* xattrs with
#           8 KiB values (remote values, attr leaf and node blocks, and an attr fork past its inline extent count)
#           through lsetxattr, removes every even one and syncs; then B drops its caches and lgetxattrs every name:
#           each odd one must hold its pattern and each even one must be gone (ENODATA).
# Around each of B's reads A's log head and tail are read (/sys/fs/mxfs/<dev>/log/): a tail behind the head that B's
# read does not move means A's AIL still held logged items when B was granted the inode -- the window this class
# needs.  Both nodes' kernel logs since the lap's mark are kept the moment a read goes bad, and at the end.
#
# READ, written before any lap runs:
#   VACUOUS (exit 3): a node lacks the mount, srcversions differ, a target round made fewer than NL remote targets,
#     or the mount refused trusted.* xattrs on a symlink (attr part).
#   REPRODUCED (exit 1): any SVERIFY or AVERIFY line with bad > 0.  For the record's evidence take the failing read's
#     errno/bytes (first=), A's ALOG pre/post around it (tail behind head?), and the kept kernel logs (B's verifier
#     line names the block).  An oops, BUG or hung task in either node's log is reported in the RESULT and stops the
#     work first.
#   NOT EXPOSED (exit 0): every read clean.  This is not a disproof: the window needs A's AIL to still hold the
#     blocks at B's grant; reads_with_tail_behind says how many of B's reads found it open.  A clean lap with that
#     count at 0 measured nothing.
# Bounds: each ssh step is capped (A's writes and B's reads at 60 s, counter reads at 20 s).  Native XFS creates 32
# symlinks or sets 80 8 KiB xattrs in well under a second; the lap's ~45 ssh steps at ~0.46 s each are ~21 s, so a
# correct build finishes in ~30 s.  A bad read may cost seconds (the sibling's EUCLEAN reads cost ~5.4 s per verify);
# the evidence is written as each step happens, so a lap killed at its queue bound is graded from its files.
set -u
cd "$(dirname "$0")/.." || exit 2
# Added for the verification (director's ruling, 2026-11-10, after lapq_slk1/slk2 measured every symlink release
# admitted but nothing unwritten: B's lookup forces A's directory release first, whose xfs_ail_push_all lands the
# symlink's blocks):
#   attrc:  the attr part with B caching the symlink first: A creates a short-target symlink and syncs, B lstats it
#           (and lists its xattrs, none), then A sets the 2 x ATTR_N xattrs, removes the even ones and syncs, then B
#           lgetxattrs without dropping its caches.  B then needs only the symlink's inode lock, so no directory
#           release precedes the symlink's.  Files c_<i>.txt.
#   tc:     target then attrc.
#   INJECT=<bits> (default 0): arm the TEST-ONLY dbg_symlink_aildefer on A for the target part only (1 = xfsaild
#           refuses symlink target buffers, so they are still dirty in the AIL at the symlink's release unless the
#           release drain writes them); re-armed before each round (each arming lasts 60 s), disarmed after the part.
LABEL=${1:?usage: $0 <label> <target|attr|attrc|both|tc>}
PART=${2:?usage: $0 <label> <target|attr|attrc|both|tc>}
case $PART in target|attr|attrc|both|tc) ;; *) echo "part must be target, attr, attrc, both or tc" >&2; exit 2 ;; esac
#   ATTRC_INJECT=<bits> (default 0): the same injector for the attrc part (2 = attr leaf/node/remote buffers),
#           armed on A before each symlink's xattr write and disarmed after B's read of it.
#   The injector holds each buffer for 5 s from its first refused push (lapq_slk3: an unbounded hold piled refused
#   items past xfsaild's stuck limit and wedged every inode drain behind them).
INJECT=${INJECT:-0}
case $INJECT in 0|1|2|3) ;; *) echo "INJECT must be 0..3" >&2; exit 2 ;; esac
ATTRC_INJECT=${ATTRC_INJECT:-0}
case $ATTRC_INJECT in 0|1|2|3) ;; *) echo "ATTRC_INJECT must be 0..3" >&2; exit 2 ;; esac
ROUNDS=${ROUNDS:-4}
NL=${NL:-32}
TLEN=${TLEN:-1000}
ATTR_FILES=${ATTR_FILES:-4}
ATTR_N=${ATTR_N:-40}
MNT=${MXFS_MNT:-/mnt/shared}
NODES=${MXFS_NODE_LIST:?run from a lap queue with '#@pool 2'}
A=${NODES%%,*}; REST=${NODES#*,}; B=${REST%%,*}
[ -n "$B" ] && [ "$B" != "$A" ] || { echo "need two pool nodes in MXFS_NODE_LIST"; exit 2; }
[ "$TLEN" -gt 400 ] && [ "$TLEN" -le 1024 ] || { echo "TLEN must be 401..1024 (remote, within XFS_SYMLINK_MAXLEN)"; exit 2; }
SSH=tools/mxfs_sshpass.sh
OUT=/mxfs/evidence/symlink_release_drain/${LABEL}_$(date -u +%Y%m%dT%H%M%SZ)
mkdir -p "$OUT"
on() { timeout "$2" "$SSH" "$1" "$3" < /dev/null 2>&1 | grep -av -E 'Warning: Permanently|Unauthorized access|authorized user|^$'; }
result() { echo "RESULT: $1 label=$LABEL part=$PART a=$A b=$B $2 evidence=$OUT"; exit "${3:-0}"; }

# A's symlink writer: NL links in directory d, link j's target is TLEN bytes unique to (round, j); fsync the
# directory, sync the filesystem, report how many targets are remote (lstat st_blocks > 0)
PYS='import os,sys,time
d,r,n,tl=sys.argv[1],int(sys.argv[2]),int(sys.argv[3]),int(sys.argv[4])
def tgt(j):
    s=os.path.basename(os.path.dirname(d)).encode()+b"|"; k=0
    while len(s)<tl: s+=b"/r%02dj%03dk%03d_%s"%(r,j,k,b"x"*36); k+=1
    return s[:tl]
t=time.time(); os.mkdir(d)
for j in range(n): os.symlink(tgt(j),os.path.join(d,"l%03d"%j))
fd=os.open(d,os.O_RDONLY|os.O_DIRECTORY); os.fsync(fd); os.close(fd); os.sync()
rem=sum(1 for j in range(n) if os.lstat(os.path.join(d,"l%03d"%j)).st_blocks>0)
print("SWROTE r=%d n=%d remote=%d dino=%d ms=%d"%(r,n,rem,os.stat(d).st_ino,(time.time()-t)*1000),flush=True)'
# B's symlink verifier: readlink every link and compare
PYSV='import os,sys,time,errno
d,r,n,tl=sys.argv[1],int(sys.argv[2]),int(sys.argv[3]),int(sys.argv[4])
def tgt(j):
    s=os.path.basename(os.path.dirname(d)).encode()+b"|"; k=0
    while len(s)<tl: s+=b"/r%02dj%03dk%03d_%s"%(r,j,k,b"x"*36); k+=1
    return s[:tl]
t=time.time(); bad=0; why={}; first=[]
for j in range(n):
    p=os.path.join(d.encode(),b"l%03d"%j); t1=time.time()
    try:
        v=os.readlink(p)
        rr="" if v==tgt(j) else "wrong len=%d head=%r"%(len(v),v[:24])
    except OSError as e:
        rr="%s"%errno.errorcode.get(e.errno,e.errno)
    if rr:
        bad+=1; c=rr.split(" ")[0]; why[c]=why.get(c,0)+1
        if len(first)<5: first.append("l%03d:%s:%dms"%(j,rr,(time.time()-t1)*1000))
print("SVERIFY r=%d n=%d bad=%d ms=%d why=%s first=%s"%(r,n,bad,(time.time()-t)*1000,",".join("%s:%d"%x for x in sorted(why.items())) or "-","|".join(first) or "-"),flush=True)'
# A's symlink-attr writer: a symlink with a short target, 2n remote trusted.* xattrs set through the link itself,
# every even one removed, then sync
PYA='import os,sys,time,errno
f,n=sys.argv[1],int(sys.argv[2])
t=time.time(); os.symlink("short-target",f)
try:
    for j in range(2*n):
        os.setxattr(f,"trusted.v%03d"%j,((os.path.basename(os.path.dirname(os.path.dirname(f))).encode()+b":%07d|"%j)*1024)[:8192],follow_symlinks=False)
    for j in range(0,2*n,2):
        os.removexattr(f,"trusted.v%03d"%j,follow_symlinks=False)
except OSError as e:
    if e.errno in (errno.EPERM,errno.ENOTSUP,errno.EOPNOTSUPP): print("AWRITE_UNSUPPORTED %s"%e,flush=True); sys.exit(0)
    raise
os.sync(); print("AWROTE ino=%d n=%d ms=%d"%(os.lstat(f).st_ino,n,(time.time()-t)*1000),flush=True)'
# B's symlink-attr verifier
PYAV='import os,sys,time,errno
f,n=sys.argv[1],int(sys.argv[2])
t=time.time(); bad=0; lbad=0; why={}; first=[]
for j in range(2*n):
    k="trusted.v%03d"%j; t1=time.time()
    try:
        v=os.getxattr(f,k,follow_symlinks=False)
        if j%2==0: r="present-but-removed len=%d"%len(v)
        elif v!=((os.path.basename(os.path.dirname(os.path.dirname(f))).encode()+b":%07d|"%j)*1024)[:8192]: r="wrong len=%d head=%r"%(len(v),v[:16])
        else: r=""
    except OSError as e:
        r="" if (j%2==0 and e.errno==errno.ENODATA) else "%s(%s)"%(errno.errorcode.get(e.errno,e.errno),"removed" if j%2==0 else "live")
    if r:
        bad+=1; c=r.split(" ")[0].split("(")[0]; why[c]=why.get(c,0)+1
        if len(first)<5: first.append("%s:%s:%dms"%(k,r,(time.time()-t1)*1000))
try:
    if os.readlink(f)!="short-target": lbad+=1
except OSError as e: lbad+=1; first.append("readlink:%s"%errno.errorcode.get(e.errno,e.errno))
print("AVERIFY n=%d bad=%d lbad=%d ms=%d why=%s first=%s"%(n,bad+lbad,lbad,(time.time()-t)*1000,",".join("%s:%d"%x for x in sorted(why.items())) or "-","|".join(first) or "-"),flush=True)'
# attrc: A's create step, B's cache step, A's xattr step (the PYA writer split around B's lstat)
PYAC1='import os,sys
f=sys.argv[1]; os.symlink("short-target",f); os.sync(); print("ACREATED ino=%d"%os.lstat(f).st_ino,flush=True)'
PYBC='import os,sys
f=sys.argv[1]; st=os.lstat(f); print("BCACHE ino=%d xattrs=%d"%(st.st_ino,len(os.listxattr(f,follow_symlinks=False))),flush=True)'
PYAC2='import os,sys,time,errno
f,n=sys.argv[1],int(sys.argv[2])
t=time.time()
try:
    for j in range(2*n):
        os.setxattr(f,"trusted.v%03d"%j,((os.path.basename(os.path.dirname(os.path.dirname(f))).encode()+b":%07d|"%j)*1024)[:8192],follow_symlinks=False)
    for j in range(0,2*n,2):
        os.removexattr(f,"trusted.v%03d"%j,follow_symlinks=False)
except OSError as e:
    if e.errno in (errno.EPERM,errno.ENOTSUP,errno.EOPNOTSUPP): print("AWRITE_UNSUPPORTED %s"%e,flush=True); sys.exit(0)
    raise
os.sync(); print("AWROTE ino=%d n=%d ms=%d"%(os.lstat(f).st_ino,n,(time.time()-t)*1000),flush=True)'

for n in "$A" "$B"; do
    on "$n" 20 "grep -c ' $MNT mxfs ' /proc/mounts" | grep -q '^[1-9]' || result VACUOUS "stage=pre: $MNT not mounted on $n" 3
done
SRCV_A=$(on "$A" 20 "cat /sys/module/mxfs/srcversion"); SRCV_B=$(on "$B" 20 "cat /sys/module/mxfs/srcversion")
[ -n "$SRCV_A" ] && [ "$SRCV_A" = "$SRCV_B" ] || result VACUOUS "stage=pre: srcversion differs or is unreadable a=$SRCV_A b=$SRCV_B" 3
MARK="SLK-$LABEL-$$"
on "$A" 20 "echo $MARK > /dev/kmsg" > /dev/null; on "$B" 20 "echo $MARK > /dev/kmsg" > /dev/null
keepk() { on "$A" 30 "dmesg | sed -n '/$MARK/,\$p'" > "$OUT/kmsg_a_$1.txt"; on "$B" 30 "dmesg | sed -n '/$MARK/,\$p'" > "$OUT/kmsg_b_$1.txt"; }
# A's log head and tail, the attr drain's counters, and the symlink drain's switches and counters:
# symlink_release_count=1 (control) or symlink_release_drain=1 (fix) admits a symlink EX release, which then counts
# symlink_release_undrained when it found target/attr/bmbt blocks unwritten; the fix also counts the blocks it wrote
# in symlink_release_written.  With both switches 0 a symlink release moves none of them.
ALOG="for d in /sys/fs/mxfs/*/log; do [ -r \$d/log_tail_lsn ] && echo \"\${d%/log} head=\$(cat \$d/log_head_lsn) tail=\$(cat \$d/log_tail_lsn)\"; done; for x in attr_release_drain attr_release_undrained attr_release_written symlink_release_count symlink_release_drain symlink_release_seen symlink_release_admitted symlink_release_undrained symlink_release_written dbg_symlink_aildefer dbg_symlink_aildefer_hits; do printf '%s=%s ' \$x \$(cat /sys/module/mxfs/parameters/\$x 2>/dev/null || echo missing); done"
# bread <file> <tag> <B command> [nodrop]: A's ALOG, B's cold read, A's ALOG; keep the logs if the read went bad.
# nodrop (attrc): B keeps its caches, so the symlink's dentry it cached stays and no lookup precedes the read
bread() {
    local drop="echo 3 > /proc/sys/vm/drop_caches; "
    [ "${4:-}" = nodrop ] && drop=""
    echo "ALOG pre $(on "$A" 20 "$ALOG" | tr '\n' ' ')" >> "$1"
    on "$B" 60 "$drop$3" >> "$1"
    echo "ALOG post $(on "$A" 20 "$ALOG" | tr '\n' ' ')" >> "$1"
    grep -E '^(SVERIFY|AVERIFY)' "$1" | tail -1 | grep -q ' bad=0 ' || keepk "$2"
}
d="$MNT/slk_${LABEL}_$$"
on "$A" 20 "mkdir -p $d && echo MKDIR_OK" | grep -q MKDIR_OK || result VACUOUS "stage=pre: cannot make $d on $A" 3

AIL_PARAM=/sys/module/mxfs/parameters/dbg_symlink_aildefer
if [ "$PART" = target ] || [ "$PART" = both ] || [ "$PART" = tc ]; then
    for r in $(seq "$ROUNDS"); do
        if [ "$INJECT" != 0 ]; then
            echo "INJECT arm=$INJECT $(on "$A" 20 "echo $INJECT > $AIL_PARAM && echo readback=\$(cat $AIL_PARAM)" | tr '\n' ' ')" >> "$OUT/t_$r.txt"
        fi
        on "$A" 60 "python3 -c '$PYS' $d/t$r $r $NL $TLEN" >> "$OUT/t_$r.txt"
        bread "$OUT/t_$r.txt" "t$r" "python3 -c '$PYSV' $d/t$r $r $NL $TLEN"
    done
    if [ "$INJECT" != 0 ]; then
        echo "INJECT disarm $(on "$A" 20 "echo 0 > $AIL_PARAM && echo readback=\$(cat $AIL_PARAM)" | tr '\n' ' ')" >> "$OUT/t_$ROUNDS.txt"
    fi
fi
aunsup=0
if [ "$PART" = attrc ] || [ "$PART" = tc ]; then
    on "$A" 20 "mkdir -p $d/c && sync" > /dev/null
    for i in $(seq "$ATTR_FILES"); do
        on "$A" 60 "python3 -c '$PYAC1' $d/c/s$i" >> "$OUT/c_$i.txt"
        on "$B" 60 "python3 -c '$PYBC' $d/c/s$i" >> "$OUT/c_$i.txt"
        if [ "$ATTRC_INJECT" != 0 ]; then
            echo "INJECT arm=$ATTRC_INJECT $(on "$A" 20 "echo $ATTRC_INJECT > $AIL_PARAM && echo readback=\$(cat $AIL_PARAM)" | tr '\n' ' ')" >> "$OUT/c_$i.txt"
        fi
        on "$A" 60 "python3 -c '$PYAC2' $d/c/s$i $ATTR_N" >> "$OUT/c_$i.txt"
        grep -q '^AWRITE_UNSUPPORTED' "$OUT/c_$i.txt" && { aunsup=1; break; }
        bread "$OUT/c_$i.txt" "c$i" "python3 -c '$PYAV' $d/c/s$i $ATTR_N" nodrop
        if [ "$ATTRC_INJECT" != 0 ]; then
            echo "INJECT disarm $(on "$A" 20 "echo 0 > $AIL_PARAM && echo readback=\$(cat $AIL_PARAM)" | tr '\n' ' ')" >> "$OUT/c_$i.txt"
        fi
    done
fi
if [ "$PART" = attr ] || [ "$PART" = both ]; then
    on "$A" 20 "mkdir -p $d/a" > /dev/null
    for i in $(seq "$ATTR_FILES"); do
        on "$A" 60 "python3 -c '$PYA' $d/a/s$i $ATTR_N" >> "$OUT/a_$i.txt"
        grep -q '^AWRITE_UNSUPPORTED' "$OUT/a_$i.txt" && { aunsup=1; break; }
        bread "$OUT/a_$i.txt" "a$i" "python3 -c '$PYAV' $d/a/s$i $ATTR_N"
    done
fi
on "$A" 30 "dmesg | sed -n '/$MARK/,\$p'" > "$OUT/kmsg_a.txt"
on "$B" 30 "dmesg | sed -n '/$MARK/,\$p'" > "$OUT/kmsg_b.txt"
# The files stay (the next prep reformats the volume).  Removing them freed blocks B had read and cached, a later arm
# reallocated those blocks, and B served the new inode's reads from its stale buffers (lapq_slk4:
# D-PEER-CACHED-METADATA-BUFFER-SURVIVES-THE-HOLDERS-FREE-AND-REUSE-OF-ITS-BLOCK), which confounds this lap's
# verdict; that defect has its own reproducer.  Contents are also salted with this run's directory name
# (slk_<label>_<pid>), so a buffer cached in another arm can never pass as the right bytes.

# grade
nreads=0; sbad=0; abad=0; cbad=0; nonremote=0; swrote=0; awrote=0; cwrote=0
# reads whose pre-read ALOG on A had a tail behind its head
tb=0
for f in "$OUT"/t_*.txt "$OUT"/a_*.txt "$OUT"/c_*.txt; do
    [ -r "$f" ] || continue
    while read -r line; do
        h=$(sed -n 's/.* head=\([^ ]*\) tail=\([^ ]*\).*/\1/p' <<<"$line"); tl=$(sed -n 's/.* head=\([^ ]*\) tail=\([^ ]*\).*/\2/p' <<<"$line")
        [ -n "$h" ] && [ "$h" != "$tl" ] && tb=$((tb + 1))
    done < <(grep '^ALOG pre' "$f")
done
for r in $(seq "$ROUNDS"); do
    f="$OUT/t_$r.txt"; [ -r "$f" ] || continue
    grep -q '^SWROTE' "$f" && swrote=$((swrote + 1))
    rem=$(sed -n 's/^SWROTE .* remote=\([0-9]*\).*/\1/p' "$f" | tail -1)
    [ -n "$rem" ] && [ "$rem" -lt "$NL" ] && nonremote=$((nonremote + 1))
    nreads=$((nreads + $(grep -c '^SVERIFY' "$f")))
    sbad=$((sbad + $(grep '^SVERIFY' "$f" | grep -cv ' bad=0 ')))
done
for i in $(seq "$ATTR_FILES"); do
    f="$OUT/a_$i.txt"; [ -r "$f" ] || continue
    grep -q '^AWROTE' "$f" && awrote=$((awrote + 1))
    nreads=$((nreads + $(grep -c '^AVERIFY' "$f")))
    abad=$((abad + $(grep '^AVERIFY' "$f" | grep -cv ' bad=0 ')))
done
for i in $(seq "$ATTR_FILES"); do
    f="$OUT/c_$i.txt"; [ -r "$f" ] || continue
    grep -q '^AWROTE' "$f" && grep -q '^BCACHE' "$f" && cwrote=$((cwrote + 1))
    nreads=$((nreads + $(grep -c '^AVERIFY' "$f")))
    cbad=$((cbad + $(grep '^AVERIFY' "$f" | grep -cv ' bad=0 ')))
done
. tests/lib/oops_count.sh
census_a=$(oops_census "$OUT/kmsg_a.txt" 2>/dev/null); census_b=$(oops_census "$OUT/kmsg_b.txt" 2>/dev/null)
hung=$(cat "$OUT"/kmsg_a.txt "$OUT"/kmsg_b.txt 2>/dev/null | grep -ac 'blocked for more than')
corrupt=$(cat "$OUT"/kmsg_b.txt 2>/dev/null | grep -acE 'Metadata (corruption|CRC error) detected')
m="srcversion=$SRCV_A inject=$INJECT attrc_inject=$ATTRC_INJECT rounds=$ROUNDS nl=$NL tlen=$TLEN target_rounds_written=$swrote rounds_not_all_remote=$nonremote attr_files=$ATTR_FILES attr_written=$awrote attrc_written=$cwrote attr_unsupported=$aunsup reads=$nreads target_reads_bad=$sbad attr_reads_bad=$abad attrc_reads_bad=$cbad reads_with_tail_behind=$tb b_metadata_errors=$corrupt hung=$hung a:[$census_a] b:[$census_b]"
echo "$m" > "$OUT/summary.txt"
case $PART in target|both|tc)
    [ "$swrote" = "$ROUNDS" ] || result VACUOUS "$m (A wrote $swrote of $ROUNDS target rounds)" 3
    [ "$nonremote" = 0 ] || result VACUOUS "$m (some targets were inline: the remote block was not made)" 3 ;;
esac
case $PART in attr|both)
    [ "$aunsup" = 0 ] || result VACUOUS "$m (the mount refused trusted.* xattrs on a symlink)" 3
    [ "$awrote" = "$ATTR_FILES" ] || result VACUOUS "$m (A wrote $awrote of $ATTR_FILES attr symlinks)" 3 ;;
esac
case $PART in attrc|tc)
    [ "$aunsup" = 0 ] || result VACUOUS "$m (the mount refused trusted.* xattrs on a symlink)" 3
    [ "$cwrote" = "$ATTR_FILES" ] || result VACUOUS "$m (A wrote and B cached $cwrote of $ATTR_FILES attrc symlinks)" 3 ;;
esac
[ $((sbad + abad + cbad)) -gt 0 ] && result REPRODUCED "$m" 1
result NOT_EXPOSED "$m"
