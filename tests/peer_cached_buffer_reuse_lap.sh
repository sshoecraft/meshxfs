#!/bin/bash
# tests/peer_cached_buffer_reuse_lap.sh <label> -- one arm of the reproducer for
# D-PEER-CACHED-METADATA-BUFFER-SURVIVES-THE-HOLDERS-FREE-AND-REUSE-OF-ITS-BLOCK.
#
# The defect: node B keeps cached metadata buffers of an inode's remote attr values (and a symlink's remote target)
# after its tenure on that inode ends; node A then frees the inode, reallocates the blocks to a new inode, and B's
# read of the NEW inode is served the previous life's cached image (lapq_slk4 slk4fa1: EUCLEAN 'remote attribute
# header mismatch' naming the old owner, with no disk read of those addresses on B).
#
# Per round r (ROUNDS, default 3), on the pool's first two nodes A and B:
#   1. A makes a fresh directory with NF (4) files, each with 2 x NATTR (40) remote user.* xattrs of 8 KiB salted 'O<r>'
#      with every even one removed (so leaf, node and remote value blocks exist), and NL (16) symlinks with 1000-byte
#      targets salted '/O<r>'; fsync and sync.  A prints each file's attr-fork extents (FIEMAP_FLAG_XATTR).
#   2. B drops its caches and reads every value and target: all must read the OLD bytes (this caches them on B).
#   3. A removes those files and symlinks (EX on each: B's tenures end), syncs, then makes NEW files and symlinks in
#      the same directory with the same layout, salted 'N<r>'; fsync and sync; prints the new files' attr extents.
#   4. B reads every new value and target WITHOUT dropping its caches: what B serves from a buffer cached in step 2 at
#      a reused address reads stale (the old salt) or EUCLEAN (the old owner in the header).
# Counters read on B around the arm: tenure_attrlnk_evicted, tenure_attrlnk_localwork, tenure_end_evict_attrlnk.
#
# READ, written before any lap runs (the queue header carries the arm A/B READ):
#   VACUOUS (exit 3): pre-stage failures; step 2 not all OLD-ok; no reuse at all (no byte of a new file's attr
#     extents overlaps an old one's in any round), the inode-level reuse that the defect needs never happened.
#   REPRODUCED (exit 1): any step-4 read stale or EUCLEAN (attr or symlink).
#   CLEAN (exit 0): every step-4 read returned the NEW bytes, with reuse_bytes > 0.
# Bounds: each ssh step is capped (A's writes 60 s, B's reads 60 s, counter reads 20 s).  Native XFS sets 320 8 KiB
# xattrs and 16 symlinks in well under a second; ~8 ssh steps per round at ~0.46 s plus python starts make a round
# ~6 s, three rounds plus the pre/post steps ~30 s for a clean arm.
set -u
cd "$(dirname "$0")/.." || exit 2
LABEL=${1:?usage: $0 <label>}
ROUNDS=${ROUNDS:-3}; NF=${NF:-4}; NATTR=${NATTR:-40}; NL=${NL:-16}
MNT=${MXFS_MNT:-/mnt/shared}
NODES=${MXFS_NODE_LIST:?run from a lap queue with '#@pool 2'}
A=${NODES%%,*}; REST=${NODES#*,}; B=${REST%%,*}
[ -n "$B" ] && [ "$B" != "$A" ] || { echo "need two pool nodes in MXFS_NODE_LIST"; exit 2; }
SSH=tools/mxfs_sshpass.sh
P=/sys/module/mxfs/parameters
OUT=/mxfs/evidence/peer_cached_reuse/${LABEL}_$(date -u +%Y%m%dT%H%M%SZ)
mkdir -p "$OUT"
on() { timeout "$2" "$SSH" "$1" "$3" < /dev/null 2>&1 | grep -av -E 'Warning: Permanently|Unauthorized access|authorized user|^$'; }
result() { echo "RESULT: $1 label=$LABEL a=$A b=$B $2 evidence=$OUT"; exit "${3:-0}"; }

# A's writer: <dir> <round> <salt O|N> <nf> <nattr> <nl>
PYW='import os,sys,fcntl,struct,errno
d,r,s,nf,na,nl=sys.argv[1],int(sys.argv[2]),sys.argv[3],int(sys.argv[4]),int(sys.argv[5]),int(sys.argv[6])
pre="o" if s=="O" else "n"
def val(j): return (s.encode()+b"%02d%05d"%(r,j))*1024
def tgt(j):
    t=("/%s%02d%03d_"%(s,r,j)).encode()
    return (t+(pre.encode()*1000))[:1000]
def fiemap(p):
    n=64; buf=bytearray(struct.pack("QQIIII",0,0xFFFFFFFFFFFFFFFF,2,0,n,0)+bytes(56*n))
    fd=os.open(p,os.O_RDONLY)
    try: fcntl.ioctl(fd,0xC020660B,buf)
    except OSError as e:
        print("FIEMAP_ERR %s %s"%(p,errno.errorcode.get(e.errno,e.errno)),flush=True); return []
    finally: os.close(fd)
    m=struct.unpack_from("QQIIII",buf,0)[3]
    return ["%d:%d"%struct.unpack_from("QQQ",buf,32+56*i)[1:3] for i in range(m)]
os.makedirs(d,exist_ok=True)
for i in range(nf):
    f=os.path.join(d,"%sf%d"%(pre,i))
    fd=os.open(f,os.O_CREAT|os.O_RDWR,0o644); os.pwrite(fd,b"D"*4096,0)
    try:
        for j in range(2*na): os.setxattr(f,"user.v%03d"%j,val(j))
        for j in range(0,2*na,2): os.removexattr(f,"user.v%03d"%j)
    except OSError as e:
        if e.errno in (errno.ENOTSUP,errno.EOPNOTSUPP): print("WRITE_UNSUPPORTED %s"%e,flush=True); sys.exit(0)
        raise
    os.fsync(fd); os.close(fd)
for j in range(nl): os.symlink(tgt(j),os.path.join(d,"%sl%03d"%(pre,j)))
dfd=os.open(d,os.O_RDONLY|os.O_DIRECTORY); os.fsync(dfd); os.close(dfd); os.sync()
for i in range(nf):
    f=os.path.join(d,"%sf%d"%(pre,i)); print("EXT %s ino=%d %s"%(f,os.stat(f).st_ino,",".join(fiemap(f)) or "-"),flush=True)
print("WROTE r=%d salt=%s nf=%d nl=%d remote_links=%d"%(r,s,nf,nl,sum(1 for j in range(nl) if os.lstat(os.path.join(d,"%sl%03d"%(pre,j))).st_blocks>0)),flush=True)'
# B's reader: <dir> <round> <salt O|N> <nf> <nattr> <nl>; prints per-class counts
PYR='import os,sys,errno
d,r,s,nf,na,nl=sys.argv[1],int(sys.argv[2]),sys.argv[3],int(sys.argv[4]),int(sys.argv[5]),int(sys.argv[6])
pre="o" if s=="O" else "n"; old="O"
def val(j,x): return (x.encode()+b"%02d%05d"%(r,j))*1024
c={"ok":0,"stale":0,"euclean":0,"other":0}; first=[]
def note(k,w):
    c[k]+=1
    if k!="ok" and len(first)<6: first.append(w)
for i in range(nf):
    f=os.path.join(d,"%sf%d"%(pre,i))
    for j in range(1,2*na,2):
        try:
            v=os.getxattr(f,"user.v%03d"%j)
            if v==val(j,s): note("ok","")
            elif v[:1]==b"O" and s=="N": note("stale","%s:v%03d:old-bytes"%(os.path.basename(f),j))
            else: note("other","%s:v%03d:len=%d head=%r"%(os.path.basename(f),j,len(v),v[:12]))
        except OSError as e:
            note("euclean" if e.errno==errno.EUCLEAN else "other","%s:v%03d:%s"%(os.path.basename(f),j,errno.errorcode.get(e.errno,e.errno)))
for j in range(nl):
    p=os.path.join(d,"%sl%03d"%(pre,j))
    try:
        t=os.readlink(p); want="/%s%02d%03d_"%(s,r,j)
        if t.startswith(want) and len(t)==1000: note("ok","")
        elif t.startswith("/O") and s=="N": note("stale","%s:old-target"%os.path.basename(p))
        else: note("other","%s:target=%r"%(os.path.basename(p),t[:16]))
    except OSError as e:
        note("euclean" if e.errno==errno.EUCLEAN else "other","%s:%s"%(os.path.basename(p),errno.errorcode.get(e.errno,e.errno)))
print("READ r=%d salt=%s ok=%d stale=%d euclean=%d other=%d first=%s"%(r,s,c["ok"],c["stale"],c["euclean"],c["other"],"|".join(first) or "-"),flush=True)'
CNT="for x in tenure_end_evict_attrlnk tenure_attrlnk_evicted tenure_attrlnk_localwork attr_release_drain; do printf '%s=%s ' \$x \$(cat $P/\$x 2>/dev/null || echo missing); done; echo"
num() { sed -n "s/.*\\b$1=\\([0-9-]*\\).*/\\1/p" <<<"$2"; }

for n in "$A" "$B"; do
    on "$n" 20 "grep -c ' $MNT mxfs ' /proc/mounts" | grep -q '^[1-9]' || result VACUOUS "stage=pre: $MNT not mounted on $n" 3
done
SRCV_A=$(on "$A" 20 "cat /sys/module/mxfs/srcversion"); SRCV_B=$(on "$B" 20 "cat /sys/module/mxfs/srcversion")
[ -n "$SRCV_A" ] && [ "$SRCV_A" = "$SRCV_B" ] || result VACUOUS "stage=pre: srcversion differs or unreadable a=$SRCV_A b=$SRCV_B" 3
c0=$(on "$B" 20 "$CNT"); case "$c0" in *tenure_attrlnk_evicted=missing*) result VACUOUS "stage=pre: the module lacks tenure_attrlnk_evicted ($c0)" 3 ;; esac
# B's disk reads are seen through the 'buf_io' pr_debug (pal/linux/xfs_buf.c): on for this arm only, read back, and
# turned off again at the end (a format left on floods the console)
DYNON="c=/proc/dynamic_debug/control; [ -w \$c ] || c=/sys/kernel/debug/dynamic_debug/control; echo 'module mxfs format \"buf_io\" +p' > \$c 2>/dev/null || echo SETFAIL; grep -c ' =p .*buf_io' \$c"
DYNOFF="c=/proc/dynamic_debug/control; [ -w \$c ] || c=/sys/kernel/debug/dynamic_debug/control; echo 'module mxfs format \"buf_io\" -p' > \$c 2>/dev/null; grep -c ' =p .*buf_io' \$c"
dyn=$(on "$B" 20 "$DYNON" | tr '\n' ' '); echo "dyndbg_on b=$dyn" > "$OUT/dyndbg.txt"
case "$dyn" in *SETFAIL*|0\ *|'') result VACUOUS "stage=pre: could not turn on B's buf_io dynamic debug ($dyn)" 3 ;; esac
MARK="PCR-$LABEL-$$"
on "$A" 20 "echo $MARK > /dev/kmsg" > /dev/null; on "$B" 20 "echo $MARK > /dev/kmsg" > /dev/null
keepk() { on "$A" 30 "dmesg | sed -n '/$MARK/,\$p'" > "$OUT/kmsg_a_$1.txt"; on "$B" 30 "dmesg | sed -n '/$MARK/,\$p'" > "$OUT/kmsg_b_$1.txt"; }
base="$MNT/pcr_${LABEL}_$$"
for r in $(seq "$ROUNDS"); do
    d="$base/r$r"; f="$OUT/r$r.txt"
    on "$A" 60 "python3 -c '$PYW' $d $r O $NF $NATTR $NL" | sed 's/^/A-OLD /' >> "$f"
    grep -q '^A-OLD WRITE_UNSUPPORTED' "$f" && result VACUOUS "stage=write: the mount refused user xattrs" 3
    on "$B" 60 "echo 3 > /proc/sys/vm/drop_caches; python3 -c '$PYR' $d $r O $NF $NATTR $NL" | sed 's/^/B-OLD /' >> "$f"
    # empty placeholders take the inode numbers the removal freed, so the new files get fresh ones: a new file on a
    # reused number meets D-GETXATTR-THROUGH-A-JUST-POISONED-DEAD-INCARNATION-READS-THE-OLD-ATTR-FORK (lapq_pcr1 round
    # 1), a different defect; the blocks the old xattrs freed are still reused by the new ones
    on "$A" 60 "rm -f $d/of* $d/ol*; sync; python3 -c 'import os,sys; [open(os.path.join(sys.argv[1],\"ph%03d\"%i),\"w\").close() for i in range(int(sys.argv[2]))]' $d $((NF + NL)); python3 -c '$PYW' $d $r N $NF $NATTR $NL" | sed 's/^/A-NEW /' >> "$f"
    echo "BCNT pre $(on "$B" 20 "$CNT")" >> "$f"
    # the new-inode read is bracketed in B's kernel log, so its disk reads (buf_io R) are counted apart from step 2's
    on "$B" 60 "echo $MARK-new$r > /dev/kmsg; python3 -c '$PYR' $d $r N $NF $NATTR $NL; echo $MARK-end$r > /dev/kmsg" | sed 's/^/B-NEW /' >> "$f"
    echo "BCNT post $(on "$B" 20 "$CNT")" >> "$f"
    grep '^B-NEW READ' "$f" | tail -1 | grep -q ' stale=0 euclean=0 other=0 ' || keepk "r$r"
