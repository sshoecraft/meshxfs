#!/bin/bash
# tests/obl_noncustodian_master_lap.sh — a dead node's ledger EX on an OPEN
# obligation case's AG, held by a survivor that masters the AG's lock but is not
# the custodian (D-NONCUSTODIAN-MASTER-KEEPS-VICTIM-LEDGER-EX-SO-OPEN-CASE-AG-NEVER-GRANTED),
# on three or more nodes of the network lock manager, with no test switch but
# the victim's EFD hold.
#
# THE HAZARD.  A dead node V's slice is replayed with an OPEN obligation case.
# The custodian C retires V's grants at that milestone on the pages C masters.
# A survivor P that masters the lock of one of the case's AGs (it imported V's
# page at the remaster, or mastered it before the death) keeps V's recorded EX
# on that AG as a ledger-backed blocker, because its settled-owner oracle
# answers 'present' for an incarnation whose own slot still holds a recovery
# descriptor, and the descriptor stays until the recovery completes.  C's
# engine needs that AG's EX (the case's claim takes every AG lock of the mask;
# each free takes its AG's lock), its acquire is queued behind V at P and times
# out after 60 one-second attempts (rc=-110), and the case can never complete.
# dl_settle_obl_open=1 makes the oracle answer settled
# (why=replayed-obligation-open) for an incarnation replayed with a published
# OPEN case: P retires V's holder and grants the queue behind it.
#
# EXPOSURE.  Only a lap in which a survivor other than C masters a case AG's
# lock AND judges V's EX there measures anything: lock mastership is hashed
# over the live nodes, so with three survivors (the default group g4c) about
# two laps in three.  A lap is EXPOSED when some peer logged, for an AG of the
# case's mask with V as the owner, P-TAUTH-SETTLED-KEPT ... why=present (ctl)
# or P-TAUTH-SETTLED-RETIRE ... why=replayed-obligation-open (fix).  An
# unexposed lap is INCONCLUSIVE (exit 2), never a PASS.
#
# THE SCHEDULE.  Roles by the heartbeat slots the nodes claimed at the prep: V
# the lowest, C the next (a dead slot is replayed by the lowest live slot; the
# lap checks C's "elected" line and every peer's "not elected"), the rest
# peers.  Every node arms dl_settle_obl_open (ctl 0, fix 1); nothing else is
# changed from the prep's defaults.  V writes 8 fragmented files, every
# survivor reads them, V removes them inside an EFD hold and is destroyed in it.
#   ARM=ctl  expected, when exposed: a peer keeps V's EX on a case AG
#            (P-TAUTH-SETTLED-KEPT why=present), C's acquire of it times out
#            (P-OBL-CLAIM-FAIL rc=-110, or P-OBL-ENGINE-EXTENT-FAIL rc=-110),
#            the case does not complete.  The lap then sets
#            dl_settle_obl_open=1 on every survivor and nothing else: the peer
#            retires V's holder (why=replayed-obligation-open) and the case
#            completes.
#   ARM=fix  expected, when exposed: the peer retires V's EX
#            (P-TAUTH-SETTLED-RETIRE why=replayed-obligation-open), C never
#            meets an rc=-110 acquire, and the case completes within 30 s of
#            its OPEN (data/release_policy.json: a survivor allocation in a
#            frozen AG waits on the case, so a case open longer than that
#            stalls it past the limit).
# Both arms end with every survivor unmounted and a cold chk_mxfs -n on C,
# which must be clean.
#
# Derived time budget: prep (run.sh's own prep_cluster budget, 300 s, which
# includes host lock and VM boot waits; ~40 s measured for four nodes without
# them) + V's build and the reads ~15 s + the hold <=30 s + death detection and
# the election <=110 s (the 2-node lap's bound) + fence, replay and the OPEN
# <=90 s + the outcome <=110 s (ctl: the first timeout, 62 s measured in
# ofpc3b; fix: the case, <=30 s) + ctl's completion after the switch <=150 s
# (the acquire loop's remainder, a 30 s worker retry, the claim, the proof, the
# engine) + up to three unmounts (<=60 s each) + the cold check (<=200 s) +
# captures ~30 s => ~1195 s worst case; caller bound 1200 s (the prep's own
# 300 s budget is part of it).  A timeout IS a failure.
#
# Usage: ARM=ctl|fix [PREP=1] tests/obl_noncustodian_master_lap.sh <label> [group=g4c]
# Exit 0 = the arm's expectation met, 1 = not met, 2 = ABORT or INCONCLUSIVE.
set -u
LABEL=${1:?label}; GROUP=${2:-g4c}
ARM=${ARM:-}
case "$ARM" in ctl|fix) ;; *) echo "ABORT: ARM must be ctl or fix (got '$ARM')"; exit 2 ;; esac
PREP=${PREP:-1}
cd "$(dirname "$0")/.." || exit 2
SSH=tools/mxfs_sshpass.sh
VIRSH="sudo virsh -c qemu:///system"
MNT=${MXFS_MNT:-/mnt/shared}
P=/sys/module/mxfs/parameters
read -r -a NODES <<< "$(tools/mxfs_lab.sh group "$GROUP")"
NN=${#NODES[@]}
[ "$NN" -ge 3 ] || { echo "ABORT: group $GROUP has fewer than three nodes"; exit 2; }
CFG=$NN/net/mesh/direct
# a pool rig's LUN is found by the node set it is bound to (tests/lib/rig.sh
# mxfs_pool_field): the group's whole membership, as its prep binds it
export MXFS_NODE_LIST="$(echo "${NODES[*]}" | tr -s ' ' ',')"
. "$(dirname "$0")/lib/runlock.sh"
vmhold_take "obl_noncust $LABEL" "${NODES[@]}" || { echo "ABORT: could not hold the VMs ${NODES[*]}"; exit 2; }
( setsid tools/vm_pool.sh release --after $$ "${NODES[@]}" </dev/null >/dev/null 2>&1 & )
OUT=/mxfs/evidence/$(date -u +%Y%m%dT%H%M%SZ)_oblnoncust_$LABEL
mkdir -p "$OUT"
t0=$(date +%s); el() { echo $(( $(date +%s) - t0 )); }
SV=$(modinfo -F srcversion mxfs.ko 2>/dev/null)
echo "=== obl_noncustodian_master label=$LABEL arm=$ARM group=$GROUP config=$CFG nodes=${NODES[*]} sv=$SV out=$OUT $(date -u +%FT%TZ) ==="
if [ "$PREP" = 1 ]; then
    # No outer timeout: run.sh grades prep_cluster against its own budget.
    MXFS_FORCE_PREP=1 ./run.sh "$CFG" --group "$GROUP" prep_cluster > "$OUT/prep.log" 2>&1; prc=$?
    echo "  MEASURED prep: rc=$prc $(grep -a 'prep_cluster OK' "$OUT/prep.log" | tail -1 | cut -c1-160)"
    [ "$prc" = 0 ] && grep -aq 'prep_cluster OK' "$OUT/prep.log" || { echo "RESULT: ABORT label=$LABEL arm=$ARM stage=prep rc=$prc evidence=$OUT"; exit 2; }
fi
. "$(dirname "$0")/lib/rig.sh"
fails=0
ge1() { [ "${1:-0}" -ge 1 ] 2>/dev/null && echo yes || echo no; }
# the kernel timestamp (seconds) of a dmesg line
kts() { echo "$1" | grep -ao '^\[ *[0-9]*\.[0-9]*\]' | tr -dc '0-9.'; }
MARK="ONC-$LABEL-$$"
KF=/root/oblnoncust.$LABEL.kmsg
SURV=(); PEERS=()

# every node: this tree's build, mounted, the defaults this lap relies on (no
# test switch armed but what it arms itself), and the heartbeat slot it claimed
declare -A SLOT
for n in "${NODES[@]}"; do
    value_now_into info "$n" 20 "$OUT/info_$n.txt" '^INFO ' "the build, switches and slot on $n" \
        "echo INFO sv=\$(cat /sys/module/mxfs/srcversion) m=\$(grep -c ' $MNT mxfs ' /proc/mounts) hold=\$(test -w $P/dbg_efd_hold_ms && echo 1 || echo 0) settle=\$(test -w $P/dl_settle_obl_open && echo 1 || echo 0) comp=\$(cat $P/obl_complete_enable 2>/dev/null) prog=\$(cat $P/obl_progress_enable 2>/dev/null) claim=\$(cat $P/obl_claim 2>/dev/null) proof=\$(cat $P/obl_freeze_proof 2>/dev/null) vdrop=\$(cat $P/dl_obl_view_drop 2>/dev/null) sup=\$(cat $P/dbg_obl_observe_suppress 2>/dev/null) pfail=\$(cat $P/dbg_obl_prog_fail_after 2>/dev/null) slot=\$(dmesg | grep -ao 'claimed heartbeat slot [0-9]*' | tail -1 | awk '{print \$NF}')"
    echo "  $info ($n)"
    [[ "$info" == *"sv=$SV "* ]] || { echo "RESULT: ABORT label=$LABEL arm=$ARM stage=build ($n srcversion is not the tree's $SV) evidence=$OUT"; exit 2; }
    [[ "$info" == *"m=1 hold=1 settle=1 comp=1 prog=1 claim=1 proof=1 vdrop=1 sup=0 pfail=0 "* ]] || { echo "RESULT: ABORT label=$LABEL arm=$ARM stage=switches ($n: not mounted, a switch missing, or a default changed) evidence=$OUT"; exit 2; }
    s=$(echo "$info" | grep -ao 'slot=[0-9]*' | cut -d= -f2)
    [ -n "$s" ] || { echo "RESULT: ABORT label=$LABEL arm=$ARM stage=slot ($n logged no slot claim) evidence=$OUT"; exit 2; }
    SLOT[$n]=$s
done
read -r -a ORDER <<< "$(for n in "${NODES[@]}"; do echo "${SLOT[$n]} $n"; done | sort -n | awk '{printf "%s ", $2}')"
V=${ORDER[0]}; C=${ORDER[1]}; PEERS=("${ORDER[@]:2}"); SURV=("$C" "${PEERS[@]}")
echo "  INFO roles by slot: V=$V (slot ${SLOT[$V]}) C=$C (slot ${SLOT[$C]}) peers=${PEERS[*]}"
mxfs_dev_resolve "$C"; MXFS_DEV=$MXFS_DEV_RESOLVED
# each node's kernel log followed into a file from the mark.  Followers an
# earlier lap of this harness left (a destroyed VM's survive on its disk) go
# first.
for n in "${NODES[@]}"; do rs 15 "$n" "for p in /root/oblnoncust.*.kmsg.pid; do [ -f \"\$p\" ] && kill \$(cat \"\$p\") 2>/dev/null; done; rm -f /root/oblnoncust.*.kmsg /root/oblnoncust.*.kmsg.pid" > /dev/null 2>&1; done
for n in "${NODES[@]}"; do kmsg_follow_start "$n" "$MARK" "$KF"; done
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
    for n in "${SURV[@]}"; do
        rs 15 "$n" "echo 1 > $P/dl_settle_obl_open; kill \$(cat $KF.pid 2>/dev/null) 2>/dev/null; rm -f $KF $KF.pid" > /dev/null 2>&1
    done
}
trap restore EXIT

