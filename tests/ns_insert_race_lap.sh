#!/bin/bash
# tests/ns_insert_race_lap.sh — a symlink or a link whose name a peer creates
# between the VFS lookup and the parent's cross-node EX lock
# (D-SYMLINK-AND-LINK-INSERT-A-NAME-A-PEER-CREATED-AFTER-THE-LOOKUP-NO-RECHECK),
# on two nodes of the network lock manager.
#
# THE HAZARD.  The VFS hands xfs_symlink and xfs_link a name its own lookup found
# absent.  The parent's cross-node EX acquire that follows reloads the
# directory, so a name a peer created in between is in it, and neither
# operation looked for it before the fix.  No format's insert compares names:
# the shortform, block, leaf and node addname all add a second entry of the
# same name, a corrupt directory (in node format the insert's lookup,
# xfs_dir2_leafn_lookup_for_addname in xfs/libxfs/xfs_dir2_node.c, answers
# ENOENT without comparing a name, and xfs_dir2_node_addname inserts on it).
# xfs_create re-checks at that point; with ns_insert_recheck=1 a symlink and a
# link do too.
#
# THE SCHEDULE.  On node A (the group's first) the lap makes directory X with
# FORM's number of entries (sf 5, block 60, leaf 300, node 2000: the directory's
# on-disk format) and a source file beside it for a link.  B lists X, so the
# directory's lock moves between the nodes before the race as in use.  A arms
# dbg_ns_insert_hold_ms (TEST ONLY: the next symlink or link on A waits after the
# VFS found its name absent and before the parent's cross-node EX lock) and the
# arm's ns_insert_recheck, then starts OP on X/N in the background.  When A's
# kernel log shows the hold, B creates X/N (a regular file) and commits; the
# lap then requires that A's hold had not ended when B's create returned.
#   ARM=ctl  ns_insert_recheck=0: A's operation inserts N a second time, in
#            every format: rc=0 and N listed twice by a raw readdir on both
#            nodes, and the cold chk_mxfs -n reports the duplicate (rc nonzero,
#            an ERROR saying N 'is listed 2 times').
#   ARM=fix  ns_insert_recheck=1 (the default): P-NS-INSERT-EXISTS, A's
#            operation fails EEXIST with nothing inserted, N listed once on both
#            nodes, A's lookup of N finds B's file (the stale negative dentry
#            dropped), no dirty cancel, no shutdown, cold chk_mxfs -n clean.
# EXPOSED only when A held (P-DBG-NS-INSERT-HOLD op=<symlink|link>), B's create
# succeeded, and A's hold was still on when it returned; otherwise ABORT.
#   OP=symlink  ln -s t X/N (os.symlink)
#   OP=link     a hard link of X's sibling file as X/N (os.link)
#   OP=tmpfile  an O_TMPFILE made in X and linked as X/N (linkat): xfs_link with
#               the inode still on the unlinked list, whose removal dirties the
#               transaction before the insert
#
# Derived time budget: prep (run.sh's own prep_cluster budget, ~30 s measured
# for a pair) + the tree (<=2000 creates on the TCP lock manager ~15 s) + B's
# listing ~5 s + the race (the 8 s hold, the polls and B's create ~15 s) + A's
# operation's return and the reads ~15 s + two unmounts <=90 s + the cold check
# (170 s) + captures ~30 s => ~370 s worst case; caller bound 480 s.
# A timeout IS a failure.
#
# Usage: ARM=ctl|fix OP=symlink|link|tmpfile FORM=sf|block|leaf|node [PREP=1]
#            tests/ns_insert_race_lap.sh <label> [group=g2d]
# Exit 0 = the arm's expectation met, 1 = not met, 2 = ABORT.
set -u
LABEL=${1:?label}; GROUP=${2:-g2d}
ARM=${ARM:-}
case "$ARM" in ctl|fix) ;; *) echo "ABORT: ARM must be ctl or fix (got '$ARM')"; exit 2 ;; esac
OP=${OP:-symlink}
case "$OP" in
    symlink) KOP=symlink ;;
    link|tmpfile) KOP=link ;;
    *) echo "ABORT: OP must be symlink, link or tmpfile (got '$OP')"; exit 2 ;;
