#!/bin/bash
# tests/dead_slot_remon_lap.sh — a slot declared dead re-armed from its
# occupant's unchanged image holds the survivor out of the bootstrap role
# (D-DEAD-SLOT-REMONITORED-FROM-STALE-RECORD-BLOCKS-BOOTSTRAP-TAKEOVER, switch
# dl_automon_dead_skip) on three nodes of the network lock manager.
#
# THE HAZARD.  When two members die together, the custodian's heartbeat
# monitor sees the second victim's slot still carrying its last ACTIVE image
# (its recovery guard is written seconds later, after the first victim's), and
# the auto-monitor re-arms the slot from it (P-EVICT-AUTOMON).  The slot is
# then "monitored, not live, recovery not resolved", so the custodian refuses
# the bootstrap role (P-BOOTSTRAP-NOT-READY lower_slot=<victim>) until that
# recovery completes, and nobody takes over a page a victim owned
# (P960-PARK-NOT-TRANSITION ... bn=0): every request on one parks.  A recovery
# with an OPEN obligation case completes only when the case does, so a case
# needing a lock whose page the victim owned never completes (lap oclc3).
#
# THE SCHEDULE (tests/obl_claim_lap.sh's double death, with no test switch
# but the victims' EFD holds).  Roles by claimed slot: V1 the lowest, V2 the
# next, C the third.  V1 writes 16 fragmented files in two directories, V2 and
# C read them; V1 removes the first directory's and V2 the second's inside an
# EFD hold, and both are destroyed inside their holds.  C replays both slices
# and owns two OPEN cases.  C's dl_automon_dead_skip is the arm's.
#   ARM=ctl  0: the second victim's slot is re-armed after its death
#            (P-EVICT-AUTOMON for a victim slot after the deaths) and C
#            refuses the bootstrap role over it (P-BOOTSTRAP-NOT-READY naming
#            a victim slot): the record's failure.  Whether the cases complete
#            is recorded: they cannot when a case AG's page was the re-armed
#            victim's (about one formation in three).
#   ARM=fix  1: P-AUTOMON-DEAD-SKIP for a victim slot (the stale image was
#            seen and passed over: the exposure), no P-EVICT-AUTOMON and no
#            P-BOOTSTRAP-NOT-READY naming a victim slot after the deaths, no
#            P960-PARK-NOT-TRANSITION and no 60-retry lock failure on C after
#            them, both cases complete within 30 s of their OPEN, and a clean
#            cold chk_mxfs -n.
#
# Derived time budget: prep (run.sh's own prep_cluster budget, 300 s, which
# includes host lock and VM boot waits; ~35 s measured for three nodes without
# them) + V1's build and the reads ~20 s + both holds <=30 s + death detection
# and the elections <=110 s + fences and two slice replays ~50 s + the cases
# (<=120 s: the control may never complete them) + the unmount (<=45 s) + the
# cold check (170 s) + captures ~40 s => ~885 s worst case with no lock or boot
# waits; caller bound 960 s.  A timeout IS a failure.
#
# Usage: ARM=ctl|fix [PREP=1] tests/dead_slot_remon_lap.sh <label> [group=g3b]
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
export MXFS_NODE_LIST="$(tools/mxfs_lab.sh group "$GROUP" | tr -s ' ' ',')"
. "$(dirname "$0")/lib/runlock.sh"
vmhold_take "dead_slot_remon $LABEL" "$N1" "$N2" "$N3" || { echo "ABORT: could not hold the VMs $N1 $N2 $N3"; exit 2; }
( setsid tools/vm_pool.sh release --after $$ "$N1" "$N2" "$N3" </dev/null >/dev/null 2>&1 & )
OUT=/mxfs/evidence/$(date -u +%Y%m%dT%H%M%SZ)_deadremon_$LABEL
mkdir -p "$OUT"
t0=$(date +%s); el() { echo $(( $(date +%s) - t0 )); }
SV=$(modinfo -F srcversion mxfs.ko 2>/dev/null)
echo "=== dead_slot_remon label=$LABEL arm=$ARM group=$GROUP nodes=$N1,$N2,$N3 sv=$SV out=$OUT $(date -u +%FT%TZ) ==="
if [ "$PREP" = 1 ]; then
    # No outer timeout: run.sh grades prep_cluster against its own budget.
    MXFS_FORCE_PREP=1 ./run.sh 3/net/mesh/direct --group "$GROUP" prep_cluster > "$OUT/prep.log" 2>&1; prc=$?
    echo "  MEASURED prep: rc=$prc $(grep -a 'prep_cluster OK' "$OUT/prep.log" | tail -1 | cut -c1-160)"
    [ "$prc" = 0 ] && grep -aq 'prep_cluster OK' "$OUT/prep.log" || { echo "RESULT: ABORT label=$LABEL arm=$ARM stage=prep rc=$prc evidence=$OUT"; exit 2; }
