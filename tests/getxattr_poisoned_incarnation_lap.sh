#!/bin/bash
# tests/getxattr_poisoned_incarnation_lap.sh <label> -- one arm of the reproducer for
# D-GETXATTR-THROUGH-A-JUST-POISONED-DEAD-INCARNATION-READS-THE-OLD-ATTR-FORK.
#
# The defect: node B holds a cached inode shell of file X (its attr fork, data fork or symlink target loaded).  Node A
# removes X and creates a new file Y that gets X's inode number.  B looks Y up, finds the cached shell, and the first
# operation's own map lock reloads the inode, finds another incarnation on the platter and poisons the shell
# (P-RELOAD-XINCARN-POISON) -- and then reads THROUGH that shell: the dead incarnation's in-core shortform attrs, its
# attr leaf map, its extents, its symlink target.  A shortform attr fork returns the old values with no disk read at
# all; a leaf whose old block was not reused passes the owner check (same inode number) and returns the old values
# silently; a leaf whose block now belongs to another inode fails EUCLEAN (lapq_pcr1 round 1).  The fix
# (incarn_refuse_map=1, mxfs_incarn_map_refused) refuses -ESTALE after the lock instead.
#
# tests/peer_cached_buffer_reuse_lap.sh no longer reaches this window: since lapq_pcr1 it fills the freed inode numbers
# with placeholders so its own record is measured alone (lapq_gpi1: file_ino_reuse=0 in all four arms).  This lap is
# the opposite: inode numbers ARE reused, every new file's FIRST operation on B is the one under test, and the freed
# attr blocks of the old files are taken by unwritten extents of a filler file before the new files are written, so
# the new incarnations' attr blocks land elsewhere while the old leaves stay on the platter unchanged.
#
# Per round r (ROUNDS, default 3), on the pool's first two nodes A and B, in a fresh directory:
#   1. A makes an empty filler 'zfill', then NS (6) files with 3 shortform user xattrs, NL (6) with 40 x 120-byte
#      xattrs (leaf/node format), NR (6) with 10 remote 8 KiB values (20 set, the even ones removed), each also with a
#      salted tag xattr user.t_O<r> and 4 KiB of salted data; NI (8) inline symlinks (40-byte targets) and NK (8)
#      remote ones (1000 bytes).  Every value, byte and target is salted 'O<r>'.  fsync, sync; A prints each file's
#      inode and attr extents and each symlink's inode.
#   2. B drops its caches and reads everything (every xattr, the list, the data, every target): all must read OLD.
#      This loads every shell's forks on B.
#   3. A removes the old files and symlinks, syncs, fallocates NFILL (256) single blocks of the filler at a stride
#      (unwritten: the old blocks keep their contents), syncs, then makes the NEW files and symlinks, same layout,
#      salted 'N<r>' (prefix n instead of o).
#   4. B, WITHOUT dropping caches, makes each new file's first operation the one under test -- getxattr, listxattr or
#      a data read in turn (2 files of each class per op) and readlink for every symlink -- then reads everything
#      again (the full pass).  B's map-lock counters (incarn_map_poisoned, incarn_map_refused) are read around step 4
#      and B's kernel log is kept for the step-4 window.
#
# Outcomes per read: ok (the NEW bytes), stale (the OLD salt), euclean, missing (ENODATA for an xattr the new file
# has), wrong (anything else returned), estale (the fix's refusal), other (any other errno).  bad = stale + euclean +
# missing + wrong.
#
# READ, written before any lap runs (the queue header carries the arm A/B READ):
#   VACUOUS (exit 3): pre-stage failures; step 2 not all OLD-ok; no inode number reused (file_ino_reuse = 0); or no
#     map acquire found its shell poisoned on B in step 4 (exposure = the incarn_map_poisoned delta = 0) with no bad
#     read.
#   REPRODUCED (exit 1): any bad read in step 4 (first op or full pass).
#   FAIL (exit 1): no bad read but an 'other' errno.
#   CLEAN (exit 0): exposure > 0, every step-4 read ok or estale.
#   The RESULT line also carries: exposure per op (P-INCARN-MAP-POISONED lines op=..), the refuse= split, the
#   P-RELOAD-XINCARN-POISON count, how many bad first-op files' inode numbers a poisoned-map line names (matched), and
#   the integrity scan (BUG/Oops/shutdown lines on A and B).
# Bounds: each ssh step is capped (A's writes 60 s, B's reads 60 s, counters and logs 20-30 s).  lapq_pcr1's arms (4
# files x 120 xattr operations and 16 symlinks per round, 3 rounds) took 19-20 s; this one does about the same xattr
# work over 18 files plus a 256-block fallocate per round, ~30 s clean; the queue's bound is 2x that plus the arm's
# fleet_set_params (~5 s) and the per-round log captures (~6 s).
set -u
cd "$(dirname "$0")/.." || exit 2
LABEL=${1:?usage: $0 <label>}
ROUNDS=${ROUNDS:-3}; NS=${NS:-6}; NL=${NL:-6}; NR=${NR:-6}; NI=${NI:-8}; NK=${NK:-8}; NFILL=${NFILL:-256}
MNT=${MXFS_MNT:-/mnt/shared}
NODES=${MXFS_NODE_LIST:?run from a lap queue with '#@pool 2'}
A=${NODES%%,*}; REST=${NODES#*,}; B=${REST%%,*}
[ -n "$B" ] && [ "$B" != "$A" ] || { echo "need two pool nodes in MXFS_NODE_LIST"; exit 2; }
SSH=tools/mxfs_sshpass.sh
P=/sys/module/mxfs/parameters
OUT=/mxfs/evidence/getxattr_poisoned/${LABEL}_$(date -u +%Y%m%dT%H%M%SZ)
mkdir -p "$OUT"
on() { timeout "$2" "$SSH" "$1" "$3" < /dev/null 2>&1 | grep -av -E 'Warning: Permanently|Unauthorized access|authorized user|^$'; }
result() { echo "RESULT: $1 label=$LABEL a=$A b=$B $2 evidence=$OUT"; exit "${3:-0}"; }

# shared by the writer and the reader: <dir> <round> <salt O|N> <ns> <nl> <nr> <ni> <nk> ...
PYC='import os,sys,fcntl,struct,errno
d,r,s=sys.argv[1],int(sys.argv[2]),sys.argv[3]
ns,nl,nr,ni,nk=[int(x) for x in sys.argv[4:9]]
def val(j,n,x): return ((x+"%02d%03d"%(r,j)).encode()*(n//6+1))[:n]
def tgt(j,n,x): return ("/%s%02d%03d_"%(x,r,j)+"t"*n)[:n]
def layout(x):
    p=x.lower(); L=[]
    for i in range(ns): L.append(("%ss%d"%(p,i),"s",[("user.a%d"%j,j,16) for j in range(3)]))
    for i in range(nl): L.append(("%sl%d"%(p,i),"l",[("user.a%02d"%j,j,120) for j in range(40)]))
    for i in range(nr): L.append(("%sr%d"%(p,i),"r",[("user.v%03d"%j,j,8192) for j in range(1,20,2)]))
    return L
def links(x):
    p=x.lower()
    return [("%si%03d"%(p,j),j,40) for j in range(ni)]+[("%sk%03d"%(p,j),j,1000) for j in range(nk)]
tag="user.t_%s%02d"%(s,r)
'
PYW="$PYC"'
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
if s=="O": os.close(os.open(os.path.join(d,"zfill"),os.O_CREAT|os.O_RDWR,0o644))
for name,cl,attrs in layout(s):
    f=os.path.join(d,name)
    fd=os.open(f,os.O_CREAT|os.O_RDWR,0o644); os.pwrite(fd,val(0,4096,s),0)
    try:
        if cl=="r":
            for j in range(20): os.setxattr(f,"user.v%03d"%j,val(j,8192,s))
            for j in range(0,20,2): os.removexattr(f,"user.v%03d"%j)
        else:
            for a,j,n in attrs: os.setxattr(f,a,val(j,n,s))
        os.setxattr(f,tag,b"tag")
    except OSError as e:
        if e.errno in (errno.ENOTSUP,errno.EOPNOTSUPP): print("WRITE_UNSUPPORTED %s"%e,flush=True); sys.exit(0)
        raise
    os.fsync(fd); os.close(fd)
for nm,j,n in links(s): os.symlink(tgt(j,n,s),os.path.join(d,nm))
dfd=os.open(d,os.O_RDONLY|os.O_DIRECTORY); os.fsync(dfd); os.close(dfd); os.sync()
for name,cl,attrs in layout(s):
    f=os.path.join(d,name); print("EXT %s ino=%d %s"%(name,os.stat(f).st_ino,",".join(fiemap(f)) or "-"),flush=True)
for nm,j,n in links(s): print("LNK %s ino=%d"%(nm,os.lstat(os.path.join(d,nm)).st_ino),flush=True)
print("WROTE r=%d salt=%s files=%d links=%d"%(r,s,len(layout(s)),len(links(s))),flush=True)'
# the filler: <dir> <n>; single 4 KiB unwritten blocks at an 8 KiB stride take the small extents the removal freed
PYF='import os,sys
f=os.path.join(sys.argv[1],"zfill"); n=int(sys.argv[2]); fd=os.open(f,os.O_RDWR)
for k in range(n): os.posix_fallocate(fd,k*8192,4096)
os.fsync(fd); os.close(fd); os.sync(); print("FILLED n=%d blocks=%d"%(n,os.stat(f).st_blocks),flush=True)'
# B's reader: ... <mode old|new>
PYR="$PYC"'
mode=sys.argv[9]
def en(e): return errno.errorcode.get(e.errno,str(e.errno))
def ecls(e): return {errno.EUCLEAN:"euclean",errno.ESTALE:"estale",errno.ENODATA:"missing"}.get(e.errno,"other")
def cget(f,a,j,n):
    try: x=os.getxattr(f,a)
    except OSError as e: return ecls(e),"%s:%s"%(a,en(e))
    if x==val(j,n,s): return "ok",""
    if s=="N" and x[:1]==b"O": return "stale","%s:old-bytes"%a
    return "wrong","%s:len=%d:head=%r"%(a,len(x),x[:8])
def clist(f,attrs):
    try: got={x for x in os.listxattr(f) if x.startswith("user.")}
    except OSError as e: return ecls(e),"list:%s"%en(e)
    if got==({a for a,j,n in attrs}|{tag}): return "ok",""
    if s=="N" and any(x.startswith("user.t_O") for x in got): return "stale","list:old-tag"
    return "wrong","list:n=%d"%len(got)
def cread(f):
    try:
        fd=os.open(f,os.O_RDONLY)
        try: x=os.pread(fd,4096,0)
        finally: os.close(fd)
    except OSError as e: return ecls(e),"read:%s"%en(e)
    if x==val(0,4096,s): return "ok",""
    if s=="N" and x[:1]==b"O": return "stale","read:old-bytes"
    return "wrong","read:len=%d:head=%r"%(len(x),x[:8])
def clink(p,j,n):
    try: t=os.readlink(p)
    except OSError as e: return ecls(e),"readlink:%s"%en(e)
    if t==tgt(j,n,s): return "ok",""
    if s=="N" and t.startswith("/O"): return "stale","readlink:old-target"
    return "wrong","readlink:%r"%t[:12]
K=("ok","stale","euclean","missing","wrong","estale","other")
def summ(w,c): print("%s r=%d salt=%s %s"%(w,r,s," ".join("%s=%d"%(k,c[k]) for k in K)),flush=True)
if mode=="new":
    ops=("getxattr","listxattr","read"); c=dict.fromkeys(K,0)
    for i,(name,cl,attrs) in enumerate(layout(s)):
        f=os.path.join(d,name); op=ops[i%3]
        if op=="getxattr": k,w=cget(f,*attrs[0])
        elif op=="listxattr": k,w=clist(f,attrs)
        else: k,w=cread(f)
        c[k]+=1; print("FIRST %s cls=%s op=%s %s %s"%(name,cl,op,k,w or "-"),flush=True)
    for nm,j,n in links(s):
        k,w=clink(os.path.join(d,nm),j,n); c[k]+=1
        print("FIRST %s cls=%s op=readlink %s %s"%(nm,"i" if nm[1]=="i" else "k",k,w or "-"),flush=True)
    summ("FIRSTSUM",c)
c=dict.fromkeys(K,0); first=[]
def note(k,w,name):
    c[k]+=1
    if k!="ok" and len(first)<8: first.append("%s:%s"%(name,w))
for name,cl,attrs in layout(s):
    f=os.path.join(d,name)
    for a,j,n in attrs: note(*cget(f,a,j,n),name)
    note(*clist(f,attrs),name); note(*cread(f),name)
for nm,j,n in links(s): note(*clink(os.path.join(d,nm),j,n),nm)
summ("FULL",c); print("FULLFIRST %s"%("|".join(first) or "-"),flush=True)'
CNT="for x in incarn_refuse_map incarn_map_poisoned incarn_map_refused tenure_end_evict_attrlnk; do printf '%s=%s ' \$x \$(cat $P/\$x 2>/dev/null || echo missing); done; echo"
num() { sed -n "s/.*\\b$1=\\([0-9-]*\\).*/\\1/p" <<<"$2"; }

for n in "$A" "$B"; do
    on "$n" 20 "grep -c ' $MNT mxfs ' /proc/mounts" | grep -q '^[1-9]' || result VACUOUS "stage=pre: $MNT not mounted on $n" 3
done
SRCV_A=$(on "$A" 20 "cat /sys/module/mxfs/srcversion"); SRCV_B=$(on "$B" 20 "cat /sys/module/mxfs/srcversion")
[ -n "$SRCV_A" ] && [ "$SRCV_A" = "$SRCV_B" ] || result VACUOUS "stage=pre: srcversion differs or unreadable a=$SRCV_A b=$SRCV_B" 3
c0=$(on "$B" 20 "$CNT"); case "$c0" in *incarn_map_poisoned=missing*) result VACUOUS "stage=pre: the module lacks incarn_map_poisoned ($c0)" 3 ;; esac
echo "BCNT start $c0" > "$OUT/counters.txt"
MARK="GPI-$LABEL-$$"
on "$A" 20 "echo $MARK > /dev/kmsg" > /dev/null; on "$B" 20 "echo $MARK > /dev/kmsg" > /dev/null
base="$MNT/gpi_${LABEL}_$$"
ARGS="$NS $NL $NR $NI $NK"
for r in $(seq "$ROUNDS"); do
    d="$base/r$r"; f="$OUT/r$r.txt"
    on "$A" 60 "python3 -c '$PYW' $d $r O $ARGS" | sed 's/^/A-OLD /' >> "$f"
    grep -q '^A-OLD WRITE_UNSUPPORTED' "$f" && result VACUOUS "stage=write: the mount refused user xattrs" 3
    on "$B" 60 "echo 3 > /proc/sys/vm/drop_caches; python3 -c '$PYR' $d $r O $ARGS old" | sed 's/^/B-OLD /' >> "$f"
    on "$A" 60 "rm -f $d/o*; sync; python3 -c '$PYF' $d $NFILL; python3 -c '$PYW' $d $r N $ARGS" | sed 's/^/A-NEW /' >> "$f"
    cb=$(on "$B" 20 "$CNT"); echo "BCNT pre$r $cb" >> "$OUT/counters.txt"
    on "$B" 60 "echo $MARK-new$r > /dev/kmsg; python3 -c '$PYR' $d $r N $ARGS new; echo $MARK-end$r > /dev/kmsg" | sed 's/^/B-NEW /' >> "$f"
    ca=$(on "$B" 20 "$CNT"); echo "BCNT post$r $ca" >> "$OUT/counters.txt"
    on "$B" 30 "dmesg | sed -n '/$MARK-new$r\$/,/$MARK-end$r\$/p'" > "$OUT/kmsg_b_r$r.txt"
done
c1=$(on "$B" 20 "$CNT"); echo "BCNT end $c1" >> "$OUT/counters.txt"
on "$A" 30 "dmesg | sed -n '/$MARK\$/,\$p'" > "$OUT/kmsg_a_final.txt"
on "$B" 30 "dmesg | sed -n '/$MARK\$/,\$p'" > "$OUT/kmsg_b_final.txt"
on "$A" 30 "rm -rf $base" > /dev/null

# grade
g=$(python3 -c 'import sys,re
out,rounds=sys.argv[1],int(sys.argv[2])
K=("ok","stale","euclean","missing","wrong","estale","other")
fs=dict.fromkeys(K,0); full=dict.fromkeys(K,0); oldbad=0; oldn=0; reuse=0; ops={}; refuse={}; xinc=0; matched=0; badfirst=0
byop={}
for r in range(1,rounds+1):
    oi={};ni={}
    lines=open("%s/r%d.txt"%(out,r),errors="replace").read().splitlines()
    for l in lines:
        m=re.match(r"(A-OLD|A-NEW) (?:EXT|LNK) (\S+) ino=(\d+)",l)
        if m: (oi if m.group(1)=="A-OLD" else ni)[m.group(2)]=m.group(3)
        m=re.match(r"B-OLD FULL r=\d+ salt=O (.*)",l)
        if m:
            oldn+=1; kv=dict(x.split("=") for x in m.group(1).split())
            if any(int(kv[k]) for k in K if k!="ok"): oldbad+=1
        m=re.match(r"B-NEW FULL r=\d+ salt=N (.*)",l)
        if m:
            for x in m.group(1).split(): k,v=x.split("="); full[k]+=int(v)
    reuse+=len(set(oi.values())&set(ni.values()))
    try: kl=open("%s/kmsg_b_r%d.txt"%(out,r),errors="replace").read().splitlines()
    except OSError: kl=[]
    pino=set()
    for l in kl:
        m=re.search(r"P-INCARN-MAP-POISONED op=(\S+) ino=(\d+) gen=\d+ refuse=(\d)",l)
        if m:
            ops[m.group(1)]=ops.get(m.group(1),0)+1; refuse[m.group(3)]=refuse.get(m.group(3),0)+1; pino.add(m.group(2))
        if "P-RELOAD-XINCARN-POISON" in l:
            xinc+=1; m=re.search(r"ino=(\d+)",l)
            if m: pino.add(m.group(1))
    for l in lines:
        m=re.match(r"B-NEW FIRST (\S+) cls=(\S+) op=(\S+) (\S+) ",l)
        if not m: continue
        k=m.group(4); fs[k]+=1; key="%s/%s"%(m.group(3),m.group(2)); byop.setdefault(key,dict.fromkeys(K,0))[k]+=1
        if k in ("stale","euclean","missing","wrong"):
            badfirst+=1
            if ni.get(m.group(1)) in pino: matched+=1
fb=sum(fs[k] for k in ("stale","euclean","missing","wrong")); flb=sum(full[k] for k in ("stale","euclean","missing","wrong"))
print("old_full_bad_rounds=%d/%d file_ino_reuse=%d first_bad=%d first_stale=%d first_euclean=%d first_missing=%d first_wrong=%d first_estale=%d first_other=%d first_ok=%d full_bad=%d full_estale=%d full_other=%d full_ok=%d xincarn_poison_lines=%d map_poisoned_lines=%d map_ops=%s map_refuse_split=%s bad_first_matched=%d/%d byop=%s"%(
 oldbad,oldn,reuse,fb,fs["stale"],fs["euclean"],fs["missing"],fs["wrong"],fs["estale"],fs["other"],fs["ok"],flb,full["estale"],full["other"],full["ok"],xinc,sum(ops.values()),
 ",".join("%s:%d"%kv for kv in sorted(ops.items())) or "-",",".join("refuse%s:%d"%kv for kv in sorted(refuse.items())) or "-",matched,badfirst,
 ";".join("%s:%s"%(o,"/".join("%s%d"%(k[0:2],v) for k,v in c.items() if v)) for o,c in sorted(byop.items())) or "-"))' "$OUT" "$ROUNDS" 2>&1)
exp_p=$(( $(num incarn_map_poisoned "$c1") - $(num incarn_map_poisoned "$c0") ))
exp_r=$(( $(num incarn_map_refused "$c1") - $(num incarn_map_refused "$c0") ))
integ=$(cat "$OUT/kmsg_a_final.txt" "$OUT/kmsg_b_final.txt" | grep -a -c -E 'BUG:|Oops|Call Trace|xfs_do_force_shutdown|shutting down filesystem|Corruption of in-memory')
m="srcversion=$SRCV_A refuse=$(num incarn_refuse_map "$c1") attrlnk=$(num tenure_end_evict_attrlnk "$c1") rounds=$ROUNDS exposure_poisoned=$exp_p exposure_refused=$exp_r $g integrity_lines=$integ"
echo "$m" > "$OUT/summary.txt"
case "$g" in *file_ino_reuse=*) ;; *) result VACUOUS "stage=grade: the grader failed ($g)" 3 ;; esac
[ "$(num old_full_bad_rounds "$g")" = 0 ] || result VACUOUS "$m (B's read of the old files was not all clean)" 3
[ "$(num first_bad "$g")" -gt 0 ] || [ "$(num full_bad "$g")" -gt 0 ] && result REPRODUCED "$m" 1
[ "$(num file_ino_reuse "$g")" -gt 0 ] || result VACUOUS "$m (no inode number was reused: nothing exposed)" 3
[ "$exp_p" -gt 0 ] || result VACUOUS "$m (no map acquire on B found its shell poisoned: nothing exposed)" 3
[ "$(num first_other "$g")" = 0 ] && [ "$(num full_other "$g")" = 0 ] || result FAIL "$m (reads failed for another reason)" 1
result CLEAN "$m"