# ── 0. the settled answer for a replayed OPEN case: off (ctl) or on (fix), on
#       every node
SETTLE=$([ "$ARM" = fix ] && echo 1 || echo 0)
for n in "${NODES[@]}"; do
    value_now_into arm "$n" 15 "$OUT/arm_$n.txt" '^ARMED ' "dl_settle_obl_open on $n" \
        "echo $SETTLE > $P/dl_settle_obl_open && echo ARMED settle=\$(cat $P/dl_settle_obl_open)"
    ck "$n's dl_settle_obl_open is the arm's ($ARM)" "$arm" "ARMED settle=$SETTLE"
done

# ── 1. V's fragmented files, published to every survivor
DIR=$MNT/.oblnoncust_$LABEL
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
for n in "${SURV[@]}"; do
    value_now_into rd "$n" 60 "$OUT/pub_$n.txt" '^READ [0-9]+$' "the read of V's files on $n" \
        "echo READ \$(for f in $DIR/frag*; do head -c 4096 \$f | wc -c; done | grep -c 4096)"
    ck "$n read all 8 of V's files (published before the removal)" "$rd" "READ 8"
done
[ $fails = 0 ] || { echo "RESULT: ABORT label=$LABEL arm=$ARM stage=publish evidence=$OUT"; exit 2; }