done
c1=$(on "$B" 20 "$CNT")
keepk final
echo "dyndbg_off b=$(on "$B" 20 "$DYNOFF" | tr '\n' ' ')" >> "$OUT/dyndbg.txt"
on "$A" 30 "rm -rf $base" > /dev/null

# grade
oldok=0; nold=0; stale=0; eucl=0; other=0; newok=0; reuse=0
for r in $(seq "$ROUNDS"); do
    f="$OUT/r$r.txt"
    l=$(grep '^B-OLD READ' "$f" | tail -1); nold=$((nold + 1))
    [ -n "$l" ] && [ "$(num stale "$l")" = 0 ] && [ "$(num euclean "$l")" = 0 ] && [ "$(num other "$l")" = 0 ] && oldok=$((oldok + 1))
    l=$(grep '^B-NEW READ' "$f" | tail -1)
    if [ -n "$l" ]; then
        stale=$((stale + $(num stale "$l"))); eucl=$((eucl + $(num euclean "$l"))); other=$((other + $(num other "$l"))); newok=$((newok + $(num ok "$l")))
    else
        other=$((other + 1))
    fi
    # bytes of the new files' attr extents that overlap any old file's attr extent in this round
    rb=$(python3 -c 'import sys,re
o=[];n=[]
for line in open(sys.argv[1]):
    m=re.match(r"(A-OLD|A-NEW) EXT \S+ ino=\d+ (\S+)",line)
    if not m or m.group(2)=="-": continue
    ext=[tuple(map(int,x.split(":"))) for x in m.group(2).split(",")]
    (o if m.group(1)=="A-OLD" else n).extend(ext)
print(sum(max(0,min(a+al,b+bl)-max(a,b)) for a,al in n for b,bl in o))' "$f" 2>/dev/null)
    reuse=$((reuse + ${rb:-0}))
done
# B's disk reads (buf_io R ... phys=) of a REUSED address inside each round's new-inode read window: a clean new read
# that never went to the platter for a reused address tests nothing.  FIEMAP's physical bytes / 512 are buf_io's
# phys= (the device sector, the MXFS envelope offset included), not its daddr= (lapq_pcr1 compared daddr= and counted
# 0 in every arm although the F arms read 499 reused sectors from disk).
rr=$(python3 -c 'import sys,re
out=sys.argv[1]; mark=sys.argv[2]; rounds=int(sys.argv[3]); tot=0; nlines=0
try: k=open(out+"/kmsg_b_final.txt",errors="replace").read().splitlines()
except OSError: print("0 0"); sys.exit()
for r in range(1,rounds+1):
    o=[];n=[]
    for line in open("%s/r%d.txt"%(out,r)):
        m=re.match(r"(A-OLD|A-NEW) EXT \S+ ino=\d+ (\S+)",line)
        if not m or m.group(2)=="-": continue
        (o if m.group(1)=="A-OLD" else n).extend(tuple(map(int,x.split(":"))) for x in m.group(2).split(","))
    ru=[(max(a,b)//512,min(a+al,b+bl)//512) for a,al in n for b,bl in o if min(a+al,b+bl)>max(a,b)]
    inw=False
    for line in k:
        if line.endswith(mark+"-new%d"%r): inw=True; continue
        if line.endswith(mark+"-end%d"%r): break
        if not inw: continue
        m=re.search(r"buf_io R daddr=\d+ phys=(\d+)",line)
        if not m: continue
        nlines+=1; d=int(m.group(1))
        if any(lo<=d<hi for lo,hi in ru): tot+=1
print(tot,nlines)' "$OUT" "$MARK" "$ROUNDS" 2>/dev/null)
breads_reused=${rr%% *}; breads_all=${rr##* }
# new files that still got an old file's inode number (the placeholders failed to absorb it): their reads belong to
# D-GETXATTR-THROUGH-A-JUST-POISONED-DEAD-INCARNATION-READS-THE-OLD-ATTR-FORK, not this record
inoreuse=$(python3 -c 'import sys,re
t=0
for r in range(1,int(sys.argv[2])+1):
    o=set();n=set()
    for line in open("%s/r%d.txt"%(sys.argv[1],r)):
        m=re.match(r"(A-OLD|A-NEW) EXT \S+ ino=(\d+) ",line)
        if m: (o if m.group(1)=="A-OLD" else n).add(m.group(2))
    t+=len(o&n)
print(t)' "$OUT" "$ROUNDS" 2>/dev/null)
ev=$(( $(num tenure_attrlnk_evicted "$c1") - $(num tenure_attrlnk_evicted "$c0") ))
lw=$(( $(num tenure_attrlnk_localwork "$c1") - $(num tenure_attrlnk_localwork "$c0") ))
hdr=$(grep -ac 'remote attribute header mismatch' "$OUT/kmsg_b_final.txt" 2>/dev/null)
m="srcversion=$SRCV_A switch=$(num tenure_end_evict_attrlnk "$c1") rounds=$ROUNDS old_reads_ok=$oldok/$nold new_ok=$newok stale=$stale euclean=$eucl other=$other reuse_bytes=$reuse b_disk_reads_reused=${breads_reused:-0} b_disk_reads_in_new_windows=${breads_all:-0} file_ino_reuse=${inoreuse:-?} b_attrlnk_evicted=$ev b_attrlnk_localwork=$lw b_rmt_header_mismatch_lines=$hdr"
echo "$m" > "$OUT/summary.txt"
[ "$oldok" = "$nold" ] || result VACUOUS "$m (B's first read of the old inodes was not all clean)" 3
[ $((stale + eucl)) -gt 0 ] && result REPRODUCED "$m" 1
[ "$reuse" -gt 0 ] || result VACUOUS "$m (no new attr extent reused an old address: nothing exposed)" 3
[ "$other" = 0 ] || result FAIL "$m (reads failed for another reason)" 1
result CLEAN "$m"