esac
FORM=${FORM:-sf}
case "$FORM" in
    sf) NENT=5 ;; block) NENT=60 ;; leaf) NENT=300 ;; node) NENT=2000 ;;
    *) echo "ABORT: FORM must be sf, block, leaf or node (got '$FORM')"; exit 2 ;;
esac
PREP=${PREP:-1}
HOLD_MS=8000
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
vmhold_take "ns_insert_race $LABEL" "$N1" "$N2" || { echo "ABORT: could not hold the VMs $N1 $N2"; exit 2; }
( setsid tools/vm_pool.sh release --after $$ "$N1" "$N2" </dev/null >/dev/null 2>&1 & )
OUT=/mxfs/evidence/$(date -u +%Y%m%dT%H%M%SZ)_nsrace_$LABEL
mkdir -p "$OUT"
t0=$(date +%s); el() { echo $(( $(date +%s) - t0 )); }
SV=$(modinfo -F srcversion mxfs.ko 2>/dev/null)
RECHECK=$([ "$ARM" = ctl ] && echo 0 || echo 1)
A=$N1; B=$N2
echo "=== ns_insert_race label=$LABEL arm=$ARM op=$OP form=$FORM ns_insert_recheck=$RECHECK group=$GROUP A=$A B=$B sv=$SV out=$OUT $(date -u +%FT%TZ) ==="
if [ "$PREP" = 1 ]; then
    # No outer timeout: run.sh grades prep_cluster against its own budget.
    MXFS_FORCE_PREP=1 ./run.sh 2/net/mesh/direct --group "$GROUP" prep_cluster > "$OUT/prep.log" 2>&1; prc=$?
    echo "  MEASURED prep: rc=$prc $(grep -a 'prep_cluster OK' "$OUT/prep.log" | tail -1 | cut -c1-160)"
    [ "$prc" = 0 ] && grep -aq 'prep_cluster OK' "$OUT/prep.log" || { echo "RESULT: ABORT label=$LABEL arm=$ARM stage=prep rc=$prc evidence=$OUT"; exit 2; }
fi
. "$(dirname "$0")/lib/rig.sh"
fails=0
MARK="NSR-$LABEL-$$"
KF=/root/nsrace.$LABEL.kmsg
OPF=/root/nsrace.$LABEL.op
RCF=/root/nsrace.$LABEL.rc

# every node: this tree's build, the switches this lap needs, mounted
for n in $A $B; do
    value_now_into info "$n" 20 "$OUT/info_$n.txt" '^INFO ' "the build and switches on $n" \
        "echo INFO sv=\$(cat /sys/module/mxfs/srcversion) m=\$(grep -c ' $MNT mxfs ' /proc/mounts) recheck=\$(test -w $P/ns_insert_recheck && echo 1 || echo 0) hold=\$(test -w $P/dbg_ns_insert_hold_ms && echo 1 || echo 0) end"
    echo "  $info ($n)"
    [[ "$info" == *"sv=$SV "* ]] || { echo "RESULT: ABORT label=$LABEL arm=$ARM stage=build ($n srcversion is not the tree's $SV) evidence=$OUT"; exit 2; }
    [[ "$info" == *" m=1 recheck=1 hold=1 end"* ]] || { echo "RESULT: ABORT label=$LABEL arm=$ARM stage=switches ($n: not mounted, or a switch is missing) evidence=$OUT"; exit 2; }
done
mxfs_dev_resolve "$A"; MXFS_DEV=$MXFS_DEV_RESOLVED

for n in $A $B; do
    rs 15 "$n" "for p in /root/nsrace.*.kmsg.pid; do [ -f \"\$p\" ] && kill \$(cat \"\$p\") 2>/dev/null; done; rm -f /root/nsrace.*.kmsg /root/nsrace.*.kmsg.pid /root/nsrace.*.op /root/nsrace.*.rc" > /dev/null 2>&1
    kmsg_follow_start "$n" "$MARK" "$KF"
done
# win <file> <node>: the node's followed log since the mark
win() { window_into "$1" "$2" 30 "$MARK" "$KF"; }
# kcount <node> <pattern>: a quick poll of the followed log (progress only;
# every verdict below is counted from a window that crossed the boundary)
kcount() { rs 15 "$1" "sed -n \"/$MARK/,\\\$p\" $KF | grep -ac -- '$2'" | tr -dc '0-9'; }
restore() {
    # the switches back to their defaults, the followers stopped and deleted
    for n in $A $B; do
        rs 15 "$n" "echo 0 > $P/dbg_ns_insert_hold_ms; echo 1 > $P/ns_insert_recheck; kill \$(cat $KF.pid 2>/dev/null) 2>/dev/null; rm -f $KF $KF.pid $OPF $RCF" > /dev/null 2>&1
    done
}
trap restore EXIT

