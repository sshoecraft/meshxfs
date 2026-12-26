#!/bin/bash
# tests/obl_freeze_proof_lap.sh — the obligation freeze proof's positive control
# (D-OBLIGATION-COMPLETION-RERUN-CAN-FREE-A-REUSED-EXTENT-A-SECOND-TIME, part c;
# docs/rulings/obligation-freeze-scan-acknowledgment.md) on three nodes of the
# network lock manager.
#
# THE HAZARD.  A dead node V leaves an OPEN obligation case: extents its open
# EFIs named, still allocated with no owner.  The custodian C frees them one
# transaction each and gives the AG back after every one.  A live peer P that
# has not yet installed the case's freeze can then take the AG and allocate an
# extent C has just freed; when C's run fails before the extent is recorded
# done, the re-run reads it EMPTY and frees it a second time: one block with
# two owners.  Two nodes cannot show it (C is the only survivor), so this lap
# runs three: V, C and P, by the heartbeat slots the group's nodes claimed at
# the prep, lowest first.  A dead slot is replayed by the lowest live slot
# (dlm/v5_mount.c v5_dispatch_slice_recovery), so with V the lowest C is the
# custodian; the lap checks that from C's "elected" line and P's "not elected"
# line and ABORTs otherwise.
#
# THE SCHEDULE.  V writes 8 fragmented files, C and P read them (published),
# V removes them under dbg_efd_hold_ms and is destroyed inside the hold, so
# its slice carries open EFIs.  P's observer is held back for the whole lap
# (dbg_obl_observe_suppress=1: P installs no case read from the heartbeat
# table and acknowledges no scan, while its beats go on landing), and C's
# progress record of entry 0 is made to fail once (dbg_obl_prog_fail_after=1:
# the free is durable, unrecorded, and the AG is given back).  As soon as C
# logs that failure, P takes exactly entry 0's extent X onto its AGFL through
# the ordinary blocking AG acquire (dbg_obl_peer_take), inside the worker's
# 30 s retry delay.
#   ARM=ctl  (C obl_freeze_proof=0): C frees X with nothing proven, P takes X,
#            the re-run reads X EMPTY and frees it again.  Expected: entry 0
#            decided EMPTY->freed twice, P's take rc=0 between them, and the
#            cold check finds X both on the AGFL and free in the BNO btree.
#   ARM=fix  (C obl_freeze_proof=1): C's first run cannot prove P and frees
#            nothing (P-OBL-FREEZE-PROOF rc=-11 naming P's slot,
#            P-OBL-ENGINE-UNPROVEN, ZERO P-OBL-ENGINE-EXTENT before it).  The
#            lap then lets P's observer go (dbg_obl_observe_suppress=0): P
#            installs the freeze (P-OBLF-INSTALL), C's next run proves P and
#            frees X, entry 0's record fails, P's take waits on the freeze
#            (P-OBLF-AG-WAIT), the re-run proves again and finds X FULL, the
#            case completes, and only then does P's take of X go through.  The
#            cold check is clean.
# The oracle is the platter: after the case completes C and P unmount (V stays
# destroyed) and a cold chk_mxfs -n runs on C.
#
# Derived time budget: prep (run.sh's own prep_cluster budget, 300 s, which
# includes host lock and VM boot waits; ~60 s measured for three nodes without
# them) + V's build and the reads ~10 s + the hold <=30 s + death detection and
# the election <=110 s (the 2-node lap's bound) + fence and replay ~25 s + the
# fix arm's first run (the proof's 20 s budget) + two worker retries (30 s each,
# MXFS_REAP_RETRY_MS) + two proofs (~6 s each: three heartbeat intervals) + the
# engine (<=5 s measured) + P's take after the completion <=10 s + two unmounts
# (<=45 s each) + the cold check (170 s, as the 2-node lap) + captures ~30 s
# => ~600 s without lock or boot waits; caller bound 900 s (the prep's own
# 300 s budget is part of it).  A timeout IS a failure.
#
# Usage: ARM=ctl|fix [PREP=1] tests/obl_freeze_proof_lap.sh <label> [group=g3b]
# Exit 0 = the arm's expectation met, 1 = not met, 2 = ABORT (precondition).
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
vmhold_take "obl_freeze_proof $LABEL" "$N1" "$N2" "$N3" || { echo "ABORT: could not hold the VMs $N1 $N2 $N3"; exit 2; }
( setsid tools/vm_pool.sh release --after $$ "$N1" "$N2" "$N3" </dev/null >/dev/null 2>&1 & )
OUT=/mxfs/evidence/$(date -u +%Y%m%dT%H%M%SZ)_oblproof_$LABEL
mkdir -p "$OUT"
t0=$(date +%s); el() { echo $(( $(date +%s) - t0 )); }
SV=$(modinfo -F srcversion mxfs.ko 2>/dev/null)
echo "=== obl_freeze_proof label=$LABEL arm=$ARM group=$GROUP nodes=$N1,$N2,$N3 sv=$SV out=$OUT $(date -u +%FT%TZ) ==="
if [ "$PREP" = 1 ]; then
    # No outer timeout: run.sh grades prep_cluster against its own budget.
    MXFS_FORCE_PREP=1 ./run.sh 3/net/mesh/direct --group "$GROUP" prep_cluster > "$OUT/prep.log" 2>&1; prc=$?
    echo "  MEASURED prep: rc=$prc $(grep -a 'prep_cluster OK' "$OUT/prep.log" | tail -1 | cut -c1-160)"
    [ "$prc" = 0 ] && grep -aq 'prep_cluster OK' "$OUT/prep.log" || { echo "RESULT: ABORT label=$LABEL arm=$ARM stage=prep rc=$prc evidence=$OUT"; exit 2; }