fi
. "$(dirname "$0")/lib/rig.sh"
fails=0
ge1() { [ "${1:-0}" -ge 1 ] 2>/dev/null && echo yes || echo no; }
MARK="DSR-$LABEL-$$"
KF=/root/deadremon.$LABEL.kmsg

declare -A SLOT
for n in $N1 $N2 $N3; do
    value_now_into info "$n" 20 "$OUT/info_$n.txt" '^INFO ' "the build, switches and slot on $n" \
        "echo INFO sv=\$(cat /sys/module/mxfs/srcversion) m=\$(grep -c ' $MNT mxfs ' /proc/mounts) hold=\$(test -w $P/dbg_efd_hold_ms && echo 1 || echo 0) skip=\$(cat $P/dl_automon_dead_skip 2>/dev/null) claim=\$(cat $P/obl_claim 2>/dev/null) comp=\$(cat $P/obl_complete_enable 2>/dev/null) prog=\$(cat $P/obl_progress_enable 2>/dev/null) slot=\$(dmesg | grep -ao 'claimed heartbeat slot [0-9]*' | tail -1 | awk '{print \$NF}')"
    echo "  $info ($n)"
    [[ "$info" == *"sv=$SV "* ]] || { echo "RESULT: ABORT label=$LABEL arm=$ARM stage=build ($n srcversion is not the tree's $SV) evidence=$OUT"; exit 2; }
    [[ "$info" == *"m=1 hold=1 skip=1 claim=1 comp=1 prog=1 "* ]] || { echo "RESULT: ABORT label=$LABEL arm=$ARM stage=switches ($n: not mounted, a switch missing, or a default changed) evidence=$OUT"; exit 2; }
    s=$(echo "$info" | grep -ao 'slot=[0-9]*' | cut -d= -f2)
    [ -n "$s" ] || { echo "RESULT: ABORT label=$LABEL arm=$ARM stage=slot ($n logged no slot claim) evidence=$OUT"; exit 2; }
    SLOT[$n]=$s
done
read -r V1 V2 C <<< "$(for n in $N1 $N2 $N3; do echo "${SLOT[$n]} $n"; done | sort -n | awk '{printf "%s ", $2}')"
S1=${SLOT[$V1]}; S2=${SLOT[$V2]}
echo "  INFO roles by slot: V1=$V1 (slot $S1) V2=$V2 (slot $S2) C=$C (slot ${SLOT[$C]})"
mxfs_dev_resolve "$C"; MXFS_DEV=$MXFS_DEV_RESOLVED
for n in $V1 $V2 $C; do rs 15 "$n" "for p in /root/deadremon.*.kmsg.pid; do [ -f \"\$p\" ] && kill \$(cat \"\$p\") 2>/dev/null; done; rm -f /root/deadremon.*.kmsg /root/deadremon.*.kmsg.pid" > /dev/null 2>&1; done
for n in $V1 $V2 $C; do kmsg_follow_start "$n" "$MARK" "$KF"; done
win() { window_into "$1" "$2" 25 "$MARK" "$KF"; }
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
    rs 15 "$C" "echo 1 > $P/dl_automon_dead_skip; kill \$(cat $KF.pid 2>/dev/null) 2>/dev/null; rm -f $KF $KF.pid" > /dev/null 2>&1
}
trap restore EXIT

