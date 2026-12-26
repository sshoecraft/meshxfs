#!/bin/bash
# memb_unreached_ab.sh — a TCP mount that cannot discover its live peer: is it
# refused at the membership-settle gate with the cause and the fix named, or
# does it spend the root inode's lock retries, shut its filesystem down and
# leave mount(8) printing "can't read superblock" about 40 s later?
#
# For D-A-MOUNT-THAT-CANNOT-DISCOVER-ITS-LIVE-PEER-FAILS-AS-CANT-READ-SUPERBLOCK.
# The incident (0.89.84, test3/test4, QNAP LUN): multicast DROP rules left on
# both nodes by an aborted harness round, test3 mounted, test4's plain mount
# logged 'discovery broadcast failed', P-MEMB-SETTLE-TIMEOUT at +11 s, three
# root-inode EX lock failures after 60 retries, a filesystem shutdown,
# P-WITHDRAW, P960-REFUSED-MOUNT-NOCOVER, and mount rc=32 "can't read
# superblock" at ~40 s.  Here the same condition is made on purpose and on B
# only: B drops all multicast (224.0.0.0/4, in and out), which carries both
# discovery and the lease, and mounts with no peer= while A stays mounted.
#
# One same-build knob between the arms: memb_unreached_refuse (dlm/v5_mount.c),
# written on B and read back before anything else; 0 is the control.
#
# MUA_BLOCK=links (D-MOUNT-PARKED-ON-UNGRANTABLE-ROOT-LOCK-WAITS-INDEFINITELY):
# B keeps multicast and drops its TCP lock links instead (7600 and the NET2
# links 7610-7673, both directions), so discovery and the lease still see A,
# the settle gate passes, and the root inode lock's master cannot be reached.
# With it, MUA_KNOB=deadline makes the knob B's mount_root_deadline_ms (H-JMB2):
# <knob> 0 writes 0 (no deadline, the control), 1 writes 25000 (the default);
# memb_unreached_refuse is then left as loaded.  MUA_KNOB=connect makes it B's
# tcp_connect_timeout_ms (H-DSC1: a refused mount's unwind joins discovery's
# receiver, which was blocked in an unbounded connect to the black-holed
# peer): <knob> 0 writes 0 (the connect waits for TCP, the control), 1 writes
# 2000 (the default); mount_root_deadline_ms is left as loaded and recorded.
# MUA_KNOB=retire makes it A's clean_depart_retire_id
# (D-REJOIN-AFTER-A-REFUSED-JOIN-REFUSED-OR-SLOW-WITH-LINKS-RESTORED: A joined
# B's cleanly departed incarnation back from its late announces, and B's next
# mount met that ghost in A's view): <knob> 0 is the control, 1 the default;
# B's knobs are left as loaded and recorded.
# MUA_KNOB=rootfrom makes it B's mount_root_deadline_from_admit
# (D-MOUNT-PARKED-ON-UNGRANTABLE-ROOT-LOCK-WAITS-INDEFINITELY: counted from the
# admit, B's refused mount returned 30.2-31.6 s after it began): <knob> 0
# writes 1 (from the admit, the control), 1 writes 2 (the later of the mount's
# start + mount_root_deadline_ms and the admit + mount_root_floor_ms, the
# default); B's other knobs are left as loaded and recorded.
# The defaults (MUA_BLOCK=multicast, MUA_KNOB=refuse) are the lap as it was.
# Every knob written is put back to its loaded value when the lap exits, so a
# later run.sh row does not find the module's parameters changed under its
# prep marker (lapq_dsc3's chk_clean refused on tcp_connect_timeout_ms=0).
#
# Steps: knob on B -> A starts a write loop (one 4 KiB file + fsync a second,
# for the whole lap) -> B unmounts -> B starts a kernel-log capture -> B drops
# multicast -> B mounts with no peer= (timed; stderr kept) -> B's capture read
# -> multicast restored on B -> B mounts again (rc and wall) -> A's loop
# stopped and its errors counted.  Multicast is restored on every exit.
#
# Usage: tests/memb_unreached_ab.sh <label> <knob 0|1> <A> <B>
#   The group must already be prepared (2/net/mesh/direct or mpath) with both
#   nodes mounted; the LUN is resolved from B's live mount.
# Prints one line:
#   RESULT: MEASURED|ABORT label=<l> knob=<k> mount_rc=<rc|hung> mount_ms=<ms>
#     late_mount=<0|1|-> refuse_line=<n> err_msg=<0|1> err_errno=<0|1> err_msg_fc=<0|1|->
#     superblock_msg=<0|1> settle_timeout=<n> lockfail=<n> park=<n>
#     deadline=<n> connect_tmo=<n> hung_task=<n>
#     withdraw=<n> shutdown=<n> remount_rc=<rc> remount_ms=<ms> a_writes=<n>
#     a_errors=<n> root_acq_deadline=<n> rm_deadline=<n> evidence=<dir>
#   root_acq_deadline: P-ACQ-DEADLINE / P-LKRETRY-DEADLINE /
#   P-IMAP-UNTRUSTED-AGLOCK-DEADLINE lines for the root
#   inode (ino=128) in B's first mount: the mount reached its root lookup and
#   could not be granted it, whichever way the master's silence reached it
#   (lockfail counts only the exhausted-retry form, which a bounded connect
#   turns into transport failures).  rm_deadline: the same refusal lines, and
#   P-MOUNT-ROOT-DEADLINE, in B's remount.  A's kernel log for the whole lap is
#   kept as kmsg_<A>.txt and B's for the remount as kmsg_<B>_remount.txt
#   (D-REJOIN-AFTER-A-REFUSED-JOIN-REFUSED-OR-SLOW-WITH-LINKS-RESTORED: a
#   remount refused after the links came back, with neither side's log of it).
#   err_msg: mount(8)'s stderr carries the refusal's reason.  This rig's
#   mount(8) is util-linux 2.39, which mounts through fsopen/fsconfig and never
#   reads the mount context, so no kernel text can reach it there; err_errno:
#   its stderr names the cause by the errno alone ("No route to host");
#   err_msg_fc: the fix arm mounts once more under the drop through
#   tests/fsopen_mount.py, which reads the context as util-linux >= 2.40 does,
#   and the reason names the cause ('-' on the control, which does not).
#   lockfail/park: the root inode's exhausted retry rounds and P-LKRETRY-PARK
#   lines, the path a mount past the settle gate takes.  mount_rc=hung: the
#   mount answered neither its TERM at 70 s nor its KILL at 100 s; late_mount:
#   whether such a mount ended mounted once multicast was restored.
#   The arm grades nothing; the queue that runs it carries the rules.
#
# derived bound: knob write and read-back 15 + A's loop start 15 + B's umount
# 30 + capture start 15 + multicast drop 15 + the mount 110 (the control's
# measured ~40 s on 0.89.84, the 70 s observation window for it, the KILL 30 s
# later, a 10 s ssh margin) + capture read 30 + the fix arm's context mount 35
# (the 15 s gate, a 5 s liveness pass, the teardown) + restore 15 + a hung
# mount's late answer 75 (control only; a fix arm never hangs) + the remount 40
# (a joining mount ~5-8 s on this rig, plus a settle) + A's loop stop and read
# 20 = 415 s; a fix arm, which refuses in ~17 s and never hangs, 300 s.  The
# kernel-log captures add A's start 15 and read 30 and B's remount capture's
# start 15 and read 30: 505 s, a fix arm 390 s.  The B-remount marker written
# into A's log adds 10, and the module and parameter checks (both nodes, then
# the knob) 15 x 4: 575 s, a fix arm 460 s.  Putting the knob back on exit adds
# 15: 590 s, a fix arm 475 s.
set -u
LABEL=${1:?label}; K=${2:?knob 0|1}; A=${3:?A}; B=${4:?B}
case $K in 0|1) ;; *) echo "RESULT: ABORT label=$LABEL -- knob must be 0 or 1"; exit 2 ;; esac
REPO=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd); cd "$REPO" || exit 2
SSH=tools/mxfs_sshpass.sh
OUT=/mxfs/evidence/$(date -u +%Y%m%dT%H%M%SZ)_memb_unreached_$LABEL
mkdir -p "$OUT"
. tests/lib/rig.sh
MARK="MUA-$LABEL-$$"
P=/sys/module/mxfs/parameters
on() { local n=$1 t=$2; shift 2; timeout "$t" $SSH "$n" "$*" < /dev/null 2>/dev/null | grep -av '^Warning\|^Unauthorized\|^If you'; }
BLK="if command -v iptables >/dev/null; then iptables -I INPUT -d 224.0.0.0/4 -j DROP && iptables -I OUTPUT -d 224.0.0.0/4 -j DROP && echo blocked; else nft add table inet mxfs_mua && nft add chain inet mxfs_mua in { type filter hook input priority 0 \\; } && nft add chain inet mxfs_mua out { type filter hook output priority 0 \\; } && nft add rule inet mxfs_mua in ip daddr 224.0.0.0/4 drop && nft add rule inet mxfs_mua out ip daddr 224.0.0.0/4 drop && echo blocked; fi"
UNBLK="if command -v iptables >/dev/null; then while iptables -D INPUT -d 224.0.0.0/4 -j DROP 2>/dev/null; do :; done; while iptables -D OUTPUT -d 224.0.0.0/4 -j DROP 2>/dev/null; do :; done; echo unblocked; else nft delete table inet mxfs_mua 2>/dev/null; echo unblocked; fi"
MUA_BLOCK=${MUA_BLOCK:-multicast}
MUA_KNOB=${MUA_KNOB:-refuse}
case $MUA_BLOCK in multicast|links) ;; *) echo "RESULT: ABORT label=$LABEL -- MUA_BLOCK must be multicast or links"; exit 2 ;; esac
case $MUA_KNOB in refuse|deadline|connect|retire|rootfrom) ;; *) echo "RESULT: ABORT label=$LABEL -- MUA_KNOB must be refuse, deadline, connect, retire or rootfrom"; exit 2 ;; esac
if [ "$MUA_BLOCK" = links ]; then
    # the lock links, every direction: B's requests out, A's in, and the
    # answers on connections either side opened
    LP="7600,7610:7673"; LN="{ 7600, 7610-7673 }"
    BLK="if command -v iptables >/dev/null; then for c in INPUT OUTPUT; do for d in dports sports; do iptables -I \$c -p tcp -m multiport --\$d $LP -j DROP || exit 1; done; done; echo blocked; else nft add table inet mxfs_mua && nft add chain inet mxfs_mua in { type filter hook input priority 0 \\; } && nft add chain inet mxfs_mua out { type filter hook output priority 0 \\; } && for c in in out; do nft add rule inet mxfs_mua \$c tcp dport $LN drop && nft add rule inet mxfs_mua \$c tcp sport $LN drop || exit 1; done; echo blocked; fi"
    UNBLK="if command -v iptables >/dev/null; then for c in INPUT OUTPUT; do for d in dports sports; do while iptables -D \$c -p tcp -m multiport --\$d $LP -j DROP 2>/dev/null; do :; done; done; done; echo unblocked; else nft delete table inet mxfs_mua 2>/dev/null; echo unblocked; fi"
