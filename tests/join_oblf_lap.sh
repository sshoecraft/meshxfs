#!/bin/bash
# tests/join_oblf_lap.sh — a single->multi join sighted while the lone survivor
# holds an OPEN obligation case's freeze and a background free is parked on it
# (D-JOIN-FREEZE-DURING-AN-OPEN-OBLIGATION-CASE-CAN-DEADLOCK-THE-ENGINE), on two
# nodes of the network lock manager.
#
# THE HAZARD.  When a node that is alone sights a peer, its join prepare
# (xfs/xfs_mxfs_join.c mxfs_dlm_join_prepare) freezes the mount with
# freeze_super, whose SB_FREEZE_FS level waits for every running transaction to
# end and blocks new ones.  A transaction that frees blocks in an AG of an OPEN
# obligation case parks on the case's freeze inside its commit and ends only at
# OBLIGATIONS_DONE, and the obligation engine's own transactions block on the
# superblock freeze: the parked free waits for the engine, the engine for the
# freeze, the freeze for the parked free, until the 120 s freeze budget fails
# the parked acquire (P-OBLF-AG-TIMEOUT) in a dirty defer chain and the node
# shuts down.  With join_oblf_gate=1 the prepare declines while the freeze is
# installed (P-JOIN-OBLF-BUSY) and the join goes ahead once the case is done.
#
# WHICH PARKED FREE CLOSES THE CYCLE.  freeze_super syncs the filesystem at
# SB_FREEZE_PAGEFAULT, and XFS's sync_fs drains inodegc and blockgc there
# (pal/linux/xfs_super.c xfs_fs_sync_fs: xfs_inodegc_stop, xfs_blockgc_stop),
# before SB_FREEZE_FS blocks internal transactions.  A free parked in inodegc
# therefore holds the freeze at the PAGEFAULT level, where the engine's
# transactions still start, and once the engine runs everything unwinds
# (predicted; FREE=inodegc measures it).  The free that closes the cycle is one
# sync_fs does not wait for and that holds only the internal write count: a
# close(2) of a file open for write trims the file's post-EOF blocks
# (xfs_file_release -> xfs_free_eofblocks) in the closing task's own
# transaction, so freeze_super passes the PAGEFAULT level and waits at
# SB_FREEZE_FS for that transaction while blocking the engine's.  A write(2), a
# punch or an unlink parked in its own transaction holds SB_FREEZE_WRITE, which
# freeze_super waits for while transactions can still start, so those unwind.
#
# THE SCHEDULE.  The group's two nodes mount; V holds the lower heartbeat slot,
# W the other.  W arms a hold before its next obligation run's freeze proof
# (dbg_obl_proof_hold_ms) and the arm's join_oblf_gate.  W makes the directory
# and an empty K (its inode in W's AG; for FREE=inodegc an empty E too); V
# writes 8 fragmented files there and K's data, and for FREE=close makes E
# itself, so that E's inode and blocks lie in V's own AG beside the 8 files'
# (the AG the case will freeze): for FREE=close, E under
# a 1 MiB extent size hint, by 64 KiB appends to 4 MiB, one 4 KiB write and an
# fsync (a cluster mount allocates at write() time with no speculative
# preallocation, so only the hint, which rounds the last allocation up to
# 5 MiB, leaves real blocks past EOF); W reads every file (published) and must
# see blocks past E's EOF.  V removes the 8 inside an EFD hold and is destroyed in
# it, so its slice carries open EFIs: W, now alone, replays it, owns the OPEN
# case, installs its freeze and holds.  V is started again (ssh back).  Only
# then does W free blocks of the case's AGs:
#   FREE=close    (default) W opens E for write and closes it, in the
#                 background: the close's trim of E's post-EOF blocks parks on
#                 the freeze (P-OBLF-AG-WAIT) in the closing task
#   FREE=inodegc  W unlinks K: the unlink touches only W's AG and returns, and
#                 the inactivation that frees K's blocks parks in inodegc
# The park's 120 s budget starts there; the order keeps V's boot outside it.
# V's new incarnation then mounts (the fleet prep, as a joiner), W sights it
# and runs its join prepare, and the lap releases W's hold once W's log shows
# the prepare's decision (P-JOIN-FREEZE or P-JOIN-OBLF-BUSY).
#   ARM=ctl  join_oblf_gate=0: W freezes the mount under the parked free
#            (P-JOIN-FREEZE, no P-JOIN-OBLF-BUSY); after the release the case
#            does not complete before the parked acquire fails at its budget
#            (P-OBLF-AG-TIMEOUT) and W shuts its filesystem down.
#   ARM=fix  join_oblf_gate=1 (the default): W declines the prepare while the
#            freeze is installed (P-JOIN-OBLF-BUSY); after the release the case
#            completes (P-OBL-COMPLETE), the parked free goes on with no
#            P-OBLF-AG-TIMEOUT, the join is installed after the completion
#            (P-JOIN-INSTALLED) and the joiner mounts; no shutdown; after both
#            unmount, a clean cold chk_mxfs -n.
# EXPOSED only when W was alone with the OPEN case held, K's free parked on the
# freeze before the joiner's launch, and W's prepare ran (either line) while it
# was parked; otherwise ABORT.
#
# Derived time budget: prep (run.sh's own prep_cluster budget, ~30 s measured
# for a pair) + V's build and the reads ~10 s + the EFD hold <=30 s + V's death
# detection and W's election <=110 s + the fence, replay and the OPEN case
# ~25 s + V's boot and ssh <=120 s + the unlink and the park <=20 s + the
# joiner's prep to W's prepare <=60 s + the control's park budget (120 s, from
# the park) + the completion and the join ~30 s + the joiner's mount <=120 s +
# two unmounts <=90 s + the cold check (170 s) + captures ~30 s => ~1000 s worst
# case; caller bound 1100 s.
# A timeout IS a failure.
#
# Usage: ARM=ctl|fix [FREE=close|inodegc] [PREP=1] tests/join_oblf_lap.sh <label> [group=g2b]
# Exit 0 = the arm's expectation met, 1 = not met, 2 = ABORT.
set -u
LABEL=${1:?label}; GROUP=${2:-g2b}
ARM=${ARM:-}
case "$ARM" in ctl|fix) ;; *) echo "ABORT: ARM must be ctl or fix (got '$ARM')"; exit 2 ;; esac
FREE=${FREE:-close}
case "$FREE" in close|inodegc) ;; *) echo "ABORT: FREE must be close or inodegc (got '$FREE')"; exit 2 ;; esac
PREP=${PREP:-1}
cd "$(dirname "$0")/.." || exit 2
SSH=tools/mxfs_sshpass.sh
VIRSH="timeout 60 sudo virsh -c qemu:///system"
MNT=${MXFS_MNT:-/mnt/shared}
P=/sys/module/mxfs/parameters
read -r N1 N2 rest <<< "$(tools/mxfs_lab.sh group "$GROUP")"
[ -n "${N1:-}" ] && [ -n "${N2:-}" ] || { echo "ABORT: group $GROUP has no two nodes"; exit 2; }
# a pool rig's LUN is found by the node set it is bound to (tests/lib/rig.sh
# mxfs_pool_field): the group's whole membership, as its prep binds it
export MXFS_NODE_LIST="$(tools/mxfs_lab.sh group "$GROUP" | tr -s ' ' ',')"
. "$(dirname "$0")/lib/runlock.sh"
vmhold_take "join_oblf $LABEL" "$N1" "$N2" || { echo "ABORT: could not hold the VMs $N1 $N2"; exit 2; }
( setsid tools/vm_pool.sh release --after $$ "$N1" "$N2" </dev/null >/dev/null 2>&1 & )
OUT=/mxfs/evidence/$(date -u +%Y%m%dT%H%M%SZ)_joinoblf_$LABEL
mkdir -p "$OUT"
t0=$(date +%s); el() { echo $(( $(date +%s) - t0 )); }
SV=$(modinfo -F srcversion mxfs.ko 2>/dev/null)
KO_MD5=$(md5sum mxfs.ko | cut -c1-32)
GATE=$([ "$ARM" = ctl ] && echo 0 || echo 1)
echo "=== join_oblf label=$LABEL arm=$ARM free=$FREE join_oblf_gate=$GATE group=$GROUP nodes=$N1,$N2 sv=$SV out=$OUT $(date -u +%FT%TZ) ==="
if [ "$PREP" = 1 ]; then
    # No outer timeout: run.sh grades prep_cluster against its own budget.
    MXFS_FORCE_PREP=1 ./run.sh 2/net/mesh/direct --group "$GROUP" prep_cluster > "$OUT/prep.log" 2>&1; prc=$?
    echo "  MEASURED prep: rc=$prc $(grep -a 'prep_cluster OK' "$OUT/prep.log" | tail -1 | cut -c1-160)"
    [ "$prc" = 0 ] && grep -aq 'prep_cluster OK' "$OUT/prep.log" || { echo "RESULT: ABORT label=$LABEL arm=$ARM stage=prep rc=$prc evidence=$OUT"; exit 2; }