# ── 0. the custodian's switch
SKIP=$([ "$ARM" = fix ] && echo 1 || echo 0)
value_now_into armc "$C" 15 "$OUT/arm_C.txt" '^ARMED ' "dl_automon_dead_skip on $C" \
    "echo $SKIP > $P/dl_automon_dead_skip && echo ARMED skip=\$(cat $P/dl_automon_dead_skip)"
ck "C's dl_automon_dead_skip is the arm's ($ARM)" "$armc" "ARMED skip=$SKIP"

# ── 1. V1's fragmented files in two directories, published to V2 and C
DIR1=$MNT/.deadremon_${LABEL}_a; DIR2=$MNT/.deadremon_${LABEL}_b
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

# ── 2. two slices with open EFIs: V1 removes the first directory, V2 the
#       second, each inside an EFD hold; both destroyed inside them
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

# ── 3. C replays both slices and owns two OPEN cases; both complete (or not)
for s in $S1 $S2; do
    waitf t "$C" 200 "P226-FR-INTENTS-RECOVERABLE slot $s"
    [ "$t" != timeout ] || { win "$OUT/kmsg_${C}_norecov_$s.txt" "$C"; echo "RESULT: ABORT label=$LABEL arm=$ARM stage=open-case (no OPEN case for slot $s on $C) evidence=$OUT"; exit 2; }
done
done_s=""
for s in $S1 $S2; do
    waitf t "$C" 120 "P-OBL-COMPLETE slot=$s "
    [ "$t" != timeout ] && done_s="$done_s $s"
done
win "$OUT/kmsg_${C}_final.txt" "$C"
F=$OUT/kmsg_${C}_final.txt
# from the FIRST death: the first victim's slot can be re-armed before the
# second death is declared, and a live slot is never logged here (it is
# already monitored), so every P-EVICT-AUTOMON of a victim slot from this line
# on is a dead slot re-armed
dl=$(grep -an 'lease expired/died' "$F" | head -1 | cut -d: -f1)
[ -n "$dl" ] || { echo "RESULT: ABORT label=$LABEL arm=$ARM stage=death (C logged no death) evidence=$OUT"; exit 2; }
tail -n +"$dl" "$F" > "$OUT/kmsg_${C}_after_deaths.txt"
A=$OUT/kmsg_${C}_after_deaths.txt
remon=$(grep -ac "P-EVICT-AUTOMON slot=\($S1\|$S2\) " "$A")
skipd=$(grep -ac "P-AUTOMON-DEAD-SKIP slot=\($S1\|$S2\) " "$A")
notready=$(grep -ac "P-BOOTSTRAP-NOT-READY lower_slot=\($S1\|$S2\) " "$A")
park=$(grep -ac 'P960-PARK-NOT-TRANSITION' "$A")
lockfail=$(grep -ac 'lock request failed after' "$A")
echo "  MEASURED after the deaths on $C: re-armed=$remon skipped=$skipd bootstrap_refused=$notready parked=$park lock_failures=$lockfail cases_completed=[${done_s# }]"
grep -a 'P-EVICT-AUTOMON\|P-AUTOMON-DEAD-SKIP\|P-OBL-OPEN slot\|P-OBL-COMPLETE\|P-TAUTH-PAGE-MINE.*takeover-ondemand' "$A" | sed 's/.*\(mxfs\|MXFS\)[^:]*: */    C: /' | cut -c1-200 | head -16
ocount=0
for s in $S1 $S2; do
    o=$(grep -a "P-OBL-OPEN slot=$s " "$A" | head -1 | grep -ao '^\[ *[0-9]*\.[0-9]*\]' | tr -dc '0-9.')
    c=$(grep -a "P-OBL-COMPLETE slot=$s " "$A" | head -1 | grep -ao '^\[ *[0-9]*\.[0-9]*\]' | tr -dc '0-9.')
    if [ -n "$o" ] && [ -n "$c" ]; then
        ms=$(awk -v a="$o" -v b="$c" 'BEGIN{printf "%d", (b - a) * 1000}')
        echo "  MEASURED case slot $s completed ${ms} ms after its OPEN"
        [ "$ms" -le 30000 ] && ocount=$((ocount + 1))
    fi