fi
BLOCKED=0
restore() { [ "$BLOCKED" = 1 ] && on "$B" 15 "$UNBLK" > "$OUT/unblock.txt"; BLOCKED=0; }
# the knob written, as "<node> <param> <loaded value>", put back on exit
KNOB_UNDO=""
knob_undo() {
    [ -n "$KNOB_UNDO" ] || return 0
    set -- $KNOB_UNDO
    on "$1" 15 "echo $3 > $P/$2 && echo $2=\$(cat $P/$2)" | sed "s/^/$1 restored /" >> "$OUT/knob.txt"
    KNOB_UNDO=""
}
# a kernel-log follower an abort left running is stopped too (none is left on
# a lap that ran through: each is killed where its capture is read)
cleanup() {
    restore
    knob_undo
    on "$A" 10 "kill \$(cat /run/mua_$LABEL.ka.pid 2>/dev/null) 2>/dev/null; rm -f /run/mua_$LABEL.ka.pid" > /dev/null
    on "$B" 10 "for f in /run/mua_$LABEL.k.pid /run/mua_$LABEL.kr.pid; do kill \$(cat \$f 2>/dev/null) 2>/dev/null; rm -f \$f; done" > /dev/null
}
trap cleanup EXIT
abort() { echo "RESULT: ABORT label=$LABEL knob=$K -- $1 evidence=$OUT"; exit 2; }