fi
. "$(dirname "$0")/lib/rig.sh"
fails=0
MARK="JOF-$LABEL-$$"
KF=/root/joinoblf.$LABEL.kmsg

# every node: this tree's build, the switches this lap needs, mounted, its slot
declare -A SLOT
for n in $N1 $N2; do
    value_now_into info "$n" 20 "$OUT/info_$n.txt" '^INFO ' "the build, switches and slot on $n" \
        "echo INFO sv=\$(cat /sys/module/mxfs/srcversion) m=\$(grep -c ' $MNT mxfs ' /proc/mounts) hold=\$(test -w $P/dbg_efd_hold_ms && echo 1 || echo 0) phold=\$(test -w $P/dbg_obl_proof_hold_ms && test -w $P/dbg_obl_proof_release && echo 1 || echo 0) gate=\$(test -w $P/join_oblf_gate && echo 1 || echo 0) comp=\$(cat $P/obl_complete_enable 2>/dev/null) slot=\$(dmesg | grep -ao 'claimed heartbeat slot [0-9]*' | tail -1 | awk '{print \$NF}')"
    echo "  $info ($n)"
    [[ "$info" == *"sv=$SV "* ]] || { echo "RESULT: ABORT label=$LABEL arm=$ARM stage=build ($n srcversion is not the tree's $SV) evidence=$OUT"; exit 2; }
    [[ "$info" == *" m=1 hold=1 phold=1 gate=1 comp=1 "* ]] || { echo "RESULT: ABORT label=$LABEL arm=$ARM stage=switches ($n: not mounted, or a switch is missing or off) evidence=$OUT"; exit 2; }
    s=$(echo "$info" | grep -ao 'slot=[0-9]*' | cut -d= -f2)
    [ -n "$s" ] || { echo "RESULT: ABORT label=$LABEL arm=$ARM stage=slot ($n logged no slot claim) evidence=$OUT"; exit 2; }
    SLOT[$n]=$s
