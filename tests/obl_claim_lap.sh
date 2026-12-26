#!/bin/bash
# tests/obl_claim_lap.sh — two OPEN obligation cases that share an AG on one
# custodian (D-OBLIGATION-COMPLETION-RERUN-CAN-FREE-A-REUSED-EXTENT-A-SECOND-TIME,
# part d: the case claim, dlm/recov_obl_done.h THE CLAIM) on three nodes of the
# network lock manager.
#
# THE HAZARD.  The engine decides only the entry in flight by EMPTY/FULL, and
# that is safe only while nothing allocates its extent between its free and its
# decision.  The engine task is exempt from every obligation freeze, so when two
# OPEN cases share an AG, case A's run that ends after an entry's free and
# before its progress record leaves that extent X free and unrecorded, and case
# B's engine, run next by the same worker, can take X in a freelist refill.
# A's re-run then reads X EMPTY and frees it a second time: one block on the
# AGFL and free.
#
# THE SCHEDULE.  The roles follow the heartbeat slots the group's nodes claimed:
# V1 the lowest, V2 the next, C the third.  V1 writes 16 fragmented files in two
# directories; V2 and C read them (published).  V1 removes the first
# directory's files and V2 the second's, each inside an EFD hold, and both are
# destroyed inside their holds: two slices whose open EFIs name extents in the
# AG V1's files occupy.  C, the only survivor, replays both slices and owns two
# OPEN cases sharing that AG.  C's switches: dbg_obl_prog_fail_after=1 (the
# first case run, A, frees entry 0 and its record is not written: X freed and
# unrecorded) and dbg_obl_refill_takes_other=1 (the first refill the other
# case, B, makes in X's AG takes X onto the AGFL while X is unrecorded and
# free).  Which victim's case runs first is the worker's; A and B are read from
# C's log.
#   ARM=ctl  obl_claim=0: B runs right after A's failed run and takes X
#            (P-OBL-DBG-REFILL-TAKE-OTHER rc=0); A's re-run reads X EMPTY and
#            frees it again; the cold chk_mxfs -n finds X on the AGFL and free.
#   ARM=fix  obl_claim=1: A claims its AGs (P-OBL-CLAIM); B's claim is blocked
#            by A's (P-OBL-CLAIM-WAIT by_slot=A) until A completes; A's re-run
#            reads X FULL; the take is never made (the switch is still armed);
#            the cold check is clean.
# The oracle is the platter: after both cases complete C unmounts (V1 and V2
# stay destroyed) and a cold chk_mxfs -n runs on C.
#
# Derived time budget: prep (run.sh's own prep_cluster budget, 300 s, which
# includes host lock and VM boot waits; ~35 s measured for three nodes without
# them) + V1's build and the reads ~15 s + both holds <=30 s + death detection
# and the elections <=110 s (the 2-node lap's bound) + fences and two slice
# replays ~50 s + A's run and B's (the proof has no live peer: ~2 s each) +
# A's re-run after the worker's retry (ctl: 30 s, MXFS_REAP_RETRY_MS; fix: the
# 1 s claim retry) + the engines <=10 s + the unmount (<=45 s) + the cold check
# (170 s, as the 2-node lap) + captures ~30 s => ~790 s worst case with no lock
# or boot waits; caller bound 900 s (the prep's own 300 s budget is part of it).
# A timeout IS a failure.
#
# Usage: ARM=ctl|fix [PREP=1] tests/obl_claim_lap.sh <label> [group=g3b]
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
vmhold_take "obl_claim $LABEL" "$N1" "$N2" "$N3" || { echo "ABORT: could not hold the VMs $N1 $N2 $N3"; exit 2; }
( setsid tools/vm_pool.sh release --after $$ "$N1" "$N2" "$N3" </dev/null >/dev/null 2>&1 & )
OUT=/mxfs/evidence/$(date -u +%Y%m%dT%H%M%SZ)_oblclaim_$LABEL
mkdir -p "$OUT"
t0=$(date +%s); el() { echo $(( $(date +%s) - t0 )); }
SV=$(modinfo -F srcversion mxfs.ko 2>/dev/null)
echo "=== obl_claim label=$LABEL arm=$ARM group=$GROUP nodes=$N1,$N2,$N3 sv=$SV out=$OUT $(date -u +%FT%TZ) ==="
if [ "$PREP" = 1 ]; then
    # No outer timeout: run.sh grades prep_cluster against its own budget.
    MXFS_FORCE_PREP=1 ./run.sh 3/net/mesh/direct --group "$GROUP" prep_cluster > "$OUT/prep.log" 2>&1; prc=$?
    echo "  MEASURED prep: rc=$prc $(grep -a 'prep_cluster OK' "$OUT/prep.log" | tail -1 | cut -c1-160)"
    [ "$prc" = 0 ] && grep -aq 'prep_cluster OK' "$OUT/prep.log" || { echo "RESULT: ABORT label=$LABEL arm=$ARM stage=prep rc=$prc evidence=$OUT"; exit 2; }