# the LUN as B mounts it now; a pool rig names its allocation by node set, and
# the resolver's ABORT lines must reach the console the queue reads
export MXFS_NODE_LIST=${MXFS_NODE_LIST:-$A,$B}
mxfs_dev_resolve "$B"; LUN=$MXFS_DEV_RESOLVED
echo "DEVICE node=$B path=$LUN source=$MXFS_DEV_SOURCE wwid=$MXFS_DEV_WWID fsid=$MXFS_DEV_FSID" > "$OUT/device.txt"
# A knob that reads empty is three different faults: no module loaded (the
# prep failed: lapq_dsc2's every lap, whose prep refused in 3 s on
# TOOL_MISSING, ABORTed as 'a build without H-DSC1'), a node running another
# module than the tree's, or a tree whose module lacks the parameter.  The
# parameter list is read from the built .ko, never assumed.
KO_PARAMS=$(modinfo -p "$REPO/mxfs.ko" 2>/dev/null | cut -d: -f1)
need_param() { # <node> <param>
    local n=$1 p=$2 v
    v=$(on "$n" 15 "cat $P/$p")
    [ -n "$v" ] && return 0
    [ -n "$(on "$n" 15 "test -d /sys/module/mxfs && echo loaded")" ] || abort "mxfs is not loaded on $n (the prep did not leave the group mounted)"
    echo "$KO_PARAMS" | grep -qx "$p" || abort "the tree's mxfs.ko has no parameter $p"
    abort "$n's loaded mxfs has no parameter $p but the tree's mxfs.ko does: $n runs another build than the tree's"
}
for n in "$A" "$B"; do
    [ -n "$(on "$n" 15 "test -d /sys/module/mxfs && echo loaded")" ] || abort "mxfs is not loaded on $n (the prep did not leave the group mounted)"