fi
. "$(dirname "$0")/lib/rig.sh"
fails=0
ge1() { [ "${1:-0}" -ge 1 ] 2>/dev/null && echo yes || echo no; }
MARK="OFP-$LABEL-$$"
KF=/root/oblproof.$LABEL.kmsg

# every node: this tree's build, the switches this lap needs, mounted, and the
# heartbeat slot it claimed.  The roles follow the slots, not the node list:
# the prep mounts the nodes concurrently, so which node claims which slot is
# not fixed (ofpf2 found the list's second node in slot 2 and aborted at the
# election), and a dead slot is replayed by the lowest live slot.
declare -A SLOT
for n in $N1 $N2 $N3; do
    value_now_into info "$n" 20 "$OUT/info_$n.txt" '^INFO ' "the build, switches and slot on $n" \
        "echo INFO sv=\$(cat /sys/module/mxfs/srcversion) m=\$(grep -c ' $MNT mxfs ' /proc/mounts) hold=\$(test -w $P/dbg_efd_hold_ms && echo 1 || echo 0) proof=\$(test -w $P/obl_freeze_proof && echo 1 || echo 0) sup=\$(test -w $P/dbg_obl_observe_suppress && echo 1 || echo 0) pfail=\$(test -w $P/dbg_obl_prog_fail_after && echo 1 || echo 0) take=\$(test -w $P/dbg_obl_peer_take && echo 1 || echo 0) comp=\$(cat $P/obl_complete_enable 2>/dev/null) slot=\$(dmesg | grep -ao 'claimed heartbeat slot [0-9]*' | tail -1 | awk '{print \$NF}')"
    echo "  $info ($n)"
    [[ "$info" == *"sv=$SV "* ]] || { echo "RESULT: ABORT label=$LABEL arm=$ARM stage=build ($n srcversion is not the tree's $SV) evidence=$OUT"; exit 2; }
    [[ "$info" == *"m=1 "* && "$info" == *"hold=1 proof=1 sup=1 pfail=1 take=1 comp=1 "* ]] || { echo "RESULT: ABORT label=$LABEL arm=$ARM stage=switches ($n: not mounted or a switch is missing) evidence=$OUT"; exit 2; }
    s=$(echo "$info" | grep -ao 'slot=[0-9]*' | cut -d= -f2)
    [ -n "$s" ] || { echo "RESULT: ABORT label=$LABEL arm=$ARM stage=slot ($n logged no slot claim) evidence=$OUT"; exit 2; }
    SLOT[$n]=$s