# ── 2. the open EFIs: V removes the files inside an EFD hold and is destroyed in it
value_now_into vh "$V" 15 "$OUT/vhold.txt" '^HOLD [0-9]+$' "the EFD hold on $V" "echo 60000 > $P/dbg_efd_hold_ms && echo HOLD \$(cat $P/dbg_efd_hold_ms)"
rs 15 "$V" "setsid nohup sh -c 'for f in $DIR/frag*; do rm -f \$f & done; wait' >/dev/null 2>&1 < /dev/null & echo started" | grep -q started || { echo "RESULT: ABORT label=$LABEL arm=$ARM stage=unlink evidence=$OUT"; exit 2; }
waitf t "$V" 30 "P-EFD-HOLD start"
[ "$t" != timeout ] || { echo "RESULT: ABORT label=$LABEL arm=$ARM stage=hold (no P-EFD-HOLD on $V) evidence=$OUT"; exit 2; }
win "$OUT/kmsg_${V}_prekill.txt" "$V"
$VIRSH destroy "$V" > /dev/null 2>&1; echo "  INFO virsh destroy $V rc=$? at +$(el)s (inside its EFD hold, ${t}s after the removal began)"

# ── 3. the election and the OPEN case on C
waitf t "$C" 110 "elected (slot"
[ "$t" != timeout ] || { win "$OUT/kmsg_${C}_noelect.txt" "$C"; echo "RESULT: ABORT label=$LABEL arm=$ARM stage=election ($C was not elected) evidence=$OUT"; exit 2; }
win "$OUT/kmsg_${C}_elect.txt" "$C"
vline=$(grep -a 'lease expired/died' "$OUT/kmsg_${C}_elect.txt" | head -1)
vnode=$(echo "$vline" | grep -ao 'node [0-9]* (slot' | awk '{print $2}')
vslot=$(echo "$vline" | grep -ao '(slot [0-9]*' | tr -dc '0-9')
[ -n "$vslot" ] && [ -n "$vnode" ] || { echo "RESULT: ABORT label=$LABEL arm=$ARM stage=victim (no death line on $C) evidence=$OUT"; exit 2; }
[ "$vslot" = "${SLOT[$V]}" ] || { echo "RESULT: ABORT label=$LABEL arm=$ARM stage=victim ($C replays slot $vslot, V claimed ${SLOT[$V]}) evidence=$OUT"; exit 2; }
for n in "${PEERS[@]}"; do
    waitf t "$n" 30 "not elected for dead-slice replay"
    [ "$t" != timeout ] || { echo "RESULT: ABORT label=$LABEL arm=$ARM stage=election ($n did not defer to $C) evidence=$OUT"; exit 2; }
