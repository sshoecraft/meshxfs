#!/bin/bash
# tests/obl_defer_lap.sh — an OPEN obligation case deferred behind its dead
# custodian's slice, and a survivor operation parked on the case's freeze
# across the deferral (D-OBL-DEFER-POLLS-30S-WITH-THE-FREEZE-KEPT-AFTER-ITS-
# DEPENDENCY-LANDS), on three nodes of the network lock manager.
#
# THE HAZARD.  When the foreign-replay worker meets an OPEN case whose takeover
# dependency is another dead slot below IMAGES_REPLAYED, it defers the case
# with its AGs frozen (P-OBL-DEFER).  The worker's pass visits dead slots low to
# high, so a dependency on a HIGHER slot is replayed in the same pass AFTER the
# case was deferred, and before the fix nothing looked at the case again until
# the 30 s reschedule (MXFS_REAP_RETRY_MS): every blocking acquire in a case AG
# waited that long past the moment the case could complete.
#
# THE SCHEDULE.  V, W and S follow the heartbeat slots the group's nodes
# claimed: V holds the lowest, W the next, S the third, and a dead slot is
# replayed by the lowest live slot.  V writes 8 fragmented files and a ninth it
# keeps (K); W and S read every one (published).  W's engine is set to hold
# before its freeze proof (dbg_obl_proof_hold_ms, the case's freeze installed)
# and S's deferral re-look is the arm's (obl_defer_relook).  V removes the 8
# files inside an EFD hold and is destroyed inside it.  W is elected, replays
# V's slice, owns the OPEN case and holds; S installs the case's freeze.  S
# then punches the whole of K: K's blocks lie in V's AGs (each node allocates in
# AGs of its own), so the punch's first free asks for a case AG and parks on
# the freeze (P-OBLF-AG-WAIT comm=fallocate).  W is destroyed inside its hold.
# S is now the only node: its pass visits V's slot first and defers the case
# behind W's unreplayed slice (P-OBL-DEFER slot=<V> ... dead slot <W>), then
# replays and publishes W (P163-RECOVERY-COMPLETE slot=<W>), then looks at the
# case again (P-OBL-UNDEFER), completes it (P-OBL-COMPLETE) and the punch goes
# on.
#   ARM=ctl  obl_defer_relook=0 (the pre-fix behaviour): no P-OBL-RELOOK; the
#            case is looked at again only when one of the worker's timers
#            fires (the deferral's own is 30 s; an earlier pending reap or
#            retry timer can come first, so the wait is anything up to 30 s):
#            graded on a re-look at least 5 s after W's publication, with the
#            case frozen and nothing blocking it.
#   ARM=fix  obl_defer_relook=1 (the default): the end of the pass that
#            published W asks the case again and runs the pass anew
#            (P-OBL-RELOOK queued=1); the re-look within 3 s of W's
#            publication, and the punch's return within 10 s of it.
# Both arms: the punch rc=0, no P-OBLF-AG-TIMEOUT, S not shut down, and after
# S's unmount (V and W stay destroyed) a clean cold chk_mxfs -n.
# EXPOSED only when the punch parked on the freeze before the deferral and W
# was published after it; otherwise the lap is INCONCLUSIVE (2).
# Every time is read on S's own kernel clock: the punch writes its start and
# its end into S's kernel log beside the worker's lines.
#
# Derived time budget: prep (run.sh's own prep_cluster budget, 300 s, which
# includes host lock and VM boot waits; ~33 s measured for three nodes) + V's
# build and the reads ~20 s + the EFD hold <=30 s + V's death detection and the
# election <=110 s + the fence and V's replay on W ~30 s + W's engine to its
# hold <=20 s + S's freeze and the punch's park <=40 s + W's death detection
# and S's election <=110 s + S's fence, W's replay and the deferral ~30 s + the
# control's wait (<=30 s) and the completion <=40 s + the punch's return <=10 s +
# the unmount <=45 s + the cold check (170 s) + captures ~30 s => ~985 s worst
# case; caller bound 1000 s.
# A timeout IS a failure.
#
# Usage: ARM=ctl|fix [PREP=1] tests/obl_defer_lap.sh <label> [group=g3b]
# Exit 0 = the arm's expectation met, 1 = not met, 2 = ABORT or INCONCLUSIVE.
set -u
LABEL=${1:?label}; GROUP=${2:-g3b}
ARM=${ARM:-}
case "$ARM" in ctl|fix) ;; *) echo "ABORT: ARM must be ctl or fix (got '$ARM')"; exit 2 ;; esac
PREP=${PREP:-1}
cd "$(dirname "$0")/.." || exit 2
SSH=tools/mxfs_sshpass.sh
VIRSH="sudo virsh -c qemu:///system"
MNT=${MXFS_MNT:-/mnt/shared}
P=/sys/module/mxfs/parameters
read -r N1 N2 N3 rest <<< "$(tools/mxfs_lab.sh group "$GROUP")"
[ -n "${N1:-}" ] && [ -n "${N2:-}" ] && [ -n "${N3:-}" ] || { echo "ABORT: group $GROUP has no three nodes"; exit 2; }
# a pool rig's LUN is found by the node set it is bound to (tests/lib/rig.sh
# mxfs_pool_field): the group's whole membership, as its prep binds it
export MXFS_NODE_LIST="$(tools/mxfs_lab.sh group "$GROUP" | tr -s ' ' ',')"
. "$(dirname "$0")/lib/runlock.sh"
vmhold_take "obl_defer $LABEL" "$N1" "$N2" "$N3" || { echo "ABORT: could not hold the VMs $N1 $N2 $N3"; exit 2; }
( setsid tools/vm_pool.sh release --after $$ "$N1" "$N2" "$N3" </dev/null >/dev/null 2>&1 & )
OUT=/mxfs/evidence/$(date -u +%Y%m%dT%H%M%SZ)_obldefer_$LABEL
mkdir -p "$OUT"
t0=$(date +%s); el() { echo $(( $(date +%s) - t0 )); }
SV=$(modinfo -F srcversion mxfs.ko 2>/dev/null)
RELOOK=$([ "$ARM" = ctl ] && echo 0 || echo 1)
echo "=== obl_defer label=$LABEL arm=$ARM obl_defer_relook=$RELOOK group=$GROUP nodes=$N1,$N2,$N3 sv=$SV out=$OUT $(date -u +%FT%TZ) ==="
if [ "$PREP" = 1 ]; then
    # No outer timeout: run.sh grades prep_cluster against its own budget.
    MXFS_FORCE_PREP=1 ./run.sh 3/net/mesh/direct --group "$GROUP" prep_cluster > "$OUT/prep.log" 2>&1; prc=$?
    echo "  MEASURED prep: rc=$prc $(grep -a 'prep_cluster OK' "$OUT/prep.log" | tail -1 | cut -c1-160)"
    [ "$prc" = 0 ] && grep -aq 'prep_cluster OK' "$OUT/prep.log" || { echo "RESULT: ABORT label=$LABEL arm=$ARM stage=prep rc=$prc evidence=$OUT"; exit 2; }