done
read -r V W <<< "$(for n in $N1 $N2; do echo "${SLOT[$n]} $n"; done | sort -n | awk '{printf "%s ", $2}')"
VS=${SLOT[$V]}
echo "  INFO roles by slot: V=$V (slot $VS, destroyed, then the joiner) W=$W (slot ${SLOT[$W]}, alone with V's case)"
mxfs_dev_resolve "$W"; MXFS_DEV=$MXFS_DEV_RESOLVED

for n in $V $W; do rs 15 "$n" "for p in /root/joinoblf.*.kmsg.pid; do [ -f \"\$p\" ] && kill \$(cat \"\$p\") 2>/dev/null; done; rm -f /root/joinoblf.*.kmsg /root/joinoblf.*.kmsg.pid" > /dev/null 2>&1; done
for n in $V $W; do kmsg_follow_start "$n" "$MARK" "$KF"; done
win() { window_into "$1" "$2" 25 "$MARK" "$KF"; }
# waitf <var> <node> <bound-s> <pattern>: wait over the followed log
waitf() {
    local wv=$1 wh=$2 wb=$3 wp=$4 wi=0 wc wfile
    while [ "$wi" -lt "$wb" ]; do
        wc=$(rs 20 "$wh" "sed -n \"/$MARK/,\\\$p\" $KF | grep -ac -- '$wp'" | tr -dc '0-9')
        if [ "${wc:-0}" -ge 1 ] 2>/dev/null; then printf -v "$wv" '%s' "$wi"; return 0; fi
        sleep 2; wi=$((wi + 2))
    done
    WIN_SEQ=$((WIN_SEQ + 1)); wfile=$OUT/wait_${wv}_${WIN_SEQ}_$wh.txt
    win "$wfile" "$wh"
    if grep -qa -- "$wp" "$wfile"; then printf -v "$wv" '%s' "$wb"; else printf -v "$wv" '%s' timeout; fi
}
# kts <file> <pattern>: the kernel time (seconds) of the first line matching
kts() { grep -a -m1 -- "$2" "$1" | sed -n 's/^\[ *\([0-9][0-9]*\.[0-9]*\)\].*/\1/p'; }
restore() {
    # W's hold released and its gate back to the default; the followers are
    # duplicates of what the windows copied here: stopped and deleted
    rs 15 "$W" "echo 0 > $P/dbg_obl_proof_hold_ms; echo 1 > $P/dbg_obl_proof_release; echo 1 > $P/join_oblf_gate" > /dev/null 2>&1
    for n in $V $W; do rs 15 "$n" "kill \$(cat $KF.pid 2>/dev/null) 2>/dev/null; rm -f $KF $KF.pid" > /dev/null 2>&1; done
}
trap restore EXIT