fi
. "$(dirname "$0")/lib/rig.sh"
fails=0
ge1() { [ "${1:-0}" -ge 1 ] 2>/dev/null && echo yes || echo no; }
MARK="OCL-$LABEL-$$"
KF=/root/oblclaim.$LABEL.kmsg

# every node: this tree's build, the switches this lap needs, mounted, and the
# heartbeat slot it claimed (the roles follow the slots, not the node list)
declare -A SLOT
for n in $N1 $N2 $N3; do
    value_now_into info "$n" 20 "$OUT/info_$n.txt" '^INFO ' "the build, switches and slot on $n" \
        "echo INFO sv=\$(cat /sys/module/mxfs/srcversion) m=\$(grep -c ' $MNT mxfs ' /proc/mounts) hold=\$(test -w $P/dbg_efd_hold_ms && echo 1 || echo 0) claim=\$(test -w $P/obl_claim && echo 1 || echo 0) other=\$(test -w $P/dbg_obl_refill_takes_other && echo 1 || echo 0) pfail=\$(test -w $P/dbg_obl_prog_fail_after && echo 1 || echo 0) comp=\$(cat $P/obl_complete_enable 2>/dev/null) prog=\$(cat $P/obl_progress_enable 2>/dev/null) slot=\$(dmesg | grep -ao 'claimed heartbeat slot [0-9]*' | tail -1 | awk '{print \$NF}')"
    echo "  $info ($n)"
    [[ "$info" == *"sv=$SV "* ]] || { echo "RESULT: ABORT label=$LABEL arm=$ARM stage=build ($n srcversion is not the tree's $SV) evidence=$OUT"; exit 2; }
    [[ "$info" == *"m=1 hold=1 claim=1 other=1 pfail=1 comp=1 prog=1 "* ]] || { echo "RESULT: ABORT label=$LABEL arm=$ARM stage=switches ($n: not mounted, or a switch is missing or off) evidence=$OUT"; exit 2; }
    s=$(echo "$info" | grep -ao 'slot=[0-9]*' | cut -d= -f2)
    [ -n "$s" ] || { echo "RESULT: ABORT label=$LABEL arm=$ARM stage=slot ($n logged no slot claim) evidence=$OUT"; exit 2; }
    SLOT[$n]=$s
done
read -r V1 V2 C <<< "$(for n in $N1 $N2 $N3; do echo "${SLOT[$n]} $n"; done | sort -n | awk '{printf "%s ", $2}')"
echo "  INFO roles by slot: V1=$V1 (slot ${SLOT[$V1]}) V2=$V2 (slot ${SLOT[$V2]}) C=$C (slot ${SLOT[$C]})"
mxfs_dev_resolve "$C"; MXFS_DEV=$MXFS_DEV_RESOLVED
# each node's kernel log followed into a file from the mark.  Followers an
# earlier lap of this harness left (a destroyed VM's survive on its disk) go
# first.
for n in $V1 $V2 $C; do rs 15 "$n" "for p in /root/oblclaim.*.kmsg.pid; do [ -f \"\$p\" ] && kill \$(cat \"\$p\") 2>/dev/null; done; rm -f /root/oblclaim.*.kmsg /root/oblclaim.*.kmsg.pid" > /dev/null 2>&1; done
for n in $V1 $V2 $C; do kmsg_follow_start "$n" "$MARK" "$KF"; done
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
restore() {
    rs 15 "$C" "echo 1 > $P/obl_claim; echo 0 > $P/dbg_obl_prog_fail_after; echo 0 > $P/dbg_obl_refill_takes_other" > /dev/null 2>&1
    # the followers are duplicates of what the windows already copied here:
    # stopped and deleted, never left to fill the node's root.  V1's and V2's
    # copies are on destroyed VMs' disks; the next lap's start removes them.
    rs 15 "$C" "kill \$(cat $KF.pid 2>/dev/null) 2>/dev/null; rm -f $KF $KF.pid" > /dev/null 2>&1
}
trap restore EXIT

