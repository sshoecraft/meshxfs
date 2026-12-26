#!/bin/bash
# tests/create_dir_room_lap.sh — a create whose directory insert must allocate
# while the AG its inode came from is full and no other AG can be taken
# (D-CREATE-ENOSPC-CANCELS-A-DIRTY-TRANSACTION-AND-SHUTS-THE-NODE-DOWN-8N-BENCH),
# on two nodes of the network lock manager.
#
# THE HAZARD.  xfs_create dirties its transaction in xfs_dialloc and only then
# inserts the name into the parent directory.  When the insert has to allocate
# (the directory's inline space or block is full), a dirty transaction takes an
# AG it does not already hold only through a bounded acquire, so when every
# other AG is refused only the AG the inode came from is left, and when that AG
# is full the insert fails ENOSPC in a transaction nothing can undo: the cancel
# shuts the node's filesystem down (P-CREATE-DIRTY-CANCEL site=dir-create-child
# error=-28).  Measured in the comparison bench (8 nodes) and on lapq_hof1.
#
# THE SCHEDULE.  The volume has two AGs and two journal slices
# (MXFS_LOG_SLICES=2 MXFS_MKFS_OPTS="-d 2G"), so each node owns the AG of its
# slot for its inodes (agno % 2 == slot % 2).  On node A (the first node of the
# group) the lap makes D, 512 empty files and 16 subdirectories in it, then
# removes every other file: the inode chunks stay, half free (~300 free inodes,
# more than the workload's ~16 creates per subdirectory use), so A's creates
# keep taking inodes from its own AG whatever its free space.  A's AG is then
# filled with preallocated data: 64 MiB steps, then 1 MiB steps, then 4 KiB
# steps (filefrag, the envelope offset subtracted).  A step moves to the other
# AG when A's AG has no free extent as long as the step (the allocator takes
# the AG with the longest free extent), and also when A's AG lock is briefly
# elsewhere (a trylock miss: lapq_cdr4's first lap spilled its ninth 64 MiB
# step with over 128 MiB of A's AG still free in one extent).  So a phase that
# spills starts a fresh file, whose first allocation aims at its inode's AG,
# and ends only when the first step of 3 fresh files in a row spills.  Each
# phase leaves up to one step of free space behind in shorter extents: the
# 64 MiB phase up to 64 MiB, more than 4096 steps of 4 KiB can take, which the
# 1 MiB phase takes down to less than 1 MiB.  Then, with dbg_dirty_ag_refuse=1 (TEST ONLY: every lock a dirty
# transaction asks for an AG it does not already hold is refused at once, as a
# peer that never answers the bounded acquire would) and the arm's
# create_dir_room, A creates files in each subdirectory until its inline space
# overflows (the create whose insert converts it to a block) or a create fails.
#   ARM=ctl  create_dir_room=0 (no check, the insert allocates where it can):
#            a conversion's insert fails ENOSPC in its dirty transaction:
#            P-CREATE-DIRTY-CANCEL site=dir-create-child error=-28, A shuts its
#            filesystem down, and the next create fails EIO.
#   ARM=fix  create_dir_room=1 (the default): the conversion's create finds no
#            AG with room it can take (P-CREATE-DIR-ROOM-ENOSPC full>=1
#            skipped>=1) and fails ENOSPC with nothing else failing, no dirty
#            cancel, no shutdown; with the switch off and the fill removed the
#            refused name is created; both nodes unmount and the cold chk_mxfs -n
#            is clean.
# EXPOSED in both arms only when A's AG was filled (the 4 KiB step spilled) and
# the refusal fired (P-DBG-DIRTY-AG-REFUSE on A); otherwise ABORT.
#
# THE OPERATION (OP, default create).  The same fill and the same overflow, with
# the names put in by another operation that allocates in a dirty transaction
# (D-SYMLINK-AND-TMPFILE-LINK-ALLOCATE-AFTER-DIRTYING-SO-ENOSPC-SHUTS-THE-NODE-
# DOWN).  The room check of a link or a rename runs before its transaction is
# dirty, and the refusal then covers it too (room=1 on its P-DBG-DIRTY-AG-REFUSE
# line); such a transaction holds no AG, so the lap also names A's AG in
# dbg_dirty_ag_spare (TEST ONLY), which leaves the insert A's full AG and nothing
# else, as a create is left.
#   OP=create          os.open O_CREAT|O_EXCL            control: P-CREATE-DIRTY-CANCEL site=dir-create-child error=-28; fix: site=create
#   OP=symlink         a 1-byte (inline) target           control: P-SYMLINK-DIRTY-CANCEL site=dir-create-child error=-28; fix: site=symlink
#   OP=symlink-remote  a 900-byte target (one block)      control: P-SYMLINK-DIRTY-CANCEL site=write-target error=-28; fix: site=symlink
#                      (every such symlink allocates, so the first in each directory is the refused one)
#   OP=link            a hard link of D/f001              control: P-LINK-DIRTY-CANCEL error=-28; fix: site=link
#   OP=tmpfile         O_TMPFILE in the directory, linkat control: P-LINK-DIRTY-CANCEL error=-28; fix: site=link-tmpfile
#   OP=rename          D/f<odd> moved in under a new name control: P217-RENAME-DIRTYCANCEL rc=-28; fix: site=rename
#                      (12 directories, not 16: D holds 256 sources)
#   OP=rename-whiteout the same with renameat2 RENAME_WHITEOUT: xfs_rename makes
#                      the whiteout inode on the unlinked list, and the rename's
#                      own transaction takes it off (dirtying the AGI) before the
#                      target name's insert allocates
#                                                         control: P217-RENAME-DIRTYCANCEL rc=-28; fix: site=rename
#                      (12 directories; a source left as a whiteout is skipped)
#
# Derived time budget: prep (run.sh's own prep_cluster budget, which includes
# host lock and VM boot waits, ~120 s for a pair) + the tree ~10 s + the fill:
# <=24 steps of 64 MiB, <=1032 of 1 MiB (an AG's worth, reached only when the
# 64 MiB phase's spills were all transient) and <=4096 of 4 KiB, a fallocate and
# a filefrag each, ~45 s + the workload: <=16 directories x ~16 creates (the inline space of a
# 512-byte inode overflows at ~16 names of this length; the bound is 120) on the
# TCP lock manager ~15 s + the release and the retry ~10 s + two unmounts
# <=90 s + the cold check (170 s) + captures ~40 s => ~485 s worst case; caller
# bound 600 s.
# A timeout IS a failure.
#
# Usage: ARM=ctl|fix [OP=create|symlink|symlink-remote|link|tmpfile|rename|rename-whiteout] [PREP=1]
#            tests/create_dir_room_lap.sh <label> [group=g2]
# Exit 0 = the arm's expectation met, 1 = not met, 2 = ABORT.
set -u
LABEL=${1:?label}; GROUP=${2:-g2}
ARM=${ARM:-}
case "$ARM" in ctl|fix) ;; *) echo "ABORT: ARM must be ctl or fix (got '$ARM')"; exit 2 ;; esac
OP=${OP:-create}
# the room check's site name on its ENOSPC line, and the control's dirty-cancel line
case "$OP" in
    create)         SITE=create;       CTL_PAT='P-CREATE-DIRTY-CANCEL site=dir-create-child error=-28 ' ;;
    symlink)        SITE=symlink;      CTL_PAT='P-SYMLINK-DIRTY-CANCEL site=dir-create-child error=-28 ' ;;
    symlink-remote) SITE=symlink;      CTL_PAT='P-SYMLINK-DIRTY-CANCEL site=write-target error=-28 ' ;;
    link)           SITE=link;         CTL_PAT='P-LINK-DIRTY-CANCEL error=-28 ' ;;
    tmpfile)        SITE=link-tmpfile; CTL_PAT='P-LINK-DIRTY-CANCEL error=-28 ' ;;
    rename)         SITE=rename;       CTL_PAT='P217-RENAME-DIRTYCANCEL rc=-28 ' ;;
    rename-whiteout) SITE=rename;      CTL_PAT='P217-RENAME-DIRTYCANCEL rc=-28 ' ;;
    *) echo "ABORT: OP must be create, symlink, symlink-remote, link, tmpfile, rename or rename-whiteout (got '$OP')"; exit 2 ;;