done
case $MUA_KNOB in
deadline) need_param "$B" mount_root_deadline_ms ;;
connect) need_param "$B" tcp_connect_timeout_ms ;;
refuse) need_param "$B" memb_unreached_refuse ;;
retire) need_param "$A" clean_depart_retire_id ;;
rootfrom) need_param "$B" mount_root_deadline_from_admit; need_param "$B" mount_root_floor_ms ;;
esac
if [ "$MUA_KNOB" = retire ]; then
    RT0=$(on "$A" 15 "cat $P/clean_depart_retire_id")
    [ -n "$RT0" ] || abort "$A did not read clean_depart_retire_id back (empty)"
    KNOB_UNDO="$A clean_depart_retire_id $RT0"
    got=$(on "$A" 15 "echo $K > $P/clean_depart_retire_id && cat $P/clean_depart_retire_id")
    echo "$A clean_depart_retire_id=$got (loaded $RT0) $B tcp_connect_timeout_ms=$(on "$B" 15 "cat $P/tcp_connect_timeout_ms") mount_root_deadline_ms=$(on "$B" 15 "cat $P/mount_root_deadline_ms") block=$MUA_BLOCK" | tee "$OUT/knob.txt"
    [ "$got" = "$K" ] || abort "$A did not read clean_depart_retire_id back as $K ($got)"
elif [ "$MUA_KNOB" = rootfrom ]; then
    KV=1; [ "$K" = 1 ] && KV=2
    RF0=$(on "$B" 15 "cat $P/mount_root_deadline_from_admit")
    [ -n "$RF0" ] || abort "$B did not read mount_root_deadline_from_admit back (empty)"
    KNOB_UNDO="$B mount_root_deadline_from_admit $RF0"
    got=$(on "$B" 15 "echo $KV > $P/mount_root_deadline_from_admit && cat $P/mount_root_deadline_from_admit")
    echo "$B mount_root_deadline_from_admit=$got (loaded $RF0) mount_root_deadline_ms=$(on "$B" 15 "cat $P/mount_root_deadline_ms") mount_root_floor_ms=$(on "$B" 15 "cat $P/mount_root_floor_ms") tcp_connect_timeout_ms=$(on "$B" 15 "cat $P/tcp_connect_timeout_ms") block=$MUA_BLOCK" | tee "$OUT/knob.txt"
    [ "$got" = "$KV" ] || abort "$B did not read mount_root_deadline_from_admit back as $KV ($got)"
elif [ "$MUA_KNOB" = deadline ]; then
    KV=0; [ "$K" = 1 ] && KV=25000
    MRD0=$(on "$B" 15 "cat $P/mount_root_deadline_ms")
    [ -n "$MRD0" ] || abort "$B does not expose mount_root_deadline_ms"
    KNOB_UNDO="$B mount_root_deadline_ms $MRD0"
    got=$(on "$B" 15 "echo $KV > $P/mount_root_deadline_ms && cat $P/mount_root_deadline_ms")
    echo "$B mount_root_deadline_ms=$got (loaded $MRD0) memb_unreached_refuse=$(on "$B" 15 "cat $P/memb_unreached_refuse") block=$MUA_BLOCK" | tee "$OUT/knob.txt"
    [ "$got" = "$KV" ] || abort "$B did not read mount_root_deadline_ms back as $KV ($got)"