# ── 0. the custodian's switches
CLAIM=$([ "$ARM" = fix ] && echo 1 || echo 0)
value_now_into armc "$C" 15 "$OUT/arm_C.txt" '^ARMED ' "the custodian's switches on $C" \
    "echo $CLAIM > $P/obl_claim && echo 1 > $P/dbg_obl_prog_fail_after && echo 1 > $P/dbg_obl_refill_takes_other && echo ARMED claim=\$(cat $P/obl_claim) pfail=\$(cat $P/dbg_obl_prog_fail_after) other=\$(cat $P/dbg_obl_refill_takes_other)"
echo "  C $armc"
ck "C's claim switch is the arm's ($ARM)" "$(echo "$armc" | grep -ao 'claim=[0-9]*')" "claim=$CLAIM"
ck "C's entry-0 record failure and the other-case take are armed" "$(echo "$armc" | grep -ao 'pfail=[0-9]* other=[0-9]*')" "pfail=1 other=1"

# ── 1. V1's fragmented files in two directories, published to V2 and C
DIR1=$MNT/.oblclaim_${LABEL}_a; DIR2=$MNT/.oblclaim_${LABEL}_b
measure "$V1" 120 "$OUT/build.txt" '^ok ino=[0-9]+ [0-9]+$' "the victims' fragmented files on $V1" "mkdir -p $DIR1 $DIR2 && python3 - <<'EOF'
import os
out=[]
for d in ('$DIR1', '$DIR2'):
    for f in range(8):
        fd=os.open(os.path.join(d,'frag%d'%f), os.O_CREAT|os.O_WRONLY|os.O_TRUNC, 0o644)
        for i in range(4096):
            os.pwrite(fd, b'\\xa5'*4096, i*8192)
        os.fsync(fd); os.close(fd)
    dfd=os.open(d, os.O_RDONLY); os.fsync(dfd); os.close(dfd)
    out.append(str(os.stat(d).st_ino))
print('ok ino=%s'%' '.join(out))
EOF"
for n in $V2 $C; do
    value_now_into rd "$n" 60 "$OUT/pub_$n.txt" '^READ [0-9]+$' "the read of V1's files on $n" \
        "echo READ \$(for f in $DIR1/frag* $DIR2/frag*; do head -c 4096 \$f | wc -c; done | grep -c 4096)"
    ck "$n read all 16 of V1's files (published before the removals)" "$rd" "READ 16"
done
[ $fails = 0 ] || { echo "RESULT: ABORT label=$LABEL arm=$ARM stage=publish evidence=$OUT"; exit 2; }

# ── 2. two slices with open EFIs in V1's AG: V1 removes the first directory,
#       V2 the second, each inside an EFD hold; both destroyed inside them
for n in $V1 $V2; do
    value_now_into vh "$n" 15 "$OUT/vhold_$n.txt" '^HOLD [0-9]+$' "the EFD hold on $n" "echo 60000 > $P/dbg_efd_hold_ms && echo HOLD \$(cat $P/dbg_efd_hold_ms)"
done
rs 15 "$V1" "setsid nohup sh -c 'for f in $DIR1/frag*; do rm -f \$f & done; wait' >/dev/null 2>&1 < /dev/null & echo started" | grep -q started || { echo "RESULT: ABORT label=$LABEL arm=$ARM stage=unlink-v1 evidence=$OUT"; exit 2; }
waitf t "$V1" 30 "P-EFD-HOLD start"
[ "$t" != timeout ] || { echo "RESULT: ABORT label=$LABEL arm=$ARM stage=hold-v1 (no P-EFD-HOLD on $V1) evidence=$OUT"; exit 2; }
rs 15 "$V2" "setsid nohup sh -c 'for f in $DIR2/frag*; do rm -f \$f & done; wait' >/dev/null 2>&1 < /dev/null & echo started" | grep -q started || { echo "RESULT: ABORT label=$LABEL arm=$ARM stage=unlink-v2 evidence=$OUT"; exit 2; }
waitf t "$V2" 30 "P-EFD-HOLD start"
[ "$t" != timeout ] || { echo "RESULT: ABORT label=$LABEL arm=$ARM stage=hold-v2 (no P-EFD-HOLD on $V2) evidence=$OUT"; exit 2; }
win "$OUT/kmsg_${V1}_prekill.txt" "$V1"
win "$OUT/kmsg_${V2}_prekill.txt" "$V2"
$VIRSH destroy "$V1" > /dev/null 2>&1; r1=$?
$VIRSH destroy "$V2" > /dev/null 2>&1; r2=$?
echo "  INFO virsh destroy $V1 rc=$r1, $V2 rc=$r2 at +$(el)s (both inside their EFD holds)"