# ── 0. W's next obligation run holds before its freeze proof until this lap
# releases it; the hold's own bound covers V's death and replay (<=135 s), V's
# boot (<=120 s), the park and the joiner's prep to W's prepare (<=80 s): 400 s
PHOLD_MS=400000
value_now_into armw "$W" 15 "$OUT/arm_W.txt" '^ARMED ' "the hold and the gate on $W" \
    "echo 0 > $P/dbg_obl_proof_release && echo $PHOLD_MS > $P/dbg_obl_proof_hold_ms && echo $GATE > $P/join_oblf_gate && echo ARMED phold=\$(cat $P/dbg_obl_proof_hold_ms) gate=\$(cat $P/join_oblf_gate)"
echo "  W $armw"
ck "W's proof hold is armed" "$(echo "$armw" | grep -ao 'phold=[0-9]*')" "phold=$PHOLD_MS"
ck "W's join gate is the arm's ($ARM)" "$(echo "$armw" | grep -ao 'gate=[0-9]*')" "gate=$GATE"

# ── 1. W makes the directory and K (their inodes in W's AG, so W's unlink of K
#       later touches no case AG); V writes the 8 fragmented files and K's data
#       (blocks in V's AGs: each node allocates in AGs of its own), published to W
DIR=$MNT/.joinoblf_$LABEL; K=$DIR/keep; E=$DIR/eof
# E is V's own file for FREE=close: a node's inodes, and the data written near
# them, go to its own AGs, and the case freezes only the AGs of V's open EFIs
# (lapq_jof2 jofic1: ag_mask=0x100, the AG of V's frag files, while K, made by
# W, got its data elsewhere and its free never parked).  Its close on W logs
# the inode but no AG header; only the trim's frees need the case's AG.
value_now_into wk "$W" 30 "$OUT/wmake.txt" '^WMADE ' "the directory and K on $W" \
    "mkdir -p $DIR && touch $K && { [ $FREE = close ] || touch $E; } && sync && echo WMADE dir_ino=\$(stat -c %i $DIR) keep_ino=\$(stat -c %i $K)"
echo "  W $wk"
# E is written by 64 KiB appends (each extending write past 64 KiB reserves
# speculative blocks past EOF) and fsynced: writeback converts the whole
# delalloc extent, the post-EOF part included, into real blocks.  E is never
# closed on V: a forked child keeps it open for write until V is destroyed,
# because the first close of a file open for write trims those blocks.
measure "$V" 120 "$OUT/build.txt" '^ok ino=[0-9]+ keep=[0-9]+ eof=[0-9]+$' "the victim's files and K's and E's data on $V" "python3 - <<'EOF'
import os, time
d='$DIR'
for f in range(8):
    fd=os.open(os.path.join(d,'frag%d'%f), os.O_CREAT|os.O_WRONLY|os.O_TRUNC, 0o644)
    for i in range(4096):
        os.pwrite(fd, b'\\xa5'*4096, i*8192)
    os.fsync(fd); os.close(fd)
fd=os.open('$K', os.O_WRONLY)
for i in range(256):
    os.pwrite(fd, b'\\x5a'*4096, i*8192)
os.fsync(fd); os.close(fd)
efd=os.open('$E', os.O_WRONLY | (os.O_CREAT | os.O_EXCL if '$FREE' == 'close' else 0), 0o644)
if '$FREE' == 'close':
    # a cluster mount allocates at write() time with no speculative
    # preallocation (pal/linux/xfs_iomap.c xfs_buffered_write_iomap_begin
    # takes the direct path), so plain appends leave nothing past EOF; an
    # extent size hint rounds each allocation up to the hint, so a write
    # that ends 4 KiB past a 1 MiB boundary leaves real (unwritten) blocks
    # past EOF up to the next one
    import fcntl, struct
    fsx = bytearray(fcntl.ioctl(efd, 0x801c581f, bytes(28)))   # FS_IOC_FSGETXATTR
    xflags = struct.unpack_from('=I', fsx, 0)[0]
    struct.pack_into('=II', fsx, 0, xflags | 0x800, 1 << 20)   # FS_XFLAG_EXTSIZE, 1 MiB
    fcntl.ioctl(efd, 0x401c5820, bytes(fsx))                   # FS_IOC_FSSETXATTR
for i in range(64):
    os.write(efd, b'\\x3c'*65536)
if '$FREE' == 'close':
    os.write(efd, b'\\x3c'*4096)