done
echo "  INFO V node=$vnode slot=$vslot; $C elected, peers deferred (+$(el)s)"
waitf t "$C" 90 "P-OBL-OPEN slot=$vslot "
[ "$t" != timeout ] || { win "$OUT/kmsg_${C}_noopen.txt" "$C"; echo "RESULT: ABORT label=$LABEL arm=$ARM stage=open-case (no OPEN obligation case on $C) evidence=$OUT"; exit 2; }
win "$OUT/kmsg_${C}_open.txt" "$C"
oline=$(grep -a "P-OBL-OPEN slot=$vslot " "$OUT/kmsg_${C}_open.txt" | head -1)
mask=$(echo "$oline" | grep -ao 'ag_mask=0x[0-9a-f]*' | cut -d= -f2)
ocount=$(echo "$oline" | grep -ao 'count=[0-9]*' | cut -d= -f2)
open_ts=$(kts "$oline")
[ -n "$mask" ] && [ -n "$open_ts" ] || { echo "RESULT: ABORT label=$LABEL arm=$ARM stage=open-line evidence=$OUT"; exit 2; }
AGS=(); for a in $(seq 0 63); do [ $(( (mask >> a) & 1 )) = 1 ] && AGS+=("$a"); done
echo "  MEASURED OPEN case on $C: slot=$vslot count=$ocount ag_mask=$mask (AGs ${AGS[*]}) at ${open_ts}s (+$(el)s)"