elif [ "$MUA_KNOB" = connect ]; then
    KV=0; [ "$K" = 1 ] && KV=2000
    CT0=$(on "$B" 15 "cat $P/tcp_connect_timeout_ms")
    [ -n "$CT0" ] || abort "$B does not expose tcp_connect_timeout_ms (a build without H-DSC1)"
    KNOB_UNDO="$B tcp_connect_timeout_ms $CT0"
    got=$(on "$B" 15 "echo $KV > $P/tcp_connect_timeout_ms && cat $P/tcp_connect_timeout_ms")
    echo "$B tcp_connect_timeout_ms=$got (loaded $CT0) mount_root_deadline_ms=$(on "$B" 15 "cat $P/mount_root_deadline_ms") memb_unreached_refuse=$(on "$B" 15 "cat $P/memb_unreached_refuse") block=$MUA_BLOCK" | tee "$OUT/knob.txt"
    [ "$got" = "$KV" ] || abort "$B did not read tcp_connect_timeout_ms back as $KV ($got)"
else
    KNOB_UNDO="$B memb_unreached_refuse $(on "$B" 15 "cat $P/memb_unreached_refuse")"
    got=$(on "$B" 15 "echo $K > $P/memb_unreached_refuse && cat $P/memb_unreached_refuse")
    echo "$B memb_unreached_refuse=$got block=$MUA_BLOCK" | tee "$OUT/knob.txt"
    [ "$got" = "$K" ] || abort "$B did not read memb_unreached_refuse back as $K ($got)"
fi

# A writes for the whole lap; every failed write is an ERR line
on "$A" 15 "mkdir -p /mnt/shared/mua_$LABEL && rm -f /run/mua_$LABEL.stop && nohup sh -c 'i=0; while [ ! -e /run/mua_$LABEL.stop ] && [ \$i -lt 400 ]; do i=\$((i+1)); if dd if=/dev/zero of=/mnt/shared/mua_$LABEL/f\$i bs=4k count=1 conv=fsync 2>/dev/null; then echo OK \$i; else echo ERR \$i; fi; sleep 1; done' > /run/mua_$LABEL.a 2>&1 < /dev/null & echo started" > "$OUT/a_start.txt"
grep -q started "$OUT/a_start.txt" || abort "A's write loop did not start"

# A's kernel log for the whole lap: what the incumbent did about B's attempt
# (a fence, a death recovery of B's incarnation) and about B's remount
on "$A" 15 "rm -f /run/mua_$LABEL.ka; nohup dmesg --follow-new < /dev/null > /run/mua_$LABEL.ka 2>/dev/null & echo \$! > /run/mua_$LABEL.ka.pid; echo $MARK-A-START > /dev/kmsg; echo cap" > "$OUT/cap_a_start.txt"
grep -q cap "$OUT/cap_a_start.txt" || abort "A's kernel-log capture did not start"
U=$(on "$B" 30 "echo $MARK-UMOUNT > /dev/kmsg; timeout 25 umount /mnt/shared; echo urc=\$?")
echo "$U" > "$OUT/umount.txt"
echo "$U" | grep -q 'urc=0' || abort "B's unmount failed ($U)"
on "$B" 15 "rm -f /run/mua_$LABEL.k; nohup dmesg --follow-new < /dev/null > /run/mua_$LABEL.k 2>/dev/null & echo \$! > /run/mua_$LABEL.k.pid; echo cap" > "$OUT/cap_start.txt"
grep -q cap "$OUT/cap_start.txt" || abort "B's kernel-log capture did not start"
b=$(on "$B" 15 "$BLK")
echo "$b" > "$OUT/block.txt"
[ "$b" = blocked ] || abort "$MUA_BLOCK could not be dropped on B ($b)"
BLOCKED=1

M=$(on "$B" 110 "echo $MARK-MOUNT > /dev/kmsg; t0=\$(date +%s%3N); timeout -k 30 70 mount -t mxfs $LUN /mnt/shared > /run/mua_$LABEL.err 2>&1; rc=\$?; echo mount_rc=\$rc mount_ms=\$(( \$(date +%s%3N) - t0 )); sed 's/^/stderr: /' /run/mua_$LABEL.err")
echo "$M" | tee "$OUT/mount.txt"
MRC=$(echo "$M" | grep -o 'mount_rc=[0-9]*' | cut -d= -f2); MMS=$(echo "$M" | grep -o 'mount_ms=[0-9]*' | cut -d= -f2)
# a mount that outlives its TERM at 70 s and its KILL at 100 s never answers
# the ssh: that is a hang, measured as one (lap muc2, 0.90.131: the mount
# ignored both and completed once multicast came back)
if [ -z "$MRC" ]; then
    echo "$B's mount still running at the 110 s ssh bound: a hang" | tee -a "$OUT/mount.txt"
    MRC=hung; MMS=110000