done
read -r V C PN <<< "$(for n in $N1 $N2 $N3; do echo "${SLOT[$n]} $n"; done | sort -n | awk '{printf "%s ", $2}')"
echo "  INFO roles by slot: V=$V (slot ${SLOT[$V]}) C=$C (slot ${SLOT[$C]}) P=$PN (slot ${SLOT[$PN]})"
mxfs_dev_resolve "$C"; MXFS_DEV=$MXFS_DEV_RESOLVED
# each node's kernel log followed into a file from the mark: the lap runs for
# minutes of debug output, more than the ring holds.  Followers an earlier lap
# of this harness left (V's survives its destroy on the VM's disk) go first.
for n in $V $C $PN; do rs 15 "$n" "for p in /root/oblproof.*.kmsg.pid; do [ -f \"\$p\" ] && kill \$(cat \"\$p\") 2>/dev/null; done; rm -f /root/oblproof.*.kmsg /root/oblproof.*.kmsg.pid" > /dev/null 2>&1; done
for n in $V $C $PN; do kmsg_follow_start "$n" "$MARK" "$KF"; done
# win <file> <node>: the node's followed log since the mark
win() { window_into "$1" "$2" 25 "$MARK" "$KF"; }
# waitf <var> <node> <bound-s> <pattern>: wait_for_into over the followed log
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
restore() {
    rs 15 "$C" "echo 1 > $P/obl_freeze_proof; echo 0 > $P/dbg_obl_prog_fail_after" > /dev/null 2>&1
    rs 15 "$PN" "echo 0 > $P/dbg_obl_observe_suppress" > /dev/null 2>&1
    # the followers are duplicates of what the windows already copied here:
    # stopped and deleted, never left to fill the nodes' roots.  V's copy is
    # on a destroyed VM's disk; the next lap's start removes it.
    for n in $C $PN; do rs 15 "$n" "kill \$(cat $KF.pid 2>/dev/null) 2>/dev/null; rm -f $KF $KF.pid" > /dev/null 2>&1; done
}
trap restore EXIT

# ── 0. the switches: P's observer held back, C's entry-0 record set to fail,
#       C's proof on (fix) or off (ctl)
PROOF=$([ "$ARM" = fix ] && echo 1 || echo 0)
value_now_into armc "$C" 15 "$OUT/arm_C.txt" '^ARMED ' "the custodian's switches on $C" \
    "echo $PROOF > $P/obl_freeze_proof && echo 1 > $P/dbg_obl_prog_fail_after && echo ARMED proof=\$(cat $P/obl_freeze_proof) pfail=\$(cat $P/dbg_obl_prog_fail_after) budget=\$(cat $P/obl_freeze_proof_ms)"
value_now_into armp "$PN" 15 "$OUT/arm_P.txt" '^ARMED ' "the peer's switch on $PN" \
    "echo 1 > $P/dbg_obl_observe_suppress && echo ARMED suppress=\$(cat $P/dbg_obl_observe_suppress)"
echo "  C $armc; P $armp"
ck "C's proof switch is the arm's ($ARM)" "$(echo "$armc" | grep -ao 'proof=[0-9]*')" "proof=$PROOF"
ck "P's observer is held back" "$armp" "ARMED suppress=1"

# ── 1. V's fragmented files, published to C and P
DIR=$MNT/.oblproof_$LABEL
measure "$V" 90 "$OUT/build.txt" '^ok ino=[0-9]+$' "the victim's fragmented files on $V" "mkdir -p $DIR && python3 - <<'EOF'
import os
d='$DIR'
for f in range(8):
    fd=os.open(os.path.join(d,'frag%d'%f), os.O_CREAT|os.O_WRONLY|os.O_TRUNC, 0o644)
    for i in range(4096):
        os.pwrite(fd, b'\\xa5'*4096, i*8192)
    os.fsync(fd); os.close(fd)