esac
# any operation's dirty cancel: none may appear in the fix arm
DIRTY_PAT='P-CREATE-DIRTY-CANCEL \|P-SYMLINK-DIRTY-CANCEL \|P-LINK-DIRTY-CANCEL \|P217-RENAME-DIRTYCANCEL '
PREP=${PREP:-1}
cd "$(dirname "$0")/.." || exit 2
SSH=tools/mxfs_sshpass.sh
MNT=${MXFS_MNT:-/mnt/shared}
P=/sys/module/mxfs/parameters
read -r N1 N2 rest <<< "$(tools/mxfs_lab.sh group "$GROUP")"
[ -n "${N1:-}" ] && [ -n "${N2:-}" ] || { echo "ABORT: group $GROUP has no two nodes"; exit 2; }
# a pool rig's LUN is found by the node set it is bound to (tests/lib/rig.sh
# mxfs_pool_field): the group's whole membership, as its prep binds it
export MXFS_NODE_LIST="$(tools/mxfs_lab.sh group "$GROUP" | tr -s ' ' ',')"
. "$(dirname "$0")/lib/runlock.sh"
vmhold_take "create_dir_room $LABEL" "$N1" "$N2" || { echo "ABORT: could not hold the VMs $N1 $N2"; exit 2; }
( setsid tools/vm_pool.sh release --after $$ "$N1" "$N2" </dev/null >/dev/null 2>&1 & )
OUT=/mxfs/evidence/$(date -u +%Y%m%dT%H%M%SZ)_cdroom_$LABEL
mkdir -p "$OUT"
t0=$(date +%s); el() { echo $(( $(date +%s) - t0 )); }
SV=$(modinfo -F srcversion mxfs.ko 2>/dev/null)
ROOM=$([ "$ARM" = ctl ] && echo 0 || echo 1)
A=$N1; B=$N2
echo "=== create_dir_room label=$LABEL arm=$ARM op=$OP create_dir_room=$ROOM group=$GROUP A=$A B=$B sv=$SV out=$OUT $(date -u +%FT%TZ) ==="
if [ "$PREP" = 1 ]; then
    # No outer timeout: run.sh grades prep_cluster against its own budget.
    MXFS_LOG_SLICES=2 MXFS_MKFS_OPTS="-d 2G" MXFS_FORCE_PREP=1 ./run.sh 2/net/mesh/direct --group "$GROUP" prep_cluster > "$OUT/prep.log" 2>&1; prc=$?
    echo "  MEASURED prep: rc=$prc $(grep -a 'prep_cluster OK' "$OUT/prep.log" | tail -1 | cut -c1-160)"
    [ "$prc" = 0 ] && grep -aq 'prep_cluster OK' "$OUT/prep.log" || { echo "RESULT: ABORT label=$LABEL arm=$ARM stage=prep rc=$prc evidence=$OUT"; exit 2; }