fi
. "$(dirname "$0")/lib/rig.sh"
fails=0
MARK="OBD-$LABEL-$$"
KF=/root/obldefer.$LABEL.kmsg

# every node: this tree's build, the switches this lap needs, mounted, and the
# heartbeat slot it claimed.  The roles follow the slots, not the node list:
# the prep mounts the nodes concurrently, so which node claims which slot is
# not fixed, and a dead slot is replayed by the lowest live slot.
declare -A SLOT
for n in $N1 $N2 $N3; do
    value_now_into info "$n" 20 "$OUT/info_$n.txt" '^INFO ' "the build, switches and slot on $n" \
        "echo INFO sv=\$(cat /sys/module/mxfs/srcversion) m=\$(grep -c ' $MNT mxfs ' /proc/mounts) hold=\$(test -w $P/dbg_efd_hold_ms && echo 1 || echo 0) phold=\$(test -w $P/dbg_obl_proof_hold_ms && test -w $P/dbg_obl_proof_release && echo 1 || echo 0) relook=\$(test -w $P/obl_defer_relook && echo 1 || echo 0) comp=\$(cat $P/obl_complete_enable 2>/dev/null) slot=\$(dmesg | grep -ao 'claimed heartbeat slot [0-9]*' | tail -1 | awk '{print \$NF}')"
    echo "  $info ($n)"
    [[ "$info" == *"sv=$SV "* ]] || { echo "RESULT: ABORT label=$LABEL arm=$ARM stage=build ($n srcversion is not the tree's $SV) evidence=$OUT"; exit 2; }
    [[ "$info" == *"m=1 hold=1 phold=1 relook=1 comp=1 "* ]] || { echo "RESULT: ABORT label=$LABEL arm=$ARM stage=switches ($n: not mounted, or a switch is missing or off) evidence=$OUT"; exit 2; }
    s=$(echo "$info" | grep -ao 'slot=[0-9]*' | cut -d= -f2)
    [ -n "$s" ] || { echo "RESULT: ABORT label=$LABEL arm=$ARM stage=slot ($n logged no slot claim) evidence=$OUT"; exit 2; }
    SLOT[$n]=$s