os.fsync(efd)
if os.fork() == 0:
    os.setsid()
    nul=os.open('/dev/null', os.O_RDWR)
    for s in (0, 1, 2):
        os.dup2(nul, s)
    time.sleep(3600)
    os._exit(0)
os.close(efd)
dfd=os.open(d, os.O_RDONLY); os.fsync(dfd); os.close(dfd)
print('ok ino=%d keep=%d eof=%d'%(os.stat(d).st_ino, os.stat('$K').st_ino, os.stat('$E').st_ino))
EOF"
value_now_into rd "$W" 60 "$OUT/pub_W.txt" '^READ [0-9]+ esize=[0-9]+ eblocks=[0-9]+$' "the read of V's files on $W" \
    "echo READ \$(for f in $DIR/frag* $K $E; do head -c 4096 \$f | wc -c; done | grep -c 4096) esize=\$(stat -c %s $E) eblocks=\$(stat -c %b $E)"
echo "  W $rd"
ck "W read all 10 of V's files (published before the removals)" "$(echo "$rd" | cut -d' ' -f1-2)" "READ 10"
esize=$(echo "$rd" | grep -ao 'esize=[0-9]*' | cut -d= -f2); eblocks=$(echo "$rd" | grep -ao 'eblocks=[0-9]*' | cut -d= -f2)
if [ "$FREE" = close ]; then
    ck "E holds blocks past its EOF on W (512-byte blocks > size/512)" "$([ "${eblocks:-0}" -gt $(( ${esize:-0} / 512 )) ] && echo yes || echo no)" "yes"
fi
[ $fails = 0 ] || { echo "RESULT: ABORT label=$LABEL arm=$ARM stage=publish evidence=$OUT"; exit 2; }

# ── 2. V's open EFIs: the 8 files removed inside an EFD hold, V destroyed in it
value_now_into vh "$V" 15 "$OUT/vhold.txt" '^HOLD [0-9]+$' "the EFD hold on $V" "echo 60000 > $P/dbg_efd_hold_ms && echo HOLD \$(cat $P/dbg_efd_hold_ms)"
rs 15 "$V" "setsid nohup sh -c 'for f in $DIR/frag*; do rm -f \$f & done; wait' >/dev/null 2>&1 < /dev/null & echo started" | grep -q started || { echo "RESULT: ABORT label=$LABEL arm=$ARM stage=unlink evidence=$OUT"; exit 2; }
waitf t "$V" 30 "P-EFD-HOLD start"
[ "$t" != timeout ] || { echo "RESULT: ABORT label=$LABEL arm=$ARM stage=hold (no P-EFD-HOLD on $V) evidence=$OUT"; exit 2; }
win "$OUT/kmsg_V_prekill.txt" "$V"
$VIRSH destroy "$V" > /dev/null 2>&1; echo "  INFO virsh destroy $V rc=$? at +$(el)s (inside its EFD hold)"

# ── 3. W, alone, replays V's slice, owns the OPEN case, installs its freeze, holds
waitf t "$W" 110 "elected (slot"
[ "$t" != timeout ] || { win "$OUT/kmsg_W_noelect.txt" "$W"; echo "RESULT: ABORT label=$LABEL arm=$ARM stage=election ($W was not elected for V) evidence=$OUT"; exit 2; }
waitf t "$W" 90 "P226-FR-INTENTS-RECOVERABLE slot $VS"
[ "$t" != timeout ] || { win "$OUT/kmsg_W_norecov.txt" "$W"; echo "RESULT: ABORT label=$LABEL arm=$ARM stage=open-case (no OPEN case for slot $VS on $W) evidence=$OUT"; exit 2; }
waitf t "$W" 60 "P-OBL-DBG-PROOF-HOLD slot=$VS "
[ "$t" != timeout ] || { win "$OUT/kmsg_W_nohold.txt" "$W"; echo "RESULT: ABORT label=$LABEL arm=$ARM stage=proof-hold (W's run never held for slot $VS) evidence=$OUT"; exit 2; }
waitf t "$W" 30 "P-OBLF-INSTALL slot=$VS"
[ "$t" != timeout ] || { win "$OUT/kmsg_W_nofreeze.txt" "$W"; echo "RESULT: ABORT label=$LABEL arm=$ARM stage=freeze (W never installed the case's freeze) evidence=$OUT"; exit 2; }
win "$OUT/kmsg_W_held.txt" "$W"
mask=$(grep -a "P-OBL-OPEN slot=$VS " "$OUT/kmsg_W_held.txt" | head -1 | grep -ao 'ag_mask=0x[0-9a-f]*' | cut -d= -f2)
echo "  MEASURED W owns V's OPEN case (slot $VS ag_mask=${mask:-?}), its freeze installed, its run held (+$(el)s)"