# ── 1. X with FORM's entries, and the link source beside it; B lists X
R=$MNT/.nsrace_$LABEL; X=$R/x; NAME=nsrace_target
measure "$A" 120 "$OUT/tree.txt" '^TREE ' "the directory on $A" "python3 - <<'EOF'
import os
r, x = '$R', '$X'
os.mkdir(r)
os.mkdir(x)
for i in range($NENT):
    os.close(os.open(os.path.join(x, 'e%05d' % i), os.O_CREAT | os.O_EXCL | os.O_WRONLY, 0o644))
os.close(os.open(os.path.join(r, 'src'), os.O_CREAT | os.O_EXCL | os.O_WRONLY, 0o644))
os.sync()
print('TREE x_ino=%d entries=%d x_size=%d' % (os.stat(x).st_ino, len(os.listdir(x)), os.stat(x).st_size))
EOF"
echo "  $(grep -a '^TREE ' "$OUT/tree.txt") (+$(el)s)"
value_now_into blist "$B" 30 "$OUT/blist.txt" '^BLIST ' "the listing of X on $B" \
    "echo BLIST entries=\$(ls -A $X | wc -l) has_name=\$(ls -A $X | grep -cx '$NAME')"
echo "  B $blist"
ck "B sees X's entries" "$(echo "$blist" | grep -ao 'entries=[0-9]*')" "entries=$NENT"
ck "the name is absent before the race" "$(echo "$blist" | grep -ao 'has_name=[0-9]*')" "has_name=0"
# A's own negative dentry for the name, as an application's lookup leaves it
value_now_into alook "$A" 15 "$OUT/alook.txt" '^ALOOK ' "A's lookup of the name" \
    "test -e $X/$NAME && echo ALOOK present || echo ALOOK absent"
ck "A's lookup found the name absent" "$alook" "ALOOK absent"

# ── 2. the arm's switches, and A's operation held after its lookup
value_now_into armed "$A" 15 "$OUT/arm.txt" '^ARMED ' "the switches on $A" \
    "echo $RECHECK > $P/ns_insert_recheck && echo $HOLD_MS > $P/dbg_ns_insert_hold_ms && echo ARMED recheck=\$(cat $P/ns_insert_recheck) hold=\$(cat $P/dbg_ns_insert_hold_ms)"
echo "  A $armed"
ck "ns_insert_recheck is the arm's ($ARM)" "$(echo "$armed" | grep -ao 'recheck=[0-9]*')" "recheck=$RECHECK"
ck "the hold is armed" "$(echo "$armed" | grep -ao 'hold=[0-9]*')" "hold=$HOLD_MS"
measure "$A" 20 "$OUT/opstart.txt" '^OPSTARTED$' "the operation's start on $A" "cat > $OPF <<'EOF'
import os, sys, errno
op, x, name, src, rcf = sys.argv[1:6]
p = os.path.join(x, name)
try:
    if op == 'symlink':
        os.symlink('t', p)
    elif op == 'link':
        os.link(src, p)
    else:
        # a src_dir_fd makes os.link call linkat(AT_SYMLINK_FOLLOW), which
        # follows /proc/self/fd/N to the open file (link(2) gives EXDEV)
        fd = os.open(x, os.O_TMPFILE | os.O_WRONLY, 0o644)
        dfd = os.open('/', os.O_RDONLY | os.O_DIRECTORY)
        try:
            os.link('/proc/self/fd/%d' % fd, p, src_dir_fd=dfd, follow_symlinks=True)
        finally:
            os.close(dfd)
            os.close(fd)
    rc = '0'
except OSError as e:
    rc = errno.errorcode.get(e.errno, str(e.errno))
with open(rcf, 'w') as f:
    f.write('OPRC=%s\n' % rc)
EOF
nohup setsid python3 $OPF $OP $X $NAME $R/src $RCF > /dev/null 2>&1 < /dev/null &
echo OPSTARTED"
held=no
for i in $(seq 1 20); do
    c=$(kcount "$A" "P-DBG-NS-INSERT-HOLD op=$KOP ")
    [ "${c:-0}" -ge 1 ] 2>/dev/null && { held=yes; break; }
    sleep 0.25