dfd=os.open(d, os.O_RDONLY); os.fsync(dfd)
print('ok ino=%d'%os.stat(d).st_ino)
EOF"
for n in $C $PN; do
    value_now_into rd "$n" 60 "$OUT/pub_$n.txt" '^READ [0-9]+$' "the read of V's files on $n" \
        "echo READ \$(for f in $DIR/frag*; do head -c 4096 \$f | wc -c; done | grep -c 4096)"
    ck "$n read all 8 of V's files (published before the removal)" "$rd" "READ 8"
done
[ $fails = 0 ] || { echo "RESULT: ABORT label=$LABEL arm=$ARM stage=publish evidence=$OUT"; exit 2; }

# ── 2. the open EFIs: V removes the files inside an EFD hold and is destroyed in it
value_now_into vh "$V" 15 "$OUT/vhold.txt" '^HOLD [0-9]+$' "the EFD hold on $V" "echo 60000 > $P/dbg_efd_hold_ms && echo HOLD \$(cat $P/dbg_efd_hold_ms)"
rs 15 "$V" "setsid nohup sh -c 'for f in $DIR/frag*; do rm -f \$f & done; wait' >/dev/null 2>&1 < /dev/null & echo started" | grep -q started || { echo "RESULT: ABORT label=$LABEL arm=$ARM stage=unlink evidence=$OUT"; exit 2; }
waitf t "$V" 30 "P-EFD-HOLD start"
[ "$t" != timeout ] || { echo "  no P-EFD-HOLD on $V: nothing to destroy into"; echo "RESULT: ABORT label=$LABEL arm=$ARM stage=hold evidence=$OUT"; exit 2; }
win "$OUT/kmsg_${V}_prekill.txt" "$V"
$VIRSH destroy "$V" > /dev/null 2>&1; echo "  INFO virsh destroy $V rc=$? at +$(el)s (inside its EFD hold, ${t}s after the removal began)"

# ── 3. the election: C replays V's slice and owns the case
waitf t "$C" 110 "elected (slot"
[ "$t" != timeout ] || { win "$OUT/kmsg_${C}_noelect.txt" "$C"; echo "RESULT: ABORT label=$LABEL arm=$ARM stage=election ($C was not elected) evidence=$OUT"; exit 2; }
win "$OUT/kmsg_${C}_elect.txt" "$C"
vline=$(grep -a 'lease expired/died' "$OUT/kmsg_${C}_elect.txt" | head -1)
vslot=$(echo "$vline" | grep -ao '(slot [0-9]*' | tr -dc '0-9')
[ -n "$vslot" ] || { echo "RESULT: ABORT label=$LABEL arm=$ARM stage=victim-slot evidence=$OUT"; exit 2; }
waitf t "$PN" 30 "not elected for dead-slice replay"
[ "$t" != timeout ] || { echo "RESULT: ABORT label=$LABEL arm=$ARM stage=election ($PN did not defer to $C) evidence=$OUT"; exit 2; }
echo "  INFO V's slot=$vslot; $C elected, $PN deferred (+$(el)s)"
waitf t "$C" 90 "P226-FR-INTENTS-RECOVERABLE slot $vslot"
[ "$t" != timeout ] || { win "$OUT/kmsg_${C}_norecov.txt" "$C"; echo "RESULT: ABORT label=$LABEL arm=$ARM stage=open-case (no OPEN obligation case on $C) evidence=$OUT"; exit 2; }