# ── 4. V boots back; then W unlinks K, whose free parks on the freeze
$VIRSH start "$V" > /dev/null 2>&1; echo "  INFO virsh start $V rc=$? (+$(el)s)"
i=0; while [ $i -lt 120 ]; do rs 8 "$V" "echo up" 2>/dev/null | grep -q up && break; sleep 5; i=$((i+5)); done
[ $i -lt 120 ] || { echo "RESULT: ABORT label=$LABEL arm=$ARM stage=boot ($V did not come back within 120 s) evidence=$OUT"; exit 2; }
echo "  INFO $V ssh back after ${i}s"
rs 15 "$V" "for p in /root/joinoblf.*.kmsg.pid; do [ -f \"\$p\" ] && kill \$(cat \"\$p\") 2>/dev/null; done; rm -f /root/joinoblf.*.kmsg /root/joinoblf.*.kmsg.pid /tmp/joinoblf_prep_$LABEL.*" > /dev/null 2>&1
if [ "$FREE" = close ]; then
    # the close blocks while its trim is parked: detached, its end recorded
    rs 15 "$W" "rm -f /tmp/joinoblf_close_$LABEL.rc; setsid nohup sh -c 'python3 -c \"import os,sys; os.close(os.open(sys.argv[1], os.O_WRONLY))\" $E; echo close_rc=\$? > /tmp/joinoblf_close_$LABEL.rc' > /dev/null 2>&1 < /dev/null & echo started" | grep -q started || { echo "RESULT: ABORT label=$LABEL arm=$ARM stage=close (W's open and close of E did not start) evidence=$OUT"; exit 2; }
    echo "  W opened E for write and is closing it (+$(el)s)"
    what="E's post-EOF trim at close"
else
    value_now_into ul "$W" 20 "$OUT/unlink_W.txt" '^UNLINK ' "W's unlink of K" "rm -f $K; echo UNLINK rc=\$? present=\$(test -e $K && echo 1 || echo 0)"
    echo "  W $ul (+$(el)s)"
    what="K's free in inodegc"
fi
waitf park "$W" 20 "P-OBLF-AG-WAIT "
[ "$park" != timeout ] || { win "$OUT/kmsg_W_nopark.txt" "$W"; echo "RESULT: ABORT label=$LABEL arm=$ARM free=$FREE stage=park ($what never parked on the freeze: its blocks outside ag_mask=${mask:-?}, or the free did not run) evidence=$OUT"; exit 2; }
win "$OUT/kmsg_W_park.txt" "$W"
echo "  INFO $what parked: $(grep -a 'P-OBLF-AG-WAIT ' "$OUT/kmsg_W_park.txt" | head -1 | sed 's/.*P-OBLF/P-OBLF/' | cut -c1-140)"

# ── 5. V's new incarnation mounts; W sights it and runs its join prepare
# The prep kills every 'dmesg --follow' on the node after it loads the module
# (tests/setup/prep_node.sh), so the mark goes into V's ring first and V's
# follower starts once the prep is past that kill.
rs 15 "$V" "echo $MARK > /dev/kmsg" > /dev/null 2>&1
value_now_into jl "$V" 30 "$OUT/join_launch.txt" '^JOIN_LAUNCHED$' "the joiner's prep launch on $V" \
    "mountpoint -q /src || { mkdir -p /src; mount -t nfs 192.168.120.1:/src /src -o rw,vers=4.1,hard,timeo=600,retrans=2,tcp; }; setsid nohup sh -c 't=\$(date +%s%N); MXFS_DEV=$MXFS_DEV MXFS_KO_MD5=$KO_MD5 timeout 240 bash /src/mxfs/tests/setup/prep_node.sh tcp > /tmp/joinoblf_prep_$LABEL.log 2>&1; rc=\$?; echo prep_rc=\$rc prep_ms=\$(( (\$(date +%s%N)-t)/1000000 )) mounted=\$(grep -c \" $MNT mxfs \" /proc/mounts) > /tmp/joinoblf_prep_$LABEL.rc' > /dev/null 2>&1 < /dev/null & echo JOIN_LAUNCHED"