# ── 4. the outcome on C: the case completes, or an acquire of a case AG times out
OUTPAT="P-OBL-COMPLETE slot=$vslot \|P-OBL-CLAIM-FAIL slot=$vslot rc=-110\|P-OBL-ENGINE-EXTENT-FAIL slot=$vslot .* rc=-110"
waitf t "$C" 110 "$OUTPAT"
win "$OUT/kmsg_${C}_outcome.txt" "$C"
done1=$(grep -ac "P-OBL-COMPLETE slot=$vslot " "$OUT/kmsg_${C}_outcome.txt")
to1=$(grep -ac "P-OBL-CLAIM-FAIL slot=$vslot rc=-110\|P-OBL-ENGINE-EXTENT-FAIL slot=$vslot .* rc=-110" "$OUT/kmsg_${C}_outcome.txt")
echo "  MEASURED outcome on $C after the OPEN: completed=$done1 acquire_timeouts=$to1 (waited ${t}s)"
grep -a 'P-OBL-CLAIM\|P-OBL-FREEZE-PROOF\|P-OBL-ENGINE-\|P-OBL-COMPLETE\|P-ACQ-ATTEMPT-SLOW type=3\|obligation completion did not finish' "$OUT/kmsg_${C}_outcome.txt" | sed 's/.*\(MXFS\|mxfs\|disklock\): /    C: /' | cut -c1-240 | head -16

# ── 5. exposure: what the peers did with V's ledger EX on the case's AGs
exposed_kept=0; exposed_retire=0
for n in "${PEERS[@]}"; do
    win "$OUT/kmsg_${n}_outcome.txt" "$n"
    for a in "${AGS[@]}"; do
        k=$(grep -ac "P-TAUTH-SETTLED-KEPT .* ag=$a owner=$vnode .*why=present" "$OUT/kmsg_${n}_outcome.txt")
        r=$(grep -ac "P-TAUTH-SETTLED-RETIRE .* ag=$a owner=$vnode .*why=replayed-obligation-open" "$OUT/kmsg_${n}_outcome.txt")
        [ "$k" -ge 1 ] && exposed_kept=$((exposed_kept + 1))
        [ "$r" -ge 1 ] && exposed_retire=$((exposed_retire + 1))
        [ "$k" -ge 1 ] || [ "$r" -ge 1 ] && echo "  MEASURED peer $n judged V's EX on case AG $a: kept(why=present) x$k, retired(why=replayed-obligation-open) x$r"
    done
    ck "peer $n installed the case's freeze (P-OBLF-INSTALL slot=$vslot)" "$(ge1 "$(grep -ac "P-OBLF-INSTALL slot=$vslot" "$OUT/kmsg_${n}_outcome.txt")")" "yes"
done
echo "  MEASURED exposure: peer-AG pairs kept=$exposed_kept retired=$exposed_retire"

verdict=""
if [ "$ARM" = ctl ]; then
    if [ "$exposed_kept" = 0 ]; then
        verdict=INCONCLUSIVE
        echo "  RESULT noncustodian INCONCLUSIVE: no peer kept V's EX on a case AG (C mastered every case AG's lock): the control was not exposed"
        [ "$done1" -ge 1 ] || { waitf t "$C" 150 "P-OBL-COMPLETE slot=$vslot "; ck "the unexposed case completed" "$([ "$t" != timeout ] && echo yes || echo no)" "yes"; }
    else
        ck "(control) a peer kept V's EX on a case AG and C's acquire of it timed out (rc=-110)" "$(ge1 "$to1")" "yes"
        ck "(control) the case had not completed" "$done1" "0"
        # the switch alone, on every survivor
        for n in "${SURV[@]}"; do
            value_now_into flip "$n" 15 "$OUT/flip_$n.txt" '^FLIPPED ' "dl_settle_obl_open=1 on $n" \
                "echo 1 > $P/dl_settle_obl_open && echo FLIPPED settle=\$(cat $P/dl_settle_obl_open)"
        done
        echo "  INFO dl_settle_obl_open=1 on every survivor at +$(el)s"
        waitf t "$C" 150 "P-OBL-COMPLETE slot=$vslot "
        ck "(control) once the settled answer is on, the case completes" "$([ "$t" != timeout ] && echo yes || echo no)" "yes"
        retire_after=0
        for n in "${PEERS[@]}"; do
            win "$OUT/kmsg_${n}_after.txt" "$n"
            for a in "${AGS[@]}"; do
                retire_after=$((retire_after + $(grep -ac "P-TAUTH-SETTLED-RETIRE .* ag=$a owner=$vnode .*why=replayed-obligation-open" "$OUT/kmsg_${n}_after.txt")))
            done
        done
        ck "(control) after the switch a peer retired V's EX (why=replayed-obligation-open)" "$(ge1 "$retire_after")" "yes"
    fi