fi
sleep 3
on "$B" 30 "kill \$(cat /run/mua_$LABEL.k.pid) 2>/dev/null; cat /run/mua_$LABEL.k" > "$OUT/kmsg_$B.txt"
grep -q "$MARK-MOUNT" "$OUT/kmsg_$B.txt" || abort "B's kernel-log capture holds no mount marker"
KF="$OUT/kmsg_$B.txt"
REFUSE=$(grep -ac 'P-MEMB-UNREACHED-REFUSE' "$KF")
TMO=$(grep -ac 'P-MEMB-SETTLE-TIMEOUT' "$KF")
WD=$(grep -ac 'P-WITHDRAW' "$KF")
SD=$(grep -aci 'shutting down filesystem' "$KF")
ERRMSG=0; echo "$M" | grep -q 'cluster discovery never reached' && ERRMSG=1
ERRNO=0; echo "$M" | grep -qi 'no route to host' && ERRNO=1
SBMSG=0; echo "$M" | grep -qi "can't read superblock" && SBMSG=1
LKFAIL=$(grep -ac 'lock request failed after [0-9]* retries' "$KF")
# The root lookup can meet the silent master at the inode lock (P-ACQ-DEADLINE
# type=1 ino=128, P-LKRETRY-DEADLINE ino=128) or one step earlier at the AG 0
# lock an untrusted imap lookup of the root takes (P-IMAP-UNTRUSTED-AGLOCK-
# DEADLINE ino=128; its P-ACQ-DEADLINE line says type=3 ino=0).  lapq_rjd1's
# f laps took the second form and counted 0 here before it was included.
ROOTDL=$(grep -a 'P-ACQ-DEADLINE\|P-LKRETRY-DEADLINE\|P-IMAP-UNTRUSTED-AGLOCK-DEADLINE' "$KF" | grep -ac 'ino=128 ')
PARK=$(grep -ac 'P-LKRETRY-PARK' "$KF")
# H-JMB2's refusal lines: the engine's, the inode lock's, the lookup's
DEADLINE=$(grep -ac 'P-ACQ-DEADLINE\|P-LKRETRY-DEADLINE\|P-MOUNT-ROOT-DEADLINE\|P-IMAP-UNTRUSTED-AGLOCK-DEADLINE' "$KF")
# the first mount's root-lookup refusal: where its deadline counted from and
# when it fired after the mount's start ('-' when there was none)
ROOT_FROM=$(grep -a 'P-MOUNT-ROOT-DEADLINE' "$KF" | tail -1 | grep -ao ' from=[a-z-]*' | cut -d= -f2); ROOT_FROM=${ROOT_FROM:--}
ROOT_SINCE=$(grep -a 'P-MOUNT-ROOT-DEADLINE' "$KF" | tail -1 | grep -ao 'since_mount_ms=[0-9]*' | cut -d= -f2); ROOT_SINCE=${ROOT_SINCE:--}
# H-DSC1's: the bounded connect giving up, and the kernel naming a task
# blocked past its hung-task interval (the unwind's join, in lapq_jmb4's mpf laps)
CONNTMO=$(grep -ac 'P-TCP-CONNECT-TIMEOUT' "$KF")
HUNG=$(grep -ac 'blocked for more than [0-9]* seconds' "$KF")
# a mount that succeeded under the drop is unmounted before the restore
[ "$MRC" = 0 ] && on "$B" 30 "timeout 25 umount /mnt/shared; echo post_urc=\$?" >> "$OUT/mount.txt"

# the refusal's reason as the mount context carries it: the fix arm only, and
# after the capture, so the counts above see one refusal
FC=-
if [ "$K" = 1 ] && [ "$MRC" != 0 ] && [ "$MUA_KNOB" = refuse ]; then
    F=$(on "$B" 35 "timeout 30 python3 /src/mxfs/tests/fsopen_mount.py mxfs $LUN /mnt/shared; echo fsopen_rc=\$?")
    echo "$F" | tee "$OUT/fsopen.txt"
    FC=0; echo "$F" | grep -q '^fc: .*cluster discovery never reached' && FC=1
    echo "$F" | grep -q '^result: rc=0 ' && on "$B" 30 "timeout 25 umount /mnt/shared; echo post_urc=\$?" >> "$OUT/fsopen.txt"
fi