echo "  INFO the joiner's prep launched on $V (+$(el)s)"
i=0; while [ $i -lt 60 ]; do rs 10 "$V" "grep -ac '^ADMIT_OK' /tmp/joinoblf_prep_$LABEL.log" 2>/dev/null | grep -q '^[1-9]' && break; sleep 2; i=$((i+2)); done
[ $i -lt 60 ] || { rs 15 "$V" "cat /tmp/joinoblf_prep_$LABEL.log" > "$OUT/join_prep_noadmit.txt" 2>&1; echo "RESULT: ABORT label=$LABEL arm=$ARM stage=join-prep (the joiner's prep printed no ADMIT_OK within 60 s) evidence=$OUT"; exit 2; }
kmsg_follow_start "$V" "$MARK" "$KF"
waitf t "$W" 60 "P-JOIN-FREEZE \|P-JOIN-OBLF-BUSY "
win "$OUT/kmsg_W_prepare.txt" "$W"
count_file_into nfreeze "$OUT/kmsg_W_prepare.txt" 'P-JOIN-FREEZE -- peer sighted'
count_file_into nbusy "$OUT/kmsg_W_prepare.txt" 'P-JOIN-OBLF-BUSY '
count_file_into ntmo_pre "$OUT/kmsg_W_prepare.txt" 'P-OBLF-AG-TIMEOUT '
echo "  MEASURED W's join prepare: P-JOIN-FREEZE=$nfreeze P-JOIN-OBLF-BUSY=$nbusy (P-OBLF-AG-TIMEOUT so far: $ntmo_pre) (+$(el)s)"
[ "$t" != timeout ] || { echo "RESULT: ABORT label=$LABEL arm=$ARM stage=prepare (W logged no join prepare within 60 s of the joiner's ADMIT_OK: never sighted while alone) evidence=$OUT"; exit 2; }
[ "$ntmo_pre" = 0 ] || { echo "RESULT: ABORT label=$LABEL arm=$ARM stage=budget (the parked free reached its budget before W's prepare) evidence=$OUT"; exit 2; }

# ── 6. W's hold released: the engine runs, or cannot
value_now_into rel "$W" 15 "$OUT/release_W.txt" '^RELEASED ' "the release of W's hold" "echo 1 > $P/dbg_obl_proof_release && echo RELEASED \$(cat $P/dbg_obl_proof_release)"
REL_T=$(el)
if [ "$ARM" = ctl ]; then
    # the parked acquire's budget is 120 s from the park; the park is at most
    # ~100 s old here, so 150 s covers the rest of it
    waitf t "$W" 150 "P-OBLF-AG-TIMEOUT "
else
    waitf t "$W" 60 "P-OBL-COMPLETE slot=$VS "
fi
JR=""
i=0; while [ $i -lt 150 ]; do
    JR=$(rs 10 "$V" "cat /tmp/joinoblf_prep_$LABEL.rc 2>/dev/null" | grep -a '^prep_rc=')
    [ -n "$JR" ] && break; sleep 3; i=$((i+3))
done
win "$OUT/kmsg_W_final.txt" "$W"
win "$OUT/kmsg_V_join.txt" "$V"
rs 20 "$V" "tail -5 /tmp/joinoblf_prep_$LABEL.log" > "$OUT/join_prep_tail.txt" 2>/dev/null
[ "$FREE" = close ] && echo "  INFO W's close of E: $(rs 10 "$W" "cat /tmp/joinoblf_close_$LABEL.rc 2>/dev/null || echo still-blocked" | tr -d '\r' | head -1)"
F=$OUT/kmsg_W_final.txt
grep -a "P-OBL-DBG-PROOF-HOLD\|P-OBLF-AG-WAIT\|P-OBLF-AG-TIMEOUT\|P-JOIN-\|P-OBL-COMPLETE\|obligation completion did not finish\|Shutting down" "$F" | sed 's/^\(\[ *[0-9.]*\]\).*\(MXFS\|mxfs\|XFS ([^)]*)\): /    W: \1 /' | cut -c1-220 | head -30
count_file_into busy "$F" 'P-JOIN-OBLF-BUSY '
count_file_into frz "$F" 'P-JOIN-FREEZE -- peer sighted'
count_file_into tmo "$F" 'P-OBLF-AG-TIMEOUT '
count_file_into done "$F" "P-OBL-COMPLETE slot=$VS "
count_file_into inst "$F" 'P-JOIN-INSTALLED '
count_file_into shut "$F" 'Shutting down filesystem'
t_park=$(kts "$F" 'P-OBLF-AG-WAIT ')
t_done=$(kts "$F" "P-OBL-COMPLETE slot=$VS ")
t_inst=$(kts "$F" 'P-JOIN-INSTALLED ')
t_tmo=$(kts "$F" 'P-OBLF-AG-TIMEOUT ')
order=$( [ -n "$t_done" ] && [ -n "$t_inst" ] && awk -v c="$t_done" -v i="$t_inst" 'BEGIN { print (c <= i) ? "complete<=installed" : "installed<complete" }')
echo "  MEASURED W: park=${t_park:-?} complete=${t_done:-?} installed=${t_inst:-?} timeout=${t_tmo:-?} (W's clock, s); P-JOIN-OBLF-BUSY=$busy P-JOIN-FREEZE=$frz P-OBLF-AG-TIMEOUT=$tmo P-OBL-COMPLETE=$done P-JOIN-INSTALLED=$inst shutdown=$shut; joiner ${JR:-no result within 150 s}; release at lap +${REL_T}s"
if [ "$ARM" = ctl ]; then
    ckge "(control) W froze the mount for the join (P-JOIN-FREEZE)" "$frz" 1
    ck "(control) the gate stayed off (ZERO P-JOIN-OBLF-BUSY)" "$busy" "0"
    ckge "(control) the parked acquire failed at its budget (P-OBLF-AG-TIMEOUT)" "$tmo" 1
    ck "(control) the case did not complete before the budget" "$([ -z "$t_done" ] || awk -v c="$t_done" -v t="${t_tmo:-0}" 'BEGIN { exit !(c > t) }' && echo yes || echo no)" "yes"
    ckge "(control) W shut its filesystem down" "$shut" 1