done
if [ "$ARM" = ctl ]; then
    # the re-arm needs a monitor pass to land on a victim's slot before its
    # recovery guard replaces the image: no re-arm is a control that was not
    # exposed, not one that failed to reproduce
    if [ "$remon" -lt 1 ]; then
        echo "  RESULT dead_slot_remon INCONCLUSIVE: no victim slot was re-armed after the deaths (P-EVICT-AUTOMON 0): the control was not exposed"
        echo "RESULT: INCONCLUSIVE label=$LABEL arm=$ARM fails=$fails wall=$(el)s evidence=$OUT"
        exit 2
    fi
    echo "  EXPOSED: a victim's slot was re-armed $remon time(s) after the deaths"
    ck "(control) C refused the bootstrap role over a victim slot (P-BOOTSTRAP-NOT-READY)" "$(ge1 "$notready")" "yes"
    [ "$ocount" -lt 2 ] && echo "  EXPOSED-NEVER-COMPLETES: $((2 - ocount)) case(s) not completed within 30 s of their OPEN"
else
    if [ "$skipd" -lt 1 ]; then
        echo "  RESULT dead_slot_remon INCONCLUSIVE: no monitor pass saw a victim's unchanged image after the deaths (P-AUTOMON-DEAD-SKIP 0): the fix was not exposed"
        echo "RESULT: INCONCLUSIVE label=$LABEL arm=$ARM fails=$fails wall=$(el)s evidence=$OUT"
        exit 2
    fi
    echo "  EXPOSED: C passed over a victim's unchanged image $skipd time(s)"
    ck "no victim slot re-armed after the deaths (ZERO P-EVICT-AUTOMON)" "$remon" "0"
    ck "C never refused the bootstrap role over a victim slot (ZERO P-BOOTSTRAP-NOT-READY)" "$notready" "0"
    ck "no request parked on an unreachable authority (ZERO P960-PARK-NOT-TRANSITION)" "$park" "0"
    ck "no lock request failed after its retries (ZERO)" "$lockfail" "0"
    ck "both cases completed within 30 s of their OPEN" "$ocount" "2"
fi

# ── 4. the platter, cold (graded on the fix arm; recorded on the control)
measure "$C" 60 "$OUT/umount_$C.txt" '^umount_rc=' "the unmount of $C" "timeout 45 umount $MNT; echo umount_rc=\$? mounted=\$(grep -c ' $MNT mxfs ' /proc/mounts)"
um=$(grep -ao 'mounted=[0-9]*' "$OUT/umount_$C.txt" | cut -d= -f2)
if [ "$um" = 0 ]; then
    measure "$C" 200 "$OUT/chk_cold.txt" '^chk_rc=' "the cold chk_mxfs -n on $C" "timeout 170 /src/mxfs/tools/chk_mxfs -n $MXFS_DEV > /tmp/chk_cold_$LABEL.txt 2>&1; echo chk_rc=\$?; grep -a 'AGFL aliasing\|ERROR' /tmp/chk_cold_$LABEL.txt | head -24; tail -3 /tmp/chk_cold_$LABEL.txt"
    chk_rc=$(grep -ao '^chk_rc=[0-9]*' "$OUT/chk_cold.txt" | cut -d= -f2)
    echo "  MEASURED cold chk_mxfs -n rc=${chk_rc:-none}"
else
    chk_rc=unmount-failed
    echo "  MEASURED $C did not unmount (mounted=$um): no cold check"
fi
if [ "$ARM" = fix ]; then
    ck "$C unmounted for the cold check" "$um" "0"
    ck "chk_mxfs -n is clean (rc=0)" "${chk_rc:-none}" "0"
fi
bug=$(grep -ac '\bBUG: \|Oops\|WARNING: \|Shutting down filesystem' "$F")
ck "$C: no BUG/Oops/WARNING/shutdown" "$bug" "0"
echo "=== dead_slot_remon $LABEL arm=$ARM: fails=$fails wall=$(el)s out=$OUT -- the LUN must be re-prepared before any other test ==="
echo "RESULT: $([ "$fails" = 0 ] && echo PASS || echo FAIL) label=$LABEL arm=$ARM expect=$([ "$ARM" = ctl ] && echo remonitored || echo skipped) fails=$fails wall=$(el)s evidence=$OUT"
[ "$fails" = 0 ]