done
read -r V W S <<< "$(for n in $N1 $N2 $N3; do echo "${SLOT[$n]} $n"; done | sort -n | awk '{printf "%s ", $2}')"
VS=${SLOT[$V]}; WS=${SLOT[$W]}
echo "  INFO roles by slot: V=$V (slot $VS, destroyed first) W=$W (slot $WS, V's custodian, destroyed in its hold) S=$S (slot ${SLOT[$S]}, the survivor)"
mxfs_dev_resolve "$S"; MXFS_DEV=$MXFS_DEV_RESOLVED
# each node's kernel log followed into a file from the mark: the lap runs for
# minutes of debug output, more than the ring holds.  Followers an earlier lap
# of this harness left (V's and W's survive their destroys on the VMs' disks)
# go first.
for n in $V $W $S; do rs 15 "$n" "for p in /root/obldefer.*.kmsg.pid; do [ -f \"\$p\" ] && kill \$(cat \"\$p\") 2>/dev/null; done; rm -f /root/obldefer.*.kmsg /root/obldefer.*.kmsg.pid" > /dev/null 2>&1; done
for n in $V $W $S; do kmsg_follow_start "$n" "$MARK" "$KF"; done
# win <file> <node>: the node's followed log since the mark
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
# ktl <file> <pattern>: the kernel time of the last line matching
ktl() { grep -a -- "$2" "$1" | tail -1 | sed -n 's/^\[ *\([0-9][0-9]*\.[0-9]*\)\].*/\1/p'; }
# dms <from> <to>: milliseconds between two kernel times
dms() { awk -v a="$1" -v b="$2" 'BEGIN { printf "%d", (b - a) * 1000 }'; }
restore() {
    # S's deferral re-look back to its default; the followers are duplicates of
    # what the windows already copied here: stopped and deleted, never left
    # to fill the node's root.  V's and W's copies are on destroyed VMs'
    # disks; the next lap's start removes them.
    rs 15 "$S" "echo 1 > $P/obl_defer_relook; kill \$(cat $KF.pid 2>/dev/null) 2>/dev/null; rm -f $KF $KF.pid" > /dev/null 2>&1
}
trap restore EXIT

# ── 0. the switches: W's engine holds before its proof; S's deferral re-look
#       is the arm's and S's own engine does not hold
value_now_into armw "$W" 15 "$OUT/arm_W.txt" '^ARMED ' "the custodian's hold on $W" \
    "echo 120000 > $P/dbg_obl_proof_hold_ms && echo 0 > $P/dbg_obl_proof_release && echo ARMED phold=\$(cat $P/dbg_obl_proof_hold_ms)"
value_now_into arms "$S" 15 "$OUT/arm_S.txt" '^ARMED ' "the survivor's deferral re-look on $S" \
    "echo $RELOOK > $P/obl_defer_relook && echo 0 > $P/dbg_obl_proof_hold_ms && echo ARMED relook=\$(cat $P/obl_defer_relook) phold=\$(cat $P/dbg_obl_proof_hold_ms)"
echo "  W $armw; S $arms"
ck "W's engine holds before its proof" "$(echo "$armw" | grep -ao 'phold=[0-9]*')" "phold=120000"
ck "S's deferral re-look is the arm's ($ARM)" "$(echo "$arms" | grep -ao 'relook=[0-9]*')" "relook=$RELOOK"
ck "S's own engine does not hold" "$(echo "$arms" | grep -ao 'phold=[0-9]*')" "phold=0"