done
[ "$held" = yes ] || { win "$OUT/kmsg_A_nohold.txt" "$A"; echo "RESULT: ABORT label=$LABEL arm=$ARM stage=hold (A's $OP never reached the hold) evidence=$OUT"; exit 2; }

# ── 3. B creates the name while A is held
value_now_into bcreate "$B" 30 "$OUT/bcreate.txt" '^BCREATE ' "B's create of the name" "python3 - <<'EOF'
import os, errno
p = '$X/$NAME'
try:
    os.close(os.open(p, os.O_CREAT | os.O_EXCL | os.O_WRONLY, 0o644))
    os.sync()
    print('BCREATE rc=0 ino=%d' % os.stat(p).st_ino)
except OSError as e:
    print('BCREATE rc=%s ino=0' % errno.errorcode.get(e.errno, str(e.errno)))
EOF"
win "$OUT/kmsg_A_afterB.txt" "$A"
count_file_into hold_end "$OUT/kmsg_A_afterB.txt" "P-DBG-NS-INSERT-HOLD-END op=$KOP "
echo "  B $bcreate; A's hold ended before B's create returned: $hold_end (+$(el)s)"
[ "$(echo "$bcreate" | grep -ao 'rc=[0-9A-Z]*')" = rc=0 ] || { echo "RESULT: ABORT label=$LABEL arm=$ARM stage=peer-create (B's create did not succeed: $bcreate) evidence=$OUT"; exit 2; }
[ "$hold_end" = 0 ] || { echo "RESULT: ABORT label=$LABEL arm=$ARM stage=window (A's hold ended before B's create returned: no race) evidence=$OUT"; exit 2; }
BINO=$(echo "$bcreate" | grep -ao 'ino=[0-9]*' | cut -d= -f2)

# ── 4. A's operation returns
oprc=
for i in $(seq 1 40); do
    oprc=$(rs 15 "$A" "cat $RCF 2>/dev/null" | grep -a '^OPRC=' | head -1)
    [ -n "$oprc" ] && break
    sleep 0.5
done
value_now_into oprc "$A" 15 "$OUT/oprc.txt" '^OPRC=' "A's $OP result" "cat $RCF 2>/dev/null || echo OPRC=none"
echo "  A $OP: $oprc (+$(el)s)"

# ── 5. the directory read raw on both nodes, and A's lookup of the name
for n in $A $B; do
    value_now_into rd "$n" 30 "$OUT/read_$n.txt" '^READ ' "the raw readdir of X on $n" "python3 - <<'EOF'
import os
x, name = '$X', '$NAME'
names = os.listdir(x)
try:
    st = os.lstat(os.path.join(x, name))
    kind = 'lnk' if os.path.islink(os.path.join(x, name)) else ('reg' if os.path.isfile(os.path.join(x, name)) else 'other')
    ino = st.st_ino
except OSError:
    kind, ino = 'none', 0
print('READ count=%d entries=%d unique=%d kind=%s ino=%d mounted=%d' % (names.count(name), len(names), len(set(names)), kind, ino, open('/proc/mounts').read().count(' $MNT mxfs ')))
EOF"
    printf -v "read_$n" '%s' "$rd"
    echo "  $n $rd"
done
RA_VAR=read_$A; RB_VAR=read_$B; RA=${!RA_VAR}; RB=${!RB_VAR}
rf() { echo "$1" | grep -ao " $2=[0-9a-z]*" | cut -d= -f2; }