# ── 4. the admission (fix): nothing freed while P is unproven, then P let go
if [ "$ARM" = fix ]; then
    waitf t "$C" 120 "P-OBL-ENGINE-UNPROVEN slot=$vslot"
    win "$OUT/kmsg_${C}_admission.txt" "$C"
    grep -a 'P-OBL-FREEZE-PROOF\|P-OBL-FREEZE-UNPROVEN\|P-OBL-ENGINE-\|P-OBLF-' "$OUT/kmsg_${C}_admission.txt" | sed 's/.*\(MXFS\|mxfs\|disklock\): /    C: /' | cut -c1-240 | head -12
    ck "C's first run could not prove P (P-OBL-ENGINE-UNPROVEN)" "$([ "$t" != timeout ] && echo yes || echo no)" "yes"
    pslot_bit=$(grep -a 'P-OBL-FREEZE-UNPROVEN slot=' "$OUT/kmsg_${C}_admission.txt" | head -1 | grep -ao 'slot=[0-9]*' | cut -d= -f2)
    echo "  MEASURED unproven slot named by C: ${pslot_bit:-none}"
    ck "C's proof named an unproven slot" "$(ge1 "$( [ -n "$pslot_bit" ] && echo 1 || echo 0)")" "yes"
    ck "C freed nothing before the proof (ZERO P-OBL-ENGINE-EXTENT)" "$(grep -ac "P-OBL-ENGINE-EXTENT slot=$vslot " "$OUT/kmsg_${C}_admission.txt")" "0"
    ck "C began no completion transaction (ZERO P-OBL-ENGINE-START)" "$(grep -ac "P-OBL-ENGINE-START slot=$vslot " "$OUT/kmsg_${C}_admission.txt")" "0"
    value_now_into rel "$PN" 15 "$OUT/release_P.txt" '^RELEASED ' "P's observer let go" "echo 0 > $P/dbg_obl_observe_suppress && echo RELEASED suppress=\$(cat $P/dbg_obl_observe_suppress)"
    waitf t "$PN" 20 "P-OBLF-INSTALL slot=$vslot"
    ck "P installed the case's freeze once its observer was let go (P-OBLF-INSTALL)" "$([ "$t" != timeout ] && echo yes || echo no)" "yes"
fi

# ── 5. entry 0 freed and unrecorded on C, then P takes exactly that extent
waitf t "$C" 150 "P-OBL-DBG-PROG-FAIL slot=$vslot entry 0 "
[ "$t" != timeout ] || { win "$OUT/kmsg_${C}_noprogfail.txt" "$C"; echo "RESULT: ABORT label=$LABEL arm=$ARM stage=prog-fail (C never reached entry 0's record) evidence=$OUT"; exit 2; }
win "$OUT/kmsg_${C}_entry0.txt" "$C"
x=$(grep -a "P-OBL-ENGINE-EXTENT slot=$vslot entry 0 .*EMPTY->freed" "$OUT/kmsg_${C}_entry0.txt" | head -1)
xag=$(echo "$x" | grep -ao 'agno=[0-9]*' | cut -d= -f2); xbno=$(echo "$x" | grep -ao 'agbno=[0-9]*' | cut -d= -f2); xlen=$(echo "$x" | grep -ao 'len=[0-9]*' | cut -d= -f2)
echo "  MEASURED entry 0: $(echo "$x" | sed 's/.*MXFS: //' | cut -c1-160)"
[ -n "$xag" ] && [ -n "$xbno" ] && [ -n "$xlen" ] || { echo "RESULT: ABORT label=$LABEL arm=$ARM stage=entry0 (entry 0 was not freed EMPTY on C, so there is no extent to take) evidence=$OUT"; exit 2; }
rs 15 "$PN" "setsid nohup sh -c 'echo $xag:$xbno:$xlen > $P/dbg_obl_peer_take' > /dev/null 2>&1 < /dev/null & echo started" | grep -q started || { echo "RESULT: ABORT label=$LABEL arm=$ARM stage=take evidence=$OUT"; exit 2; }
waitf t "$PN" 20 "P-OBL-DBG-PEER-TAKE-BEGIN agno=$xag agbno=$xbno "
[ "$t" != timeout ] || { echo "RESULT: ABORT label=$LABEL arm=$ARM stage=take-begin evidence=$OUT"; exit 2; }