fi
. "$(dirname "$0")/lib/rig.sh"
fails=0
MARK="CDR-$LABEL-$$"
KF=/root/cdroom.$LABEL.kmsg

# every node: this tree's build, the switches this lap needs, mounted, the slot
for n in $A $B; do
    value_now_into info "$n" 20 "$OUT/info_$n.txt" '^INFO ' "the build, switches and slot on $n" \
        "echo INFO sv=\$(cat /sys/module/mxfs/srcversion) m=\$(grep -c ' $MNT mxfs ' /proc/mounts) room=\$(test -w $P/create_dir_room && echo 1 || echo 0) refuse=\$(test -w $P/dbg_dirty_ag_refuse && echo 1 || echo 0) spare=\$(test -w $P/dbg_dirty_ag_spare && echo 1 || echo 0) slot=\$(dmesg | grep -ao 'claimed heartbeat slot [0-9]*' | tail -1 | awk '{print \$NF}')"
    echo "  $info ($n)"
    [[ "$info" == *"sv=$SV "* ]] || { echo "RESULT: ABORT label=$LABEL arm=$ARM stage=build ($n srcversion is not the tree's $SV) evidence=$OUT"; exit 2; }
    [[ "$info" == *"m=1 room=1 refuse=1 spare=1 "* ]] || { echo "RESULT: ABORT label=$LABEL arm=$ARM stage=switches ($n: not mounted, or a switch is missing) evidence=$OUT"; exit 2; }