restore
cat "$OUT/unblock.txt"
# a hung mount is left to answer now that the peer is reachable: whether it
# ends mounted (late_mount=1) is recorded, and B is unmounted for the remount
LATE=-
if [ "$MRC" = hung ]; then
    L=$(on "$B" 75 "w=0; while ps -C mount > /dev/null && [ \$w -lt 60 ]; do sleep 1; w=\$((w+1)); done; ps -o pid,stat,etime,wchan:30,cmd -C mount; echo waited=\$w; grep -c ' mxfs ' /proc/mounts | sed 's/^/mounted=/'")
    echo "$L" | tee "$OUT/late.txt"
    LATE=$(echo "$L" | grep -o 'mounted=[0-9]*' | cut -d= -f2)
    [ "$LATE" = 1 ] && on "$B" 30 "timeout 25 umount /mnt/shared; echo late_urc=\$?" | tee -a "$OUT/late.txt"
fi
on "$B" 15 "rm -f /run/mua_$LABEL.kr; nohup dmesg --follow-new < /dev/null > /run/mua_$LABEL.kr 2>/dev/null & echo \$! > /run/mua_$LABEL.kr.pid; echo cap" > "$OUT/cap_remount_start.txt"
# the remount's start on A's clock: what A was still doing about B's refused
# incarnation (fence, replay, purge) when B asked again is read by line order
on "$A" 10 "echo $MARK-B-REMOUNT > /dev/kmsg" > /dev/null
R=$(on "$B" 45 "echo $MARK-REMOUNT > /dev/kmsg; t0=\$(date +%s%3N); timeout 40 mount -t mxfs $LUN /mnt/shared 2>&1 | tail -2; echo remount_rc=\${PIPESTATUS[0]} remount_ms=\$(( \$(date +%s%3N) - t0 )); mountpoint -q /mnt/shared && ls /mnt/shared > /dev/null && echo remounted=1")
echo "$R" | tee "$OUT/remount.txt"
RRC=$(echo "$R" | grep -o 'remount_rc=[0-9]*' | cut -d= -f2); RMS=$(echo "$R" | grep -o 'remount_ms=[0-9]*' | cut -d= -f2)
sleep 2
on "$B" 30 "kill \$(cat /run/mua_$LABEL.kr.pid) 2>/dev/null; cat /run/mua_$LABEL.kr" > "$OUT/kmsg_${B}_remount.txt"
RMDL=$(grep -ac 'P-ACQ-DEADLINE\|P-LKRETRY-DEADLINE\|P-MOUNT-ROOT-DEADLINE' "$OUT/kmsg_${B}_remount.txt")
on "$A" 30 "kill \$(cat /run/mua_$LABEL.ka.pid) 2>/dev/null; cat /run/mua_$LABEL.ka" > "$OUT/kmsg_$A.txt"
# D-REJOIN-AFTER-A-REFUSED-JOIN-REFUSED-OR-SLOW-WITH-LINKS-RESTORED's readings.
# On A, before and after B's remount marker: the death recovery of B's refused
# incarnation (fence certificate, recovery complete), a fence that cannot prove
# exclusion because B's remount carries the same boot key, a fence still pending.
# On B's remount: the admission barrier running out its bound on a slot it
# waits for, a frozen record it counted as a ghost, the root deadline.
KA="$OUT/kmsg_$A.txt"; KR="$OUT/kmsg_${B}_remount.txt"
RL=$(LC_ALL=C grep -an -- "$MARK-B-REMOUNT" "$KA" | head -1 | cut -d: -f1); RL=${RL:-0}
acount() { # <before|after> <pattern>: matches on A before or after B's remount marker
    if [ "$RL" = 0 ]; then echo "?"; return; fi
    if [ "$1" = before ]; then head -n "$RL" "$KA" | grep -ac -- "$2"
    else tail -n "+$RL" "$KA" | grep -ac -- "$2"; fi
}
A_CERT_B=$(acount before 'P236-FENCE-CERTIFIED'); A_CERT_A=$(acount after 'P236-FENCE-CERTIFIED')
A_P163_B=$(acount before 'P163-RECOVERY-COMPLETE'); A_P163_A=$(acount after 'P163-RECOVERY-COMPLETE')
A_PEND_B=$(acount before 'P238-FENCE-PENDING'); A_PEND_A=$(acount after 'P238-FENCE-PENDING')
A_KEYHELD=$(grep -ac 'KEY_HELD_BY_LIVE_MEMBER' "$KA")
A_CLEANDEP=$(grep -ac 'P163-CLEAN-DEPART' "$KA")
RM_BOUND=$(grep -ac 'P-BARRIER-CLOCK result=bound' "$KR")
RM_GHOST=$(grep -ac 'P-BARRIER-GHOST-EXTEND' "$KR")
RM_ROOTDL=$(grep -ac 'P-MOUNT-ROOT-DEADLINE' "$KR")
RM_UNCERT=$(grep -ac 'P236-CLAIM-UNCERTIFIED' "$KR")
B_SLOTREL=$(grep -ac 'P304-RETIRE-PENDING-RELEASED\|P-REFUSAL-SLOT-RELEASE .* released=1 ' "$KF")
# clean_depart_retire_id's readings.  a_ghost_rejoin: how many distinct ids A
# admitted again (P-JOIN-INSTALLED peer=<id> or 'lease: registered node <id>')
# after it had seen that id depart cleanly (P163-CLEAN-DEPART, -CONFIRM or
# -LINEAGE ... node=<id>; -PEND is not a departure yet), i.e. departed
# incarnations joined back; a_retired_1/0: A's P-CLEAN-DEPART-RETIRE witness by
# its retired= field (one per clean departure A saw, B's umount included);
# a_dead_reject: announces/connects A ignored as retired (a rate-limited
# warning: a lower bound).  rm_settle_refused: B's remount's root-lock acquires
# refused at the settle gate because A reported another view.
A_GHOST=$(awk '/P163-CLEAN-DEPART(-CONFIRM|-LINEAGE)? slot=/ { for (i = 1; i <= NF; i++) if ($i ~ /^node=[0-9]+$/) gone[substr($i, 6)] = 1 }
    /P-JOIN-INSTALLED / || /lease: registered node / {
        id = ""
        for (i = 1; i <= NF; i++) if ($i ~ /^peer=[0-9]+$/) id = substr($i, 6)
        if (id == "" && match($0, /registered node [0-9]+/)) id = substr($0, RSTART + 16, RLENGTH - 16)
        if (id != "" && (id in gone) && !(id in back)) { back[id] = 1; n++ }
    }
    END { print n + 0 }' "$KA")
A_RET1=$(grep -a 'P-CLEAN-DEPART-RETIRE ' "$KA" | grep -ac ' retired=1 ')
A_RET0=$(grep -a 'P-CLEAN-DEPART-RETIRE ' "$KA" | grep -ac ' retired=0 ')
A_DEADREJ=$(grep -ac 'P164-DEAD-REJECT' "$KA")
RM_SETTLE=$(grep -ac 'P-SETTLE-GATE-REFUSED' "$KR")
# a departer's GOODBYE ignored as dead, or its queued messages dropped as from
# a retired identity, on A: what retiring the id in the dead set (instead of a
# membership-only departed mark) did when the platter release was seen first
A_GBDEAD=$(grep -ac 'P-GOODBYE-DEAD-IGNORED' "$KA")
A_MSGDROP=$(grep -ac 'P164-DEAD-MSG-DROP' "$KA")

on "$A" 20 "touch /run/mua_$LABEL.stop; sleep 2; cat /run/mua_$LABEL.a" > "$OUT/a_loop.txt"
AW=$(grep -c '^OK ' "$OUT/a_loop.txt"); AE=$(grep -c '^ERR ' "$OUT/a_loop.txt")
echo "RESULT: MEASURED label=$LABEL knob=$K block=$MUA_BLOCK knob_name=$MUA_KNOB mount_rc=$MRC mount_ms=${MMS:-?} late_mount=$LATE refuse_line=$REFUSE err_msg=$ERRMSG err_errno=$ERRNO err_msg_fc=$FC superblock_msg=$SBMSG settle_timeout=$TMO lockfail=$LKFAIL park=$PARK deadline=$DEADLINE connect_tmo=$CONNTMO hung_task=$HUNG withdraw=$WD shutdown=$SD remount_rc=${RRC:-?} remount_ms=${RMS:-?} a_writes=$AW a_errors=$AE root_acq_deadline=$ROOTDL rm_deadline=$RMDL b_slot_released=$B_SLOTREL a_cert_before_remount=$A_CERT_B a_cert_after=$A_CERT_A a_recovered_before_remount=$A_P163_B a_recovered_after=$A_P163_A a_fence_pending_before=$A_PEND_B a_fence_pending_after=$A_PEND_A a_key_held_by_live=$A_KEYHELD a_clean_depart=$A_CLEANDEP rm_barrier_bound=$RM_BOUND rm_ghost_extend=$RM_GHOST rm_root_deadline=$RM_ROOTDL rm_claim_uncertified=$RM_UNCERT a_ghost_rejoin=$A_GHOST a_retired_1=$A_RET1 a_retired_0=$A_RET0 a_dead_reject=$A_DEADREJ rm_settle_refused=$RM_SETTLE a_goodbye_dead_ignored=$A_GBDEAD a_dead_msg_drop=$A_MSGDROP root_from=$ROOT_FROM root_since_mount_ms=$ROOT_SINCE evidence=$OUT"