else
    # an acquire timeout on a case AG is the defect whoever masters the AG:
    # graded, never INCONCLUSIVE
    if [ "$exposed_retire" = 0 ] && [ "$to1" = 0 ]; then
        verdict=INCONCLUSIVE
        echo "  RESULT noncustodian INCONCLUSIVE: no peer judged V's EX on a case AG (C mastered every case AG's lock): the fix was not exposed"
        [ "$done1" -ge 1 ] || { waitf t "$C" 150 "P-OBL-COMPLETE slot=$vslot "; ck "the unexposed case completed" "$([ "$t" != timeout ] && echo yes || echo no)" "yes"; }
    else
        ck "the case completed" "$(ge1 "$done1")" "yes"
        ck "C met no acquire timeout on a case AG (ZERO rc=-110)" "$to1" "0"
        cline=$(grep -a "P-OBL-COMPLETE slot=$vslot " "$OUT/kmsg_${C}_outcome.txt" | head -1)
        c_ts=$(kts "$cline")
        dt=$(awk -v a="${open_ts:-0}" -v b="${c_ts:-0}" 'BEGIN { printf "%d", (b - a) * 1000 }')
        echo "  MEASURED OPEN -> COMPLETE on $C: ${dt} ms"
        ck "the case completed within 30 s of its OPEN" "$([ -n "$c_ts" ] && [ "$dt" -le 30000 ] && echo yes || echo no)" "yes"
    fi
fi

# ── 6. the platter, cold: every survivor unmounted, chk_mxfs -n on C
win "$OUT/kmsg_${C}_final.txt" "$C"
for n in "${SURV[@]}"; do
    measure "$n" 60 "$OUT/umount_$n.txt" '^umount_rc=' "the unmount of $n" "timeout 45 umount $MNT; echo umount_rc=\$? mounted=\$(grep -c ' $MNT mxfs ' /proc/mounts)"
    ck "$n unmounted for the cold check" "$(grep -ao 'mounted=[0-9]*' "$OUT/umount_$n.txt" | cut -d= -f2)" "0"
done
measure "$C" 200 "$OUT/chk_cold.txt" '^chk_rc=' "the cold chk_mxfs -n on $C" "timeout 170 /src/mxfs/tools/chk_mxfs -n $MXFS_DEV > /tmp/chk_cold_$LABEL.txt 2>&1; echo chk_rc=\$?; grep -a 'AGFL aliasing\|ERROR' /tmp/chk_cold_$LABEL.txt | head -24; tail -3 /tmp/chk_cold_$LABEL.txt"
sed 's/^/    /' "$OUT/chk_cold.txt" | head -30
ck "chk_mxfs -n is clean (rc=0)" "$(grep -ao '^chk_rc=[0-9]*' "$OUT/chk_cold.txt" | cut -d= -f2)" "0"
for n in "${SURV[@]}"; do
    f=$OUT/kmsg_${n}_outcome.txt; [ "$n" = "$C" ] && f=$OUT/kmsg_${C}_final.txt
    ck "$n: no BUG/Oops/WARNING/shutdown" "$(grep -ac '\bBUG: \|Oops\|WARNING: \|Shutting down filesystem' "$f")" "0"
done
echo "=== obl_noncustodian_master $LABEL arm=$ARM: fails=$fails wall=$(el)s out=$OUT -- the LUN must be re-prepared before any other test ==="
if [ "$fails" != 0 ]; then
    echo "RESULT: FAIL label=$LABEL arm=$ARM expect=$([ "$ARM" = ctl ] && echo stall || echo complete) fails=$fails wall=$(el)s evidence=$OUT"; exit 1
fi
if [ "$verdict" = INCONCLUSIVE ]; then
    echo "RESULT: INCONCLUSIVE label=$LABEL arm=$ARM fails=0 wall=$(el)s evidence=$OUT"; exit 2
fi
echo "RESULT: PASS label=$LABEL arm=$ARM expect=$([ "$ARM" = ctl ] && echo stall || echo complete) fails=0 wall=$(el)s evidence=$OUT"