done
ASLOT=$(grep -ao 'slot=[0-9]*' "$OUT/info_$A.txt" | head -1 | cut -d= -f2)
[ -n "$ASLOT" ] || { echo "RESULT: ABORT label=$LABEL arm=$ARM stage=slot ($A logged no slot claim) evidence=$OUT"; exit 2; }
mxfs_dev_resolve "$A"; MXFS_DEV=$MXFS_DEV_RESOLVED

# the geometry: two AGs, and what maps an inode number and a FIEMAP address to an AG
measure "$A" 30 "$OUT/geometry.txt" 'agblklog=' "the volume's geometry on $A" "/src/mxfs/tools/chk_mxfs --geometry $MXFS_DEV 2>&1"
gf() { grep -aoE "$1=[0-9]+" "$OUT/geometry.txt" | head -1 | cut -d= -f2; }
AGC=$(gf agcount); AGB=$(gf agblocks); BS=$(gf blocksize); XOFF=$(gf xfs_data_offset)
AGBLKLOG=$(gf agblklog); INOPBLOG=$(gf inopblog)
echo "  INFO geometry: agcount=$AGC agblocks=$AGB blocksize=$BS xfs_data_offset=$XOFF agblklog=$AGBLKLOG inopblog=$INOPBLOG; A=$A slot $ASLOT"
for v in "$AGC" "$AGB" "$BS" "$XOFF" "$AGBLKLOG" "$INOPBLOG"; do
    [ -n "$v" ] || { echo "RESULT: ABORT label=$LABEL arm=$ARM stage=geometry (a field is missing from chk_mxfs --geometry) evidence=$OUT"; exit 2; }
done
[ "$AGC" = 2 ] || { echo "RESULT: ABORT label=$LABEL arm=$ARM stage=geometry (agcount=$AGC, the schedule needs 2) evidence=$OUT"; exit 2; }
AGA=$(( ASLOT % 2 )); AGO=$(( 1 - AGA ))
INOSHIFT=$(( AGBLKLOG + INOPBLOG ))

rs 15 "$A" "for p in /root/cdroom.*.kmsg.pid; do [ -f \"\$p\" ] && kill \$(cat \"\$p\") 2>/dev/null; done; rm -f /root/cdroom.*.kmsg /root/cdroom.*.kmsg.pid" > /dev/null 2>&1
kmsg_follow_start "$A" "$MARK" "$KF"
win() { window_into "$1" "$A" 30 "$MARK" "$KF"; }
restore() {
    # A's switches back to their defaults, the follower stopped and deleted
    rs 15 "$A" "echo 0 > $P/dbg_dirty_ag_refuse; echo -1 > $P/dbg_dirty_ag_spare; echo 1 > $P/create_dir_room; kill \$(cat $KF.pid 2>/dev/null) 2>/dev/null; rm -f $KF $KF.pid" > /dev/null 2>&1
}
trap restore EXIT

# ── 1. the tree: D, 512 files and 16 directories; every other file removed
D=$MNT/.cdroom_$LABEL
NDIRS=16
measure "$A" 120 "$OUT/tree.txt" '^TREE ' "the tree on $A" "python3 - <<'EOF'
import os
d = '$D'
os.mkdir(d)
for i in range(512):
    os.close(os.open(os.path.join(d, 'f%03d' % i), os.O_CREAT | os.O_EXCL | os.O_WRONLY, 0o644))
for i in range($NDIRS):
    os.mkdir(os.path.join(d, 'd%02d' % i))
for i in range(0, 512, 2):
    os.unlink(os.path.join(d, 'f%03d' % i))