else
    ckge "W declined the prepare while the freeze was installed (P-JOIN-OBLF-BUSY)" "$busy" 1
    ckge "the case completed (P-OBL-COMPLETE slot=$VS)" "$done" 1
    ck "no parked acquire reached its budget (ZERO P-OBLF-AG-TIMEOUT)" "$tmo" "0"
    ckge "the join was installed (P-JOIN-INSTALLED)" "$inst" 1
    ck "the join was installed after the case completed" "${order:-?}" "complete<=installed"
    ck "the joiner mounted" "$(echo "$JR" | grep -ao 'prep_rc=[0-9]* ')$(echo "$JR" | grep -ao 'mounted=[0-9]*')" "prep_rc=0 mounted=1"
    ck "no shutdown on W" "$shut" "0"
fi

# ── 7. the platter, cold
for n in $V $W; do
    measure "$n" 60 "$OUT/umount_$n.txt" '^umount_rc=' "the unmount of $n" "grep -q ' $MNT mxfs ' /proc/mounts || { echo umount_rc=none mounted=0; exit 0; }; timeout 45 umount $MNT; echo umount_rc=\$? mounted=\$(grep -c ' $MNT mxfs ' /proc/mounts)"
    ck "$n unmounted for the cold check" "$(grep -ao 'mounted=[0-9]*' "$OUT/umount_$n.txt" | cut -d= -f2)" "0"
done
measure "$W" 200 "$OUT/chk_cold.txt" '^chk_rc=' "the cold chk_mxfs -n on $W" "timeout 170 /src/mxfs/tools/chk_mxfs -n $MXFS_DEV > /tmp/chk_cold_$LABEL.txt 2>&1; echo chk_rc=\$?; grep -a 'AGFL aliasing\|ERROR' /tmp/chk_cold_$LABEL.txt | head -24; tail -3 /tmp/chk_cold_$LABEL.txt"
sed 's/^/    /' "$OUT/chk_cold.txt" | head -30
chkrc=$(grep -ao '^chk_rc=[0-9]*' "$OUT/chk_cold.txt" | cut -d= -f2)
count_file_into bug "$F" '\bBUG: \|Oops\|WARNING: '
ck "W: no BUG/Oops/WARNING" "$bug" "0"
if [ "$ARM" = ctl ]; then
    echo "  INFO (control) cold check recorded, not graded: chk_rc=$chkrc (W's shutdown leaves its slice and V's case unfinished)"
else
    ck "chk_mxfs -n is clean (rc=0)" "$chkrc" "0"
fi
echo "=== join_oblf $LABEL arm=$ARM free=$FREE: fails=$fails wall=$(el)s out=$OUT -- the LUN must be re-prepared before any other test ==="
echo "RESULT: $([ "$fails" = 0 ] && echo PASS || echo FAIL) label=$LABEL arm=$ARM free=$FREE expect=$([ "$ARM" = ctl ] && echo deadlock || echo deferred-join) gate=$GATE busy=$busy freeze=$frz timeout=$tmo complete=$done installed=$inst shutdown=$shut chk_rc=$chkrc fails=$fails wall=$(el)s evidence=$OUT"
[ "$fails" = 0 ]