# ── 3. C replays both slices and owns two OPEN cases
S1=${SLOT[$V1]}; S2=${SLOT[$V2]}
for s in $S1 $S2; do
    waitf t "$C" 200 "P226-FR-INTENTS-RECOVERABLE slot $s"
    [ "$t" != timeout ] || { win "$OUT/kmsg_${C}_norecov_$s.txt" "$C"; echo "RESULT: ABORT label=$LABEL arm=$ARM stage=open-case (no OPEN case for slot $s on $C) evidence=$OUT"; exit 2; }
done
win "$OUT/kmsg_${C}_open.txt" "$C"
m1=$(grep -a "P-OBL-OPEN slot=$S1 " "$OUT/kmsg_${C}_open.txt" | head -1 | grep -ao 'ag_mask=0x[0-9a-f]*' | cut -d= -f2)
m2=$(grep -a "P-OBL-OPEN slot=$S2 " "$OUT/kmsg_${C}_open.txt" | head -1 | grep -ao 'ag_mask=0x[0-9a-f]*' | cut -d= -f2)
echo "  MEASURED OPEN cases on $C: slot $S1 ag_mask=${m1:-?}, slot $S2 ag_mask=${m2:-?} (+$(el)s)"
[ -n "$m1" ] && [ -n "$m2" ] && [ $(( m1 & m2 )) != 0 ] || { echo "RESULT: ABORT label=$LABEL arm=$ARM stage=overlap (the two cases share no AG: ${m1:-?} / ${m2:-?}) evidence=$OUT"; exit 2; }

# ── 4. case A's entry 0 freed and unrecorded
waitf t "$C" 150 "P-OBL-DBG-PROG-FAIL slot="
[ "$t" != timeout ] || { win "$OUT/kmsg_${C}_noprogfail.txt" "$C"; echo "RESULT: ABORT label=$LABEL arm=$ARM stage=prog-fail (no case reached entry 0's record) evidence=$OUT"; exit 2; }
win "$OUT/kmsg_${C}_progfail.txt" "$C"
pf=$(grep -a 'P-OBL-DBG-PROG-FAIL slot=' "$OUT/kmsg_${C}_progfail.txt" | head -1)
A=$(echo "$pf" | grep -ao 'slot=[0-9]*' | cut -d= -f2)
xag=$(echo "$pf" | grep -ao 'agno=[0-9]*' | cut -d= -f2); xbno=$(echo "$pf" | grep -ao 'agbno=[0-9]*' | cut -d= -f2)
B=$([ "$A" = "$S1" ] && echo "$S2" || echo "$S1")
echo "  MEASURED case A (the failed record) slot=$A entry 0 X=${xag:-?}/${xbno:-?}; case B slot=$B"
[ -n "$A" ] && [ -n "$xag" ] && [ -n "$xbno" ] || { echo "RESULT: ABORT label=$LABEL arm=$ARM stage=entry0 evidence=$OUT"; exit 2; }

# ── 5. both cases complete
for s in $A $B; do
    waitf t "$C" 150 "P-OBL-COMPLETE slot=$s "
    ck "case slot $s completed (P-OBL-COMPLETE)" "$([ "$t" != timeout ] && echo yes || echo no)" "yes"