inos = [os.stat(os.path.join(d, 'f%03d' % i)).st_ino for i in range(1, 512, 2)]
inos += [os.stat(os.path.join(d, 'd%02d' % i)).st_ino for i in range($NDIRS)]
ags = sorted(set(i >> $INOSHIFT for i in inos))
os.sync()
print('TREE d_ino=%d files=256 dirs=$NDIRS inode_ags=%s' % (os.stat(d).st_ino, ','.join(map(str, ags))))
EOF"
echo "  $(grep -a '^TREE ' "$OUT/tree.txt") (+$(el)s)"
[ "$(grep -ao 'inode_ags=[0-9,]*' "$OUT/tree.txt" | cut -d= -f2)" = "$AGA" ] || { echo "RESULT: ABORT label=$LABEL arm=$ARM stage=tree (not every inode of the tree is in A's AG $AGA) evidence=$OUT"; exit 2; }

# ── 2. A's AG filled: 64 MiB steps, then 1 MiB steps, then 4 KiB steps, each
#       until an extent lands in the other AG
measure "$A" 240 "$OUT/fill.txt" '^FILL ' "the fill of AG $AGA on $A" "python3 - <<'EOF'
import os, re, subprocess
d, bs, agb, xoff, mine = '$D', $BS, $AGB, $XOFF, $AGA
def ext_ags(path):
    out = subprocess.run(['filefrag', '-v', path], capture_output=True, text=True).stdout
    r = []
    for line in out.splitlines():
        m = re.match(r'\s*\d+:\s+\d+\.\.\s*\d+:\s+(\d+)\.\.\s*(\d+):', line)
        if m:
            r.append(((int(m.group(1)) * bs - xoff) // (agb * bs), (int(m.group(2)) * bs - xoff) // (agb * bs)))
    return r
# A phase steps one file until a step lands outside A's AG, then starts a
# fresh file: a new file's first allocation aims at its inode's AG, A's, so a
# spill caused by that AG's lock being briefly elsewhere (a trylock miss) is
# retried there.  The phase ends when the first step of 3 fresh files in a row
# spills: A's AG has no free extent as long as the step.
def fill(prefix, step, limit):
    n = files = firsts = 0
    while n < limit:
        files += 1
        path = os.path.join(d, '%s_%d' % (prefix, files))
        fd = os.open(path, os.O_CREAT | os.O_EXCL | os.O_WRONLY, 0o644)
        k = 0
        try:
            while n < limit:
                os.posix_fallocate(fd, k * step, step)
                k += 1
                n += 1
                if any(a != mine or b != mine for a, b in ext_ags(path)):
                    break
            else:
                return n, False, files
        finally:
            os.close(fd)
        firsts = firsts + 1 if k == 1 else 1
        if firsts >= 3:
            return n, True, files
    return n, False, files
agb_mib = agb * bs >> 20
n1, s1, e1 = fill('fill_big', 64 << 20, agb_mib // 64 + 8)
n2, s2, e2 = fill('fill_mid', 1 << 20, agb_mib + 8) if s1 else (0, False, 0)
n3, s3, e3 = fill('fill_fine', bs, 4096) if s2 else (0, False, 0)
os.sync()
print('FILL big_steps=%d big_spilled=%d big_files=%d mid_steps=%d mid_spilled=%d mid_files=%d fine_steps=%d fine_spilled=%d fine_files=%d' % (n1, s1, e1, n2, s2, e2, n3, s3, e3))
EOF"
echo "  $(grep -a '^FILL ' "$OUT/fill.txt") (+$(el)s)"
fill_ok=$(grep -aq 'big_spilled=1 .*mid_spilled=1 .*fine_spilled=1 ' "$OUT/fill.txt" && echo yes || echo no)
[ "$fill_ok" = yes ] || { win "$OUT/kmsg_nofill.txt"; echo "RESULT: ABORT label=$LABEL arm=$ARM stage=fill (A's AG did not fill: no step spilled into AG $AGO) evidence=$OUT"; exit 2; }

# ── 3. the arm's switches, and the operations that overflow each directory
# The operation, the same in the workload and in the fix arm's retry: OP's name
# put into directory sd.  A rename takes the next of D's odd files still there.
OPFN="def put(op, d, sd, name):
    p = os.path.join(sd, name)
    if op == 'create':
        os.close(os.open(p, os.O_CREAT | os.O_EXCL | os.O_WRONLY, 0o644))
    elif op == 'symlink':
        os.symlink('t', p)
    elif op == 'symlink-remote':
        os.symlink('x' * 900, p)
    elif op == 'link':
        os.link(os.path.join(d, 'f001'), p)
    elif op == 'tmpfile':
        # a src_dir_fd makes os.link call linkat(AT_SYMLINK_FOLLOW), which
        # follows /proc/self/fd/N to the open file; without one it calls
        # link(2), which links the procfs symlink itself (EXDEV)
        fd = os.open(sd, os.O_TMPFILE | os.O_WRONLY, 0o644)
        dfd = os.open('/', os.O_RDONLY | os.O_DIRECTORY)
        try:
            os.link('/proc/self/fd/%d' % fd, p, src_dir_fd=dfd, follow_symlinks=True)
        finally:
            os.close(dfd)
            os.close(fd)
    elif op in ('rename', 'rename-whiteout'):
        # the next of D's odd files still there; only ENOENT means gone (a
        # shut-down filesystem answers EIO, which is the operation's result);
        # a name a whiteout rename left behind is a character device: skipped
        src = None
        for k in range(1, 512, 2):
            q = os.path.join(d, 'f%03d' % k)
            try:
                st = os.lstat(q)
            except FileNotFoundError:
                continue
            if stat.S_ISCHR(st.st_mode):
                continue
            src = q
            break
        if src is None:
            return False
        if op == 'rename':
            os.rename(src, p)
        else:
            import ctypes
            libc = ctypes.CDLL(None, use_errno=True)
            # renameat2(AT_FDCWD, src, AT_FDCWD, p, RENAME_WHITEOUT)
            if libc.renameat2(-100, src.encode(), -100, p.encode(), 4) != 0:
                e = ctypes.get_errno()
                raise OSError(e, os.strerror(e), p)
    return True"
NDIRS_OP=$(case "$OP" in rename|rename-whiteout) echo 12 ;; *) echo "$NDIRS" ;; esac)
value_now_into armed "$A" 15 "$OUT/arm.txt" '^ARMED ' "the switches on $A" \
    "echo $ROOM > $P/create_dir_room && echo $AGA > $P/dbg_dirty_ag_spare && echo 1 > $P/dbg_dirty_ag_refuse && echo ARMED room=\$(cat $P/create_dir_room) refuse=\$(cat $P/dbg_dirty_ag_refuse) spare=\$(cat $P/dbg_dirty_ag_spare)"
echo "  A $armed"
ck "create_dir_room is the arm's ($ARM)" "$(echo "$armed" | grep -ao 'room=[0-9]*')" "room=$ROOM"
ck "the dirty-transaction AG refusal is armed" "$(echo "$armed" | grep -ao 'refuse=[0-9]*')" "refuse=1"
ck "the refusal spares A's AG $AGA" "$(echo "$armed" | grep -ao 'spare=-*[0-9]*')" "spare=$AGA"
measure "$A" 180 "$OUT/work.txt" '^WORK ' "the overflowing ${OP}s on $A" "python3 - <<'EOF'
import os, errno, stat
$OPFN
d, bs, op = '$D', $BS, '$OP'
r = dict(creates=0, conv=0, enospc=0, other=0)
first = ''
stop = False
exhausted = 0
for i in range($NDIRS_OP):
    sd = os.path.join(d, 'd%02d' % i)
    for j in range(120):
        try:
            if not put(op, d, sd, 'n%010d' % j):
                exhausted = 1
                stop = True
                break
            r['creates'] += 1
            converted = os.stat(sd).st_size >= bs
        except OSError as e:
            if e.errno == errno.ENOSPC:
                r['enospc'] += 1
                print('CREATE-ENOSPC dir=d%02d name=n%010d' % (i, j))
                break
            r['other'] += 1
            first = first or '%s:d%02d/n%010d' % (errno.errorcode.get(e.errno, str(e.errno)), i, j)
            stop = True
            break
        if converted:
            r['conv'] += 1
            break
    if stop:
        break
print('WORK op=%s creates=%d conv=%d enospc=%d other=%d exhausted=%d first_other=%s' % (op, r['creates'], r['conv'], r['enospc'], r['other'], exhausted, first or '-'))
EOF"
echo "  $(grep -a '^WORK ' "$OUT/work.txt") (+$(el)s)"
value_now_into disarmed "$A" 15 "$OUT/disarm.txt" '^DISARMED ' "the switches' release on $A" \
    "echo 0 > $P/dbg_dirty_ag_refuse && echo -1 > $P/dbg_dirty_ag_spare && echo 1 > $P/create_dir_room && echo DISARMED refuse=\$(cat $P/dbg_dirty_ag_refuse) spare=\$(cat $P/dbg_dirty_ag_spare) room=\$(cat $P/create_dir_room) m=\$(grep -c ' $MNT mxfs ' /proc/mounts)"
wf() { grep -a '^WORK ' "$OUT/work.txt" | grep -aoE "$1=[0-9]+" | cut -d= -f2; }
creates=$(wf creates); conv=$(wf conv); enospc=$(wf enospc); other=$(wf other)
first_enospc=$(grep -a '^CREATE-ENOSPC ' "$OUT/work.txt" | head -1)

# ── 4. the kernel's account
win "$OUT/kmsg_work.txt"
F=$OUT/kmsg_work.txt
grep -a 'P-CREATE-DIR-ROOM\|DIRTY-CANCEL\|DIRTYCANCEL\|P-DBG-DIRTY-AG-REFUSE\|Internal error\|Shutting down\|Corruption of in-memory' "$F" | cut -c1-260 | head -24 | sed 's/^/    A /'
count_file_into refused "$F" 'P-DBG-DIRTY-AG-REFUSE '
count_file_into refused_room "$F" 'P-DBG-DIRTY-AG-REFUSE .* room=1 '
count_file_into roomenospc "$F" 'P-CREATE-DIR-ROOM-ENOSPC '
count_file_into roomenospc_site "$F" "P-CREATE-DIR-ROOM-ENOSPC site=$SITE "
count_file_into dirty "$F" "$DIRTY_PAT"
count_file_into ctl_hit "$F" "$CTL_PAT"
count_file_into shut "$F" 'Shutting down filesystem'
roomline=$(grep -a "P-CREATE-DIR-ROOM-ENOSPC site=$SITE " "$F" | head -1)
rfull=$(echo "$roomline" | grep -ao ' full=[0-9]*' | cut -d= -f2)
rskip=$(echo "$roomline" | grep -ao ' skipped=[0-9]*' | cut -d= -f2)
exhausted=$(grep -a '^WORK ' "$OUT/work.txt" | grep -ao 'exhausted=[0-9]*' | cut -d= -f2)
echo "  MEASURED work: op=$OP operations=$creates conversions=$conv enospc=$enospc other=$other sources_exhausted=${exhausted:-?}; first ENOSPC: ${first_enospc:-none}"
echo "  MEASURED kernel: P-DBG-DIRTY-AG-REFUSE=$refused (room check: $refused_room) P-CREATE-DIR-ROOM-ENOSPC=$roomenospc (site=$SITE: $roomenospc_site, full=${rfull:-?} skipped=${rskip:-?}) dirty cancels=$dirty (the control's [$CTL_PAT]: $ctl_hit) shutdown=$shut"
[ "$refused" -ge 1 ] || { echo "RESULT: ABORT label=$LABEL arm=$ARM op=$OP stage=exposure (no AG lock was refused: no ${OP}'s insert reached the other AG) evidence=$OUT"; exit 2; }
# a remote symlink allocates its target block whether or not its name fits, so
# the first one in each directory is the refused one and none precedes it
[ "$OP" = symlink-remote ] || ckge "${OP}s ran before the first overflow" "$creates" 1
if [ "$ARM" = ctl ]; then
    ckge "(control) the ${OP}'s allocation failed ENOSPC in its dirty transaction ($CTL_PAT)" "$ctl_hit" 1
    ckge "(control) A shut its filesystem down" "$shut" 1
    ckge "(control) an operation after the shutdown failed (EIO)" "$other" 1
    ck "(control) the room check stayed off (ZERO P-CREATE-DIR-ROOM-ENOSPC)" "$roomenospc" "0"
else
    ckge "the ${OP}'s room check refused it ENOSPC (site=$SITE)" "$roomenospc_site" 1
    ckge "the refusal found A's AG without room" "${rfull:-}" 1
    ckge "the refusal found the other AG refused" "${rskip:-}" 1
    ckge "the workload saw ENOSPC" "$enospc" 1
    ck "no operation failed with anything else" "$other" "0"
    ck "no dirty cancel of any operation" "$dirty" "0"
    ck "no shutdown" "$shut" "0"
    # ' m=': the line's room= field ends in m= as well
    ck "A is still mounted" "$(echo "$disarmed" | grep -ao ' m=[0-9]*' | tr -d ' ')" "m=1"
    # the refused name, put in once the fill is gone and the refusal is off
    nd=$(echo "$first_enospc" | grep -ao 'dir=d[0-9]*' | cut -d= -f2); nn=$(echo "$first_enospc" | grep -ao 'name=n[0-9]*' | cut -d= -f2)
    value_now_into retry "$A" 120 "$OUT/retry.txt" '^RETRY ' "the refused $OP, retried on $A" "python3 - <<'EOF'
import os, errno, glob, stat
$OPFN
for f in glob.glob(os.path.join('$D', 'fill_*')):
    os.unlink(f)
os.sync()
try:
    ok = put('$OP', '$D', '$D/$nd', '$nn')
    print('RETRY rc=%s dir_size=%d' % ('0' if ok else 'NOSOURCE', os.stat('$D/$nd').st_size))
except OSError as e:
    print('RETRY rc=%s' % errno.errorcode.get(e.errno, str(e.errno)))
EOF"
    echo "  $retry"
    ck "the refused name was put in after the fill was removed" "$(echo "$retry" | grep -ao 'rc=[0-9A-Z]*')" "rc=0"
fi

# ── 5. the platter, cold
for n in $B $A; do
    measure "$n" 60 "$OUT/umount_$n.txt" '^umount_rc=' "the unmount of $n" "timeout 45 umount $MNT; echo umount_rc=\$? mounted=\$(grep -c ' $MNT mxfs ' /proc/mounts)"
done
ck "A unmounted for the cold check" "$(grep -ao 'mounted=[0-9]*' "$OUT/umount_$A.txt" | cut -d= -f2)" "0"
ck "B unmounted for the cold check" "$(grep -ao 'mounted=[0-9]*' "$OUT/umount_$B.txt" | cut -d= -f2)" "0"
measure "$A" 200 "$OUT/chk_cold.txt" '^chk_rc=' "the cold chk_mxfs -n on $A" "timeout 170 /src/mxfs/tools/chk_mxfs -n $MXFS_DEV > /tmp/chk_cold_$LABEL.txt 2>&1; echo chk_rc=\$?; grep -a 'ERROR\|unlinked\|leak' /tmp/chk_cold_$LABEL.txt | head -24; tail -3 /tmp/chk_cold_$LABEL.txt"
sed 's/^/    /' "$OUT/chk_cold.txt" | head -30
win "$OUT/kmsg_final.txt"
count_file_into bug "$OUT/kmsg_final.txt" '\bBUG: \|Oops\|WARNING: '
ck "A: no BUG/Oops/WARNING" "$bug" "0"
if [ "$ARM" = ctl ]; then
    echo "  INFO (control) cold check recorded, not graded: chk_rc=$(grep -ao '^chk_rc=[0-9]*' "$OUT/chk_cold.txt" | cut -d= -f2) (the shutdown leaves A's journal slice unreplayed)"
else
    ck "chk_mxfs -n is clean (rc=0)" "$(grep -ao '^chk_rc=[0-9]*' "$OUT/chk_cold.txt" | cut -d= -f2)" "0"
fi
echo "=== create_dir_room $LABEL arm=$ARM op=$OP: fails=$fails wall=$(el)s out=$OUT -- the LUN must be re-prepared before any other test ==="
echo "RESULT: $([ "$fails" = 0 ] && echo PASS || echo FAIL) label=$LABEL arm=$ARM op=$OP expect=$([ "$ARM" = ctl ] && echo shutdown || echo enospc) create_dir_room=$ROOM ops=$creates conv=$conv enospc=$enospc other=$other dirty=$dirty ctl_hit=$ctl_hit room_enospc=$roomenospc fails=$fails wall=$(el)s evidence=$OUT"
[ "$fails" = 0 ]