if [ "$ARM" = ctl ]; then
    waitf t "$PN" 25 "P-OBL-DBG-PEER-TAKE agno=$xag agbno=$xbno len=$xlen rc="
    win "$OUT/kmsg_${PN}_take.txt" "$PN"
    win "$OUT/kmsg_${C}_attake.txt" "$C"
    take=$(grep -a "P-OBL-DBG-PEER-TAKE agno=$xag agbno=$xbno len=$xlen rc=" "$OUT/kmsg_${PN}_take.txt" | head -1)
    echo "  MEASURED P: $(echo "$take" | sed 's/.*MXFS: //' | cut -c1-200)"
    ck "(control) P took X through the ordinary acquire (rc=0)" "$(echo "$take" | grep -ao ' rc=-*[0-9]*' | head -1)" " rc=0"
    ck "(control) C had decided entry 0 once when P took X" "$(grep -ac "P-OBL-ENGINE-EXTENT slot=$vslot entry 0 " "$OUT/kmsg_${C}_attake.txt")" "1"
    waitf t "$C" 150 "P-OBL-COMPLETE slot=$vslot"
    ck "(control) the case completed after the re-run" "$([ "$t" != timeout ] && echo yes || echo no)" "yes"
else
    waitf t "$PN" 20 "P-OBLF-AG-WAIT agno=$xag "
    ck "P's take of X waits on the freeze (P-OBLF-AG-WAIT agno=$xag)" "$([ "$t" != timeout ] && echo yes || echo no)" "yes"
    waitf t "$C" 150 "P-OBL-COMPLETE slot=$vslot"
    ck "the case completed (P-OBL-COMPLETE)" "$([ "$t" != timeout ] && echo yes || echo no)" "yes"
    waitf t "$PN" 40 "P-OBL-DBG-PEER-TAKE agno=$xag agbno=$xbno len=$xlen rc="
    win "$OUT/kmsg_${PN}_take.txt" "$PN"
    echo "  MEASURED P: $(grep -a "P-OBL-DBG-PEER-TAKE agno=$xag agbno=$xbno len=$xlen rc=" "$OUT/kmsg_${PN}_take.txt" | head -1 | sed 's/.*MXFS: //' | cut -c1-200)"
    # The order is judged on P's own log, where both events are P's: its take
    # of X may commit only after P lifted the case's freeze.  Reading P's log
    # once C's completion has been seen cannot tell a take that went through
    # inside the freeze from one that committed milliseconds after P's lift
    # (ofpf3: lift at 1767.523859, take at 1767.529032, counted as early).
    lift_ln=$(grep -an "P-OBLF-LIFT slot=$vslot " "$OUT/kmsg_${PN}_take.txt" | head -1 | cut -d: -f1)
    take_ln=$(grep -an "P-OBL-DBG-PEER-TAKE agno=$xag agbno=$xbno len=$xlen rc=0" "$OUT/kmsg_${PN}_take.txt" | head -1 | cut -d: -f1)
    echo "  MEASURED P's log: freeze lift at line ${lift_ln:-none}, take of X committed at line ${take_ln:-none}"
    ck "P lifted the case's freeze (P-OBLF-LIFT on P)" "$([ -n "$lift_ln" ] && echo yes || echo no)" "yes"
    ck "P's take of X committed only after P's lift" "$([ -n "$lift_ln" ] && [ -n "$take_ln" ] && [ "$take_ln" -gt "$lift_ln" ] && echo yes || echo no)" "yes"
fi