# ── 6. the kernel's account
win "$OUT/kmsg_A.txt" "$A"
F=$OUT/kmsg_A.txt
grep -a 'P-DBG-NS-INSERT-HOLD\|P-NS-INSERT-EXISTS\|DIRTY-CANCEL\|Internal error\|Shutting down\|Corruption' "$F" | cut -c1-240 | head -16 | sed 's/^/    A /'
count_file_into nexists "$F" "P-NS-INSERT-EXISTS op=$KOP "
count_file_into dirty "$F" 'P-SYMLINK-DIRTY-CANCEL \|P-LINK-DIRTY-CANCEL '
count_file_into dirty17 "$F" 'P-SYMLINK-DIRTY-CANCEL .*error=-17 '
count_file_into shut "$F" 'Shutting down filesystem'
echo "  MEASURED A: $oprc; X on A: count=$(rf "$RA" count) kind=$(rf "$RA" kind) ino=$(rf "$RA" ino); X on B: count=$(rf "$RB" count) kind=$(rf "$RB" kind); B's inode $BINO; P-NS-INSERT-EXISTS=$nexists dirty cancels=$dirty (error=-17: $dirty17) shutdown=$shut"
if [ "$ARM" = ctl ]; then
    ck "(control) the re-check stayed off (ZERO P-NS-INSERT-EXISTS)" "$nexists" "0"
    ck "(control) A's $OP succeeded" "$oprc" "OPRC=0"
    ck "(control) X on A lists the name twice" "$(rf "$RA" count)" "2"
    ck "(control) X on B lists the name twice" "$(rf "$RB" count)" "2"
else
    ckge "the re-check found the peer's name (P-NS-INSERT-EXISTS op=$KOP)" "$nexists" 1
    ck "A's $OP failed EEXIST" "$oprc" "OPRC=EEXIST"
    ck "X on A lists the name once" "$(rf "$RA" count)" "1"
    ck "X on B lists the name once" "$(rf "$RB" count)" "1"
    ck "A's lookup finds B's file" "$(rf "$RA" kind)/$(rf "$RA" ino)" "reg/$BINO"
    ck "no dirty cancel" "$dirty" "0"
    ck "no shutdown" "$shut" "0"
    ck "A is still mounted" "$(rf "$RA" mounted)" "1"
fi

# ── 7. the platter, cold
for n in $B $A; do
    measure "$n" 60 "$OUT/umount_$n.txt" '^umount_rc=' "the unmount of $n" "timeout 45 umount $MNT; echo umount_rc=\$? mounted=\$(grep -c ' $MNT mxfs ' /proc/mounts)"
done
ck "A unmounted for the cold check" "$(grep -ao 'mounted=[0-9]*' "$OUT/umount_$A.txt" | cut -d= -f2)" "0"
ck "B unmounted for the cold check" "$(grep -ao 'mounted=[0-9]*' "$OUT/umount_$B.txt" | cut -d= -f2)" "0"
measure "$A" 200 "$OUT/chk_cold.txt" '^chk_rc=' "the cold chk_mxfs -n on $A" "timeout 170 /src/mxfs/tools/chk_mxfs -n $MXFS_DEV > /tmp/chk_cold_$LABEL.txt 2>&1; echo chk_rc=\$?; grep -a 'ERROR\|dup\|name' /tmp/chk_cold_$LABEL.txt | head -24; tail -3 /tmp/chk_cold_$LABEL.txt"
sed 's/^/    /' "$OUT/chk_cold.txt" | head -30
win "$OUT/kmsg_final.txt" "$A"
count_file_into bug "$OUT/kmsg_final.txt" '\bBUG: \|Oops\|WARNING: '
ck "A: no BUG/Oops/WARNING" "$bug" "0"
chkrc=$(grep -ao '^chk_rc=[0-9]*' "$OUT/chk_cold.txt" | cut -d= -f2)
if [ "$ARM" = ctl ]; then
    count_file_into dupline "$OUT/chk_cold.txt" "name '$NAME' is listed 2 times"
    ck "(control) chk_mxfs -n fails the volume (rc nonzero)" "$([ -n "$chkrc" ] && [ "$chkrc" != 0 ] && echo nonzero || echo "${chkrc:-none}")" "nonzero"
    ckge "(control) chk_mxfs -n names $NAME as listed twice" "$dupline" 1
else
    ck "chk_mxfs -n is clean (rc=0)" "$chkrc" "0"
fi
echo "=== ns_insert_race $LABEL arm=$ARM op=$OP form=$FORM: fails=$fails wall=$(el)s out=$OUT -- the LUN must be re-prepared before any other test ==="
echo "RESULT: $([ "$fails" = 0 ] && echo PASS || echo FAIL) label=$LABEL arm=$ARM op=$OP form=$FORM recheck=$RECHECK a_rc=${oprc#OPRC=} count_a=$(rf "$RA" count) count_b=$(rf "$RB" count) exists=$nexists dirty=$dirty shutdown=$shut chk_rc=$chkrc fails=$fails wall=$(el)s evidence=$OUT"
[ "$fails" = 0 ]