done
measure "$C" 15 "$OUT/switch_after.txt" '^SWITCH ' "the other-case take switch on $C after the cases" "echo SWITCH other=\$(cat $P/dbg_obl_refill_takes_other) pfail=\$(cat $P/dbg_obl_prog_fail_after) claim=\$(cat $P/obl_claim)"
win "$OUT/kmsg_${C}_final.txt" "$C"
grep -a 'P-OBL-CLAIM\|P-OBL-ENGINE-\|P-OBL-PROGRESS-\|P-OBL-DBG-\|P-OBL-COMPLETE\|obligation completion did not finish\|P-OBL-DEFER' "$OUT/kmsg_${C}_final.txt" | sed 's/.*\(MXFS\|mxfs\|disklock\)[: ]*/    C: /' | cut -c1-240 | head -50
take=$(grep -a "P-OBL-DBG-REFILL-TAKE-OTHER slot=$B from_slot=$A agno=$xag agbno=$xbno " "$OUT/kmsg_${C}_final.txt" | head -1)
take_rc=$(echo "$take" | grep -ao ' rc=-*[0-9]*' | head -1 | cut -d= -f2)
takes=$(grep -ac 'P-OBL-DBG-REFILL-TAKE-OTHER ' "$OUT/kmsg_${C}_final.txt")
e0=$(grep -ac "P-OBL-ENGINE-EXTENT slot=$A entry 0 agno=$xag agbno=$xbno .*EMPTY->freed" "$OUT/kmsg_${C}_final.txt")
e0full=$(grep -ac "P-OBL-ENGINE-EXTENT slot=$A entry 0 agno=$xag agbno=$xbno .*FULL->already-free" "$OUT/kmsg_${C}_final.txt")
claimA=$(grep -ac "P-OBL-CLAIM slot=$A " "$OUT/kmsg_${C}_final.txt")
waitB=$(grep -ac "P-OBL-CLAIM-WAIT slot=$B by_slot=$A " "$OUT/kmsg_${C}_final.txt")
claimB=$(grep -ac "P-OBL-CLAIM slot=$B " "$OUT/kmsg_${C}_final.txt")
sw_other=$(grep -ao 'other=[0-9]*' "$OUT/switch_after.txt" | cut -d= -f2)
echo "  MEASURED take=${take_rc:-none} takes=$takes entry0(A) EMPTY->freed x$e0 FULL x$e0full claimA=$claimA waitB=$waitB claimB=$claimB switch_after=${sw_other:-?}"
if [ "$ARM" = ctl ]; then
    if [ "${take_rc:-x}" != 0 ]; then
        echo "  RESULT obl_claim INCONCLUSIVE: case B's refill did not take X (rc=${take_rc:-none}): the control was not exposed"
        echo "RESULT: INCONCLUSIVE label=$LABEL arm=$ARM fails=$fails wall=$(el)s evidence=$OUT"
        exit 2
    fi
    ck "(control) case B's refill took A's unrecorded X (P-OBL-DBG-REFILL-TAKE-OTHER rc=0)" "$take_rc" "0"
    ck "(control) A freed X twice (entry 0 EMPTY->freed in both runs)" "$e0" "2"
else
    ck "case A claimed its AGs (P-OBL-CLAIM)" "$(ge1 "$claimA")" "yes"
    ck "case B's claim was blocked by A's (P-OBL-CLAIM-WAIT by_slot=$A)" "$(ge1 "$waitB")" "yes"
    ck "case B claimed only after (P-OBL-CLAIM)" "$(ge1 "$claimB")" "yes"
    ck "A freed X once" "$e0" "1"
    ck "A's re-run found X already free (FULL)" "$e0full" "1"
    ck "no refill took A's unrecorded X (ZERO P-OBL-DBG-REFILL-TAKE-OTHER)" "$takes" "0"
    ck "the armed take was never consumed (dbg_obl_refill_takes_other still 1)" "${sw_other:-?}" "1"
fi

# ── 6. the platter, cold
measure "$C" 60 "$OUT/umount_$C.txt" '^umount_rc=' "the unmount of $C" "timeout 45 umount $MNT; echo umount_rc=\$? mounted=\$(grep -c ' $MNT mxfs ' /proc/mounts)"
ck "$C unmounted for the cold check" "$(grep -ao 'mounted=[0-9]*' "$OUT/umount_$C.txt" | cut -d= -f2)" "0"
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
bug=$(grep -ac '\bBUG: \|Oops\|WARNING: \|Shutting down filesystem' "$OUT/kmsg_${C}_final.txt")
ck "$C: no BUG/Oops/WARNING/shutdown" "$bug" "0"
echo "=== obl_claim $LABEL arm=$ARM: fails=$fails wall=$(el)s out=$OUT -- the LUN must be re-prepared before any other test ==="
echo "RESULT: $([ "$fails" = 0 ] && echo PASS || echo FAIL) label=$LABEL arm=$ARM expect=$([ "$ARM" = ctl ] && echo double-free || echo clean) fails=$fails wall=$(el)s evidence=$OUT"
[ "$fails" = 0 ]