# ── 6. what C did, then the platter, cold
win "$OUT/kmsg_${C}_final.txt" "$C"
grep -a 'P-OBL-FREEZE-PROOF\|P-OBL-ENGINE-\|P-OBL-PROGRESS-\|P-OBL-DBG-\|P-OBL-COMPLETE\|obligation completion did not finish' "$OUT/kmsg_${C}_final.txt" | sed 's/.*\(MXFS\|mxfs\|disklock\): /    C: /' | cut -c1-240 | head -40
e0=$(grep -ac "P-OBL-ENGINE-EXTENT slot=$vslot entry 0 agno=$xag agbno=$xbno .*EMPTY->freed" "$OUT/kmsg_${C}_final.txt")
e0full=$(grep -ac "P-OBL-ENGINE-EXTENT slot=$vslot entry 0 agno=$xag agbno=$xbno .*FULL->already-free" "$OUT/kmsg_${C}_final.txt")
proof_ok=$(grep -ac "P-OBL-FREEZE-PROOF victim_slot=$vslot rc=0 " "$OUT/kmsg_${C}_final.txt")
echo "  MEASURED entry 0 on C: EMPTY->freed x$e0, FULL->already-free x$e0full; proofs passed=$proof_ok"
if [ "$ARM" = ctl ]; then
    ck "(control) C freed X twice (entry 0 EMPTY->freed in both runs)" "$e0" "2"
else
    ck "C freed X once" "$e0" "1"
    ck "the re-run found X already free (FULL)" "$e0full" "1"
    ckge "C proved the peers before each run that freed (P-OBL-FREEZE-PROOF rc=0)" "$proof_ok" 2
fi
for n in $C $PN; do
    measure "$n" 60 "$OUT/umount_$n.txt" '^umount_rc=' "the unmount of $n" "timeout 45 umount $MNT; echo umount_rc=\$? mounted=\$(grep -c ' $MNT mxfs ' /proc/mounts)"
    ck "$n unmounted for the cold check" "$(grep -ao 'mounted=[0-9]*' "$OUT/umount_$n.txt" | cut -d= -f2)" "0"
done
measure "$C" 200 "$OUT/chk_cold.txt" '^chk_rc=' "the cold chk_mxfs -n on $C" "timeout 170 /src/mxfs/tools/chk_mxfs -n $MXFS_DEV > /tmp/chk_cold_$LABEL.txt 2>&1; echo chk_rc=\$?; grep -a 'AGFL aliasing\|ERROR' /tmp/chk_cold_$LABEL.txt | head -24; tail -3 /tmp/chk_cold_$LABEL.txt"
sed 's/^/    /' "$OUT/chk_cold.txt" | head -30
chk_rc=$(grep -ao '^chk_rc=[0-9]*' "$OUT/chk_cold.txt" | cut -d= -f2)
x_alias=$(grep -ac "AG $xag block $xbno is on the AGFL AND free in the BNO btree" "$OUT/chk_cold.txt")
alias_ok=$(grep -ac 'AGFL aliasing \.* OK' "$OUT/chk_cold.txt")
if [ "$ARM" = ctl ]; then
    ck "(control) the cold check finds X both on the AGFL and free" "$(ge1 "$x_alias")" "yes"
    ck "(control) chk_mxfs -n reports errors" "$([ "${chk_rc:-0}" != 0 ] && echo yes || echo no)" "yes"
else
    ck "the cold check finds no AGFL block also free (AGFL aliasing OK)" "$(ge1 "$alias_ok")" "yes"
    ck "X is not also free" "$x_alias" "0"
    ck "chk_mxfs -n is clean (rc=0)" "${chk_rc:-none}" "0"
fi
for n in $C $PN; do
    bug=$(grep -ac '\bBUG: \|Oops\|WARNING: \|Shutting down filesystem' "$( [ "$n" = "$C" ] && echo "$OUT/kmsg_${C}_final.txt" || echo "$OUT/kmsg_${PN}_take.txt")")
    ck "$n: no BUG/Oops/WARNING/shutdown" "$bug" "0"
done
echo "=== obl_freeze_proof $LABEL arm=$ARM: fails=$fails wall=$(el)s out=$OUT -- the LUN must be re-prepared before any other test ==="
echo "RESULT: $([ "$fails" = 0 ] && echo PASS || echo FAIL) label=$LABEL arm=$ARM expect=$([ "$ARM" = ctl ] && echo double-free || echo clean) fails=$fails wall=$(el)s evidence=$OUT"
[ "$fails" = 0 ]