# ── 1. V's fragmented files and the one it keeps, published to W and S
DIR=$MNT/.obldefer_$LABEL; K=$DIR/keep
measure "$V" 120 "$OUT/build.txt" '^ok ino=[0-9]+ keep=[0-9]+ size=[0-9]+$' "the victim's fragmented files on $V" "mkdir -p $DIR && python3 - <<'EOF'
import os
d='$DIR'
for f in range(8):
    fd=os.open(os.path.join(d,'frag%d'%f), os.O_CREAT|os.O_WRONLY|os.O_TRUNC, 0o644)
    for i in range(4096):
        os.pwrite(fd, b'\\xa5'*4096, i*8192)
    os.fsync(fd); os.close(fd)
fd=os.open('$K', os.O_CREAT|os.O_WRONLY|os.O_TRUNC, 0o644)
for i in range(256):
    os.pwrite(fd, b'\\x5a'*4096, i*8192)
os.fsync(fd); os.close(fd)
dfd=os.open(d, os.O_RDONLY); os.fsync(dfd); os.close(dfd)
print('ok ino=%d keep=%d size=%d'%(os.stat(d).st_ino, os.stat('$K').st_ino, os.stat('$K').st_size))
EOF"
KSIZE=$(grep -ao 'size=[0-9]*' "$OUT/build.txt" | cut -d= -f2)
value_now_into kext "$V" 20 "$OUT/kext.txt" '^KEXT [0-9]+$' "K's extent count on $V" "echo KEXT \$(filefrag -v $K 2>/dev/null | grep -ac '^ *[0-9][0-9]*:')"
echo "  INFO V built 8 files and K ($(grep -ao 'keep=[0-9]*' "$OUT/build.txt"), size=$KSIZE, ${kext#KEXT } extents) in $DIR (+$(el)s)"
ck "K is fragmented (>=128 extents)" "$([ "${kext#KEXT }" -ge 128 ] 2>/dev/null && echo yes || echo no)" "yes"
for n in $W $S; do
    value_now_into rd "$n" 60 "$OUT/pub_$n.txt" '^READ [0-9]+$' "the read of V's files on $n" \
        "echo READ \$(for f in $DIR/frag* $K; do head -c 4096 \$f | wc -c; done | grep -c 4096)"
    ck "$n read all 9 of V's files (published before the removals)" "$rd" "READ 9"
done
[ $fails = 0 ] || { echo "RESULT: ABORT label=$LABEL arm=$ARM stage=publish evidence=$OUT"; exit 2; }

# ── 2. V's open EFIs: the 8 files removed inside an EFD hold, V destroyed in it
value_now_into vh "$V" 15 "$OUT/vhold.txt" '^HOLD [0-9]+$' "the EFD hold on $V" "echo 60000 > $P/dbg_efd_hold_ms && echo HOLD \$(cat $P/dbg_efd_hold_ms)"
rs 15 "$V" "setsid nohup sh -c 'for f in $DIR/frag*; do rm -f \$f & done; wait' >/dev/null 2>&1 < /dev/null & echo started" | grep -q started || { echo "RESULT: ABORT label=$LABEL arm=$ARM stage=unlink evidence=$OUT"; exit 2; }
waitf t "$V" 30 "P-EFD-HOLD start"
[ "$t" != timeout ] || { echo "RESULT: ABORT label=$LABEL arm=$ARM stage=hold (no P-EFD-HOLD on $V) evidence=$OUT"; exit 2; }
win "$OUT/kmsg_${V}_prekill.txt" "$V"
$VIRSH destroy "$V" > /dev/null 2>&1; echo "  INFO virsh destroy $V rc=$? at +$(el)s (inside its EFD hold)"

# ── 3. W is elected, replays V's slice, owns the OPEN case and holds; S
#       installs the case's freeze
waitf t "$W" 110 "elected (slot"
[ "$t" != timeout ] || { win "$OUT/kmsg_${W}_noelect.txt" "$W"; echo "RESULT: ABORT label=$LABEL arm=$ARM stage=election ($W was not elected for V) evidence=$OUT"; exit 2; }
waitf t "$S" 30 "not elected for dead-slice replay"
[ "$t" != timeout ] || { echo "RESULT: ABORT label=$LABEL arm=$ARM stage=election ($S did not defer to $W) evidence=$OUT"; exit 2; }
waitf t "$W" 90 "P226-FR-INTENTS-RECOVERABLE slot $VS"
[ "$t" != timeout ] || { win "$OUT/kmsg_${W}_norecov.txt" "$W"; echo "RESULT: ABORT label=$LABEL arm=$ARM stage=open-case (no OPEN case for slot $VS on $W) evidence=$OUT"; exit 2; }
waitf t "$W" 60 "P-OBL-DBG-PROOF-HOLD slot=$VS "
[ "$t" != timeout ] || { win "$OUT/kmsg_${W}_nohold.txt" "$W"; echo "RESULT: ABORT label=$LABEL arm=$ARM stage=proof-hold (W's engine never held for slot $VS) evidence=$OUT"; exit 2; }
waitf t "$S" 30 "P-OBLF-INSTALL slot=$VS"
[ "$t" != timeout ] || { win "$OUT/kmsg_${S}_nofreeze.txt" "$S"; echo "RESULT: ABORT label=$LABEL arm=$ARM stage=freeze ($S never installed the case's freeze) evidence=$OUT"; exit 2; }
win "$OUT/kmsg_${W}_held.txt" "$W"
mask=$(grep -a "P-OBL-OPEN slot=$VS " "$OUT/kmsg_${W}_held.txt" | head -1 | grep -ao 'ag_mask=0x[0-9a-f]*' | cut -d= -f2)
echo "  MEASURED OPEN case on $W: slot $VS ag_mask=${mask:-?}; W holds before its proof; S's freeze installed (+$(el)s)"

# ── 4. S punches the whole of K while the case is frozen
rs 15 "$S" "setsid nohup sh -c 'echo OBD-PUNCH-START > /dev/kmsg; s=\$(date +%s%N); fallocate -p -o 0 -l $KSIZE $K; rc=\$?; e=\$(date +%s%N); echo \"OBD-PUNCH-END rc=\$rc wall_ms=\$(( (e - s) / 1000000 ))\" > /dev/kmsg' > /dev/null 2>&1 < /dev/null & echo started" | grep -q started || { echo "RESULT: ABORT label=$LABEL arm=$ARM stage=punch-start evidence=$OUT"; exit 2; }
waitf park "$S" 20 "P-OBLF-AG-WAIT .*comm=fallocate"
win "$OUT/kmsg_${S}_park.txt" "$S"
if [ "$park" = timeout ]; then
    pend=$(grep -ac 'OBD-PUNCH-END' "$OUT/kmsg_${S}_park.txt")
    echo "  RESULT obl_defer INCONCLUSIVE: the punch did not park on the freeze within 20 s (punch ended: $pend; K's blocks outside ag_mask=${mask:-?}, or the free did not block)"
    echo "RESULT: INCONCLUSIVE label=$LABEL arm=$ARM stage=park fails=$fails wall=$(el)s evidence=$OUT"
    exit 2
fi
echo "  INFO the punch parked on the freeze: $(grep -a 'P-OBLF-AG-WAIT .*comm=fallocate' "$OUT/kmsg_${S}_park.txt" | head -1 | sed 's/.*P-OBLF/P-OBLF/' | cut -c1-120)"

# ── 5. W destroyed inside its hold: S defers V's case behind W's slice,
#       replays and publishes W, looks at the case again and completes it
$VIRSH destroy "$W" > /dev/null 2>&1; echo "  INFO virsh destroy $W rc=$? at +$(el)s (inside its proof hold)"
waitf t "$S" 150 "slot=$VS: P-OBL-DEFER -- the OPEN obligation case waits for dead slot $WS "
if [ "$t" = timeout ]; then
    win "$OUT/kmsg_${S}_nodefer.txt" "$S"
    echo "  RESULT obl_defer INCONCLUSIVE: S never deferred V's case behind W's slice (P-OBL-DEFER slot=$VS ... $WS); its lines:"
    grep -a "slot=$VS: \|P163-RECOVERY-COMPLETE\|P-OBL-COMPLETE\|elected (slot\|NOT replayed" "$OUT/kmsg_${S}_nodefer.txt" | cut -c1-220 | tail -12 | sed 's/^/    S /'
    echo "RESULT: INCONCLUSIVE label=$LABEL arm=$ARM stage=defer fails=$fails wall=$(el)s evidence=$OUT"
    exit 2
fi
waitf t "$S" 90 "P163-RECOVERY-COMPLETE slot=$WS "
ck "S published W's recovery (P163-RECOVERY-COMPLETE slot=$WS)" "$([ "$t" != timeout ] && echo yes || echo no)" "yes"
waitf t "$S" 90 "P-OBL-COMPLETE slot=$VS "
ck "S completed V's case (P-OBL-COMPLETE slot=$VS)" "$([ "$t" != timeout ] && echo yes || echo no)" "yes"
waitf t "$S" 60 "OBD-PUNCH-END"
ck "the punch returned" "$([ "$t" != timeout ] && echo yes || echo no)" "yes"
win "$OUT/kmsg_${S}_final.txt" "$S"
F=$OUT/kmsg_${S}_final.txt
grep -a "slot=$VS: \|P-OBL-RELOOK\|P163-RECOVERY-COMPLETE\|P-OBL-CLAIM\|P-OBL-ENGINE-UNPROVEN\|P-OBL-COMPLETE\|obligation completion did not finish\|P-OBLF-AG-\|OBD-PUNCH\|elected (slot" "$F" | sed 's/^\[ *\([0-9.]*\)\] *\(MXFS\|mxfs\|XFS ([^)]*):\)*[: ]*/    S \1 /' | cut -c1-230 | head -40
t_park=$(kts "$F" 'P-OBLF-AG-WAIT .*comm=fallocate')
t_def1=$(kts "$F" "slot=$VS: P-OBL-DEFER ")
t_defl=$(ktl "$F" "slot=$VS: P-OBL-DEFER ")
t_pub=$(kts "$F" "P163-RECOVERY-COMPLETE slot=$WS ")
t_undef=$(kts "$F" "slot=$VS: P-OBL-UNDEFER ")
t_done=$(kts "$F" "P-OBL-COMPLETE slot=$VS ")
t_pend=$(kts "$F" 'OBD-PUNCH-END')
ndefer=$(grep -ac "slot=$VS: P-OBL-DEFER " "$F")
rl1=$(grep -a "slot=$VS: P-OBL-DEFER " "$F" | head -1 | grep -ao 'relook=[0-9]*' | cut -d= -f2)
nrelook=$(grep -ac 'P-OBL-RELOOK .*queued=1' "$F")
punch_rc=$(grep -a 'OBD-PUNCH-END' "$F" | head -1 | grep -ao 'rc=[0-9]*' | cut -d= -f2)
punch_wall=$(grep -a 'OBD-PUNCH-END' "$F" | head -1 | grep -ao 'wall_ms=[0-9]*' | cut -d= -f2)
d_pub_undef=$( [ -n "$t_pub" ] && [ -n "$t_undef" ] && dms "$t_pub" "$t_undef")
d_def1_undef=$( [ -n "$t_def1" ] && [ -n "$t_undef" ] && dms "$t_def1" "$t_undef")
d_defl_undef=$( [ -n "$t_defl" ] && [ -n "$t_undef" ] && dms "$t_defl" "$t_undef")
d_pub_done=$( [ -n "$t_pub" ] && [ -n "$t_done" ] && dms "$t_pub" "$t_done")
d_pub_pend=$( [ -n "$t_pub" ] && [ -n "$t_pend" ] && dms "$t_pub" "$t_pend")
order=$( [ -n "$t_park" ] && [ -n "$t_def1" ] && [ -n "$t_pub" ] && [ -n "$t_undef" ] && [ -n "$t_done" ] && [ -n "$t_pend" ] && awk -v p="$t_park" -v d="$t_def1" -v b="$t_pub" -v u="$t_undef" -v c="$t_done" -v e="$t_pend" 'BEGIN { print (p < d && d < b && b <= u && u <= c && c <= e) ? "park<defer<pub<=undefer<=done<=end" : "other" }')
tmo=$(grep -ac 'P-OBLF-AG-TIMEOUT' "$F")
shut=$(grep -ac 'Shutting down filesystem' "$F")
echo "  MEASURED park=${t_park:-?} defer=${t_def1:-?}..${t_defl:-?} (x$ndefer, relook=${rl1:-?}; P-OBL-RELOOK queued=1 x$nrelook) W_published=${t_pub:-?} undefer=${t_undef:-?} done=${t_done:-?} punch_end=${t_pend:-?} (S's clock, s)"
echo "  MEASURED W's publication->re-look ${d_pub_undef:-?} ms, first/last deferral->re-look ${d_def1_undef:-?}/${d_defl_undef:-?} ms, publication->completion ${d_pub_done:-?} ms, publication->punch return ${d_pub_pend:-?} ms; punch rc=${punch_rc:-?} wall=${punch_wall:-?} ms; order ${order:-?}; P-OBLF-AG-TIMEOUT=$tmo shutdown lines=$shut"
ck "the deferral ran with the arm's re-look switch" "${rl1:-?}" "$RELOOK"
ck "the punch parked before the deferral; W published after it; then the re-look, the completion and the punch's return" "${order:-?}" "park<defer<pub<=undefer<=done<=end"
ck "the punch succeeded (rc=0)" "${punch_rc:-?}" "0"
ck "no blocking acquire outlived the freeze budget (ZERO P-OBLF-AG-TIMEOUT)" "$tmo" "0"
if [ "$ARM" = ctl ]; then
    ck "(control) no re-look at the end of the pass (ZERO P-OBL-RELOOK queued=1)" "$nrelook" "0"
    ckge "(control) the re-look waited for a timer, at least 5 s after W's publication (ms)" "${d_pub_undef:-}" 5000
else
    ckge "the end of the pass that published W ran the pass again (P-OBL-RELOOK queued=1)" "$nrelook" 1
    ck "the re-look came within 3 s of W's publication" "$([ "${d_pub_undef:-99999}" -le 3000 ] 2>/dev/null && echo yes || echo no)" "yes"
    ck "the punch returned within 10 s of W's publication" "$([ "${d_pub_pend:-99999}" -le 10000 ] 2>/dev/null && echo yes || echo no)" "yes"
fi

# ── 6. the platter, cold
measure "$S" 60 "$OUT/umount_$S.txt" '^umount_rc=' "the unmount of $S" "timeout 45 umount $MNT; echo umount_rc=\$? mounted=\$(grep -c ' $MNT mxfs ' /proc/mounts)"
ck "$S unmounted for the cold check" "$(grep -ao 'mounted=[0-9]*' "$OUT/umount_$S.txt" | cut -d= -f2)" "0"
measure "$S" 200 "$OUT/chk_cold.txt" '^chk_rc=' "the cold chk_mxfs -n on $S" "timeout 170 /src/mxfs/tools/chk_mxfs -n $MXFS_DEV > /tmp/chk_cold_$LABEL.txt 2>&1; echo chk_rc=\$?; grep -a 'AGFL aliasing\|Btree block owners\|ERROR' /tmp/chk_cold_$LABEL.txt | head -24; tail -3 /tmp/chk_cold_$LABEL.txt"
sed 's/^/    /' "$OUT/chk_cold.txt" | head -30
ck "chk_mxfs -n is clean (rc=0)" "$(grep -ao '^chk_rc=[0-9]*' "$OUT/chk_cold.txt" | cut -d= -f2)" "0"
bug=$(grep -ac '\bBUG: \|Oops\|WARNING: \|Shutting down filesystem' "$F")
ck "$S: no BUG/Oops/WARNING/shutdown" "$bug" "0"
echo "=== obl_defer $LABEL arm=$ARM: fails=$fails wall=$(el)s out=$OUT -- the LUN must be re-prepared before any other test ==="
echo "RESULT: $([ "$fails" = 0 ] && echo PASS || echo FAIL) label=$LABEL arm=$ARM expect=$([ "$ARM" = ctl ] && echo stall || echo prompt) relook=$RELOOK pub_to_relook_ms=${d_pub_undef:-?} pub_to_punch_ms=${d_pub_pend:-?} deferrals=$ndefer fails=$fails wall=$(el)s evidence=$OUT"
[ "$fails" = 0 ]
