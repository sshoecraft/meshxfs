#!/bin/bash
# tests/obl_retry_stall_lap.sh — a survivor operation parked on an obligation
# case's frozen AG across the engine's retry after one failed run
# (D-OBLIGATION-RETRY-KEEPS-THE-FREEZE-30S-SO-A-SURVIVOR-OP-ON-A-CASE-AG-STALLS)
# on two nodes of the network lock manager.
#
# THE HAZARD.  While a dead node's OPEN obligation case names an AG, every
# blocking AG acquire there, on every node, waits for OBLIGATIONS_DONE
# (xfs/xfs_mxfs_ag_lock.c, P-OBLF-AG-WAIT).  When an engine run fails for any
# reason but a claim wait, the foreign-replay worker runs the case again only
# after its retry wait, with the freeze kept the whole time: an operation that
# must use a case AG is parked from the failure until the re-run completes.
# Before the fix that wait was a fixed 30 s (MXFS_REAP_RETRY_MS), so one failed
# run stalled such an operation past the 30 s a file operation may stall.
#
# THE SCHEDULE.  V (the lower heartbeat slot) writes 8 fragmented files and a
# ninth it keeps (K); W reads every one (published).  W arms obl_retry_ms (the
# arm), dbg_obl_engine_rerun_after=1 (its first engine run ends -EAGAIN after
# entry 0: one failed run) and dbg_obl_proof_hold_ms (the run holds before its
# freeze proof, with the case's freeze installed).  V removes the 8 files
# inside an EFD hold and is destroyed inside it.  W replays V's slice and owns
# one OPEN case; while its engine holds, W punches the whole of K.  K's blocks
# lie in V's AGs (each node allocates in AGs of its own), so the punch's first
# free asks for a case AG and parks on the freeze (P-OBLF-AG-WAIT
# comm=fallocate).  The lap then releases the hold: the run frees entry 0 and
# ends (P-OBL-DBG-RERUN), the worker waits, the re-run completes the case
# (P-OBL-COMPLETE), and the punch goes on.
#   ARM=ctl  obl_retry_ms=30000 (the pre-fix fixed wait): the worker logs
#            'retrying in 30000 ms', the re-run completes >= 30 s after the
#            failure, and the punch returns after P-OBL-COMPLETE, more than
#            30 s after the failure (the record's stall).
#   ARM=fix  obl_retry_ms=1000 (the default): 'retrying in 1000 ms', and both
#            the completion and the punch's return within 10 s of the failure.
# Both arms (obl_home_flush_ag=1, the default): the engine's home write drains
# only the case's AGs (P-OBL-HOMEWRITE, no P128-AILSTUCK), the punch rc=0, the
# case completed, no P-OBLF-AG-TIMEOUT, W not shut down, and after W's unmount
# (V stays destroyed) a clean cold chk_mxfs -n.
#   ARM=hfctl  obl_home_flush_ag=0 with obl_retry_ms=1000: the same-build
#            control of D-OBL-HOME-FLUSH-WAITS-FOR-AN-EMPTY-AIL-THAT-A-FREEZE-
#            PARKED-EFI-PINS.  The re-run's home write waits for W's whole AIL
#            (P-OBL-HOMEWRITE-AIL), the punch's EFI sits at the AIL head
#            (P128-AILSTUCK [0] type=0x1236, XFS_LI_EFI), the parked acquire
#            outlives the freeze budget (P-OBLF-AG-TIMEOUT), W shuts down, and
#            the case completes only after that, >= 60 s after the failure.
#            Graded on reproducing exactly that; its cold check is recorded,
#            not graded (the shutdown leaves W's journal slice unreplayed).
# EXPOSED only when the punch parked on the freeze (P-OBLF-AG-WAIT
# comm=fallocate) before the failure; otherwise the lap is INCONCLUSIVE (2).
# Every time is read on W's own kernel clock: the punch writes its start and
# its end into W's kernel log beside the engine's lines.
#
# Derived time budget: prep (run.sh's own prep_cluster budget, 300 s, which
# includes host lock and VM boot waits) + V's build and W's reads ~20 s + the
# EFD hold <=30 s + death detection and the election <=110 s + the fence and the
# slice replay ~30 s + the punch's park <=20 s + the release, both runs and the
# retry (ctl: 30 s) <=60 s + the unmount <=45 s + the cold check (170 s) +
# captures ~30 s => ~815 s worst case; caller bound 900 s.  hfctl replaces the
# <=60 s release-to-completion with the freeze budget the control runs into
# (120 s from the park, which precedes the failure) + the 2 s poll => <=130 s,
# ~885 s worst case; caller bound 1000 s.
# A timeout IS a failure.
#
# Usage: ARM=ctl|fix|hfctl [PREP=1] tests/obl_retry_stall_lap.sh <label> [group=g2]
# Exit 0 = the arm's expectation met, 1 = not met, 2 = ABORT or INCONCLUSIVE.
set -u
LABEL=${1:?label}; GROUP=${2:-g2}
ARM=${ARM:-}
case "$ARM" in ctl|fix|hfctl) ;; *) echo "ABORT: ARM must be ctl, fix or hfctl (got '$ARM')"; exit 2 ;; esac
PREP=${PREP:-1}
cd "$(dirname "$0")/.." || exit 2
SSH=tools/mxfs_sshpass.sh
VIRSH="sudo virsh -c qemu:///system"
MNT=${MXFS_MNT:-/mnt/shared}
P=/sys/module/mxfs/parameters
read -r N1 N2 rest <<< "$(tools/mxfs_lab.sh group "$GROUP")"
[ -n "${N1:-}" ] && [ -n "${N2:-}" ] || { echo "ABORT: group $GROUP has no two nodes"; exit 2; }
# a pool rig's LUN is found by the node set it is bound to (tests/lib/rig.sh
# mxfs_pool_field): the group's whole membership, as its prep binds it
export MXFS_NODE_LIST="$(tools/mxfs_lab.sh group "$GROUP" | tr -s ' ' ',')"
. "$(dirname "$0")/lib/runlock.sh"
vmhold_take "obl_retry_stall $LABEL" "$N1" "$N2" || { echo "ABORT: could not hold the VMs $N1 $N2"; exit 2; }
( setsid tools/vm_pool.sh release --after $$ "$N1" "$N2" </dev/null >/dev/null 2>&1 & )
OUT=/mxfs/evidence/$(date -u +%Y%m%dT%H%M%SZ)_oblretry_$LABEL
mkdir -p "$OUT"
t0=$(date +%s); el() { echo $(( $(date +%s) - t0 )); }
SV=$(modinfo -F srcversion mxfs.ko 2>/dev/null)
RETRY=$([ "$ARM" = ctl ] && echo 30000 || echo 1000)
HOMEAG=$([ "$ARM" = hfctl ] && echo 0 || echo 1)
echo "=== obl_retry_stall label=$LABEL arm=$ARM obl_retry_ms=$RETRY obl_home_flush_ag=$HOMEAG group=$GROUP nodes=$N1,$N2 sv=$SV out=$OUT $(date -u +%FT%TZ) ==="
if [ "$PREP" = 1 ]; then
    # No outer timeout: run.sh grades prep_cluster against its own budget.
    MXFS_FORCE_PREP=1 ./run.sh 2/net/mesh/direct --group "$GROUP" prep_cluster > "$OUT/prep.log" 2>&1; prc=$?
    echo "  MEASURED prep: rc=$prc $(grep -a 'prep_cluster OK' "$OUT/prep.log" | tail -1 | cut -c1-160)"
    [ "$prc" = 0 ] && grep -aq 'prep_cluster OK' "$OUT/prep.log" || { echo "RESULT: ABORT label=$LABEL arm=$ARM stage=prep rc=$prc evidence=$OUT"; exit 2; }
fi
. "$(dirname "$0")/lib/rig.sh"
fails=0
ge1() { [ "${1:-0}" -ge 1 ] 2>/dev/null && echo yes || echo no; }
MARK="ORS-$LABEL-$$"
KF=/root/oblretry.$LABEL.kmsg

# every node: this tree's build, the switches this lap needs, mounted, and the
# heartbeat slot it claimed (the roles follow the slots, not the node list)
declare -A SLOT
for n in $N1 $N2; do
    value_now_into info "$n" 20 "$OUT/info_$n.txt" '^INFO ' "the build, switches and slot on $n" \
        "echo INFO sv=\$(cat /sys/module/mxfs/srcversion) m=\$(grep -c ' $MNT mxfs ' /proc/mounts) hold=\$(test -w $P/dbg_efd_hold_ms && echo 1 || echo 0) retry=\$(test -w $P/obl_retry_ms && echo 1 || echo 0) rerun=\$(test -w $P/dbg_obl_engine_rerun_after && echo 1 || echo 0) phold=\$(test -w $P/dbg_obl_proof_hold_ms && test -w $P/dbg_obl_proof_release && echo 1 || echo 0) hf=\$(test -w $P/obl_home_flush_ag && echo 1 || echo 0) comp=\$(cat $P/obl_complete_enable 2>/dev/null) prog=\$(cat $P/obl_progress_enable 2>/dev/null) slot=\$(dmesg | grep -ao 'claimed heartbeat slot [0-9]*' | tail -1 | awk '{print \$NF}')"
    echo "  $info ($n)"
    [[ "$info" == *"sv=$SV "* ]] || { echo "RESULT: ABORT label=$LABEL arm=$ARM stage=build ($n srcversion is not the tree's $SV) evidence=$OUT"; exit 2; }
    [[ "$info" == *"m=1 hold=1 retry=1 rerun=1 phold=1 hf=1 comp=1 prog=1 "* ]] || { echo "RESULT: ABORT label=$LABEL arm=$ARM stage=switches ($n: not mounted, or a switch is missing or off) evidence=$OUT"; exit 2; }
    s=$(echo "$info" | grep -ao 'slot=[0-9]*' | cut -d= -f2)
    [ -n "$s" ] || { echo "RESULT: ABORT label=$LABEL arm=$ARM stage=slot ($n logged no slot claim) evidence=$OUT"; exit 2; }
    SLOT[$n]=$s
done
read -r V W <<< "$(for n in $N1 $N2; do echo "${SLOT[$n]} $n"; done | sort -n | awk '{printf "%s ", $2}')"
echo "  INFO roles by slot: V=$V (slot ${SLOT[$V]}, destroyed) W=$W (slot ${SLOT[$W]}, the survivor and custodian)"
mxfs_dev_resolve "$W"; MXFS_DEV=$MXFS_DEV_RESOLVED
for n in $V $W; do rs 15 "$n" "for p in /root/oblretry.*.kmsg.pid; do [ -f \"\$p\" ] && kill \$(cat \"\$p\") 2>/dev/null; done; rm -f /root/oblretry.*.kmsg /root/oblretry.*.kmsg.pid" > /dev/null 2>&1; done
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
# dms <from> <to>: milliseconds between two kernel times
dms() { awk -v a="$1" -v b="$2" 'BEGIN { printf "%d", (b - a) * 1000 }'; }
restore() {
    # W's switches back to their defaults, and the hold ended if it still runs
    rs 15 "$W" "echo 1000 > $P/obl_retry_ms; echo 1 > $P/obl_home_flush_ag; echo 0 > $P/dbg_obl_engine_rerun_after; echo 0 > $P/dbg_obl_proof_hold_ms; echo 1 > $P/dbg_obl_proof_release" > /dev/null 2>&1
    # the follower is a duplicate of what the windows already copied here:
    # stopped and deleted, never left to fill the node's root.  V's copy is on
    # a destroyed VM's disk; the next lap's start removes it.
    rs 15 "$W" "kill \$(cat $KF.pid 2>/dev/null) 2>/dev/null; rm -f $KF $KF.pid" > /dev/null 2>&1
}
trap restore EXIT

# ── 0. the custodian's switches
value_now_into armw "$W" 15 "$OUT/arm_W.txt" '^ARMED ' "the custodian's switches on $W" \
    "echo $RETRY > $P/obl_retry_ms && echo $HOMEAG > $P/obl_home_flush_ag && echo 1 > $P/dbg_obl_engine_rerun_after && echo 90000 > $P/dbg_obl_proof_hold_ms && echo 0 > $P/dbg_obl_proof_release && echo ARMED retry=\$(cat $P/obl_retry_ms) hf=\$(cat $P/obl_home_flush_ag) rerun=\$(cat $P/dbg_obl_engine_rerun_after) phold=\$(cat $P/dbg_obl_proof_hold_ms)"
echo "  W $armw"
ck "W's retry wait is the arm's ($ARM)" "$(echo "$armw" | grep -ao 'retry=[0-9]*')" "retry=$RETRY"
ck "W's home write is the arm's ($ARM)" "$(echo "$armw" | grep -ao 'hf=[0-9]*')" "hf=$HOMEAG"
ck "W's one failed run and the proof hold are armed" "$(echo "$armw" | grep -ao 'rerun=[0-9]* phold=[0-9]*')" "rerun=1 phold=90000"

# ── 1. V's fragmented files and the one it keeps, published to W
DIR=$MNT/.oblretry_$LABEL; K=$DIR/keep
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
value_now_into rd "$W" 60 "$OUT/pub_$W.txt" '^READ [0-9]+$' "the read of V's files on $W" \
    "echo READ \$(for f in $DIR/frag* $K; do head -c 4096 \$f | wc -c; done | grep -c 4096)"
ck "$W read all 9 of V's files (published before the removals)" "$rd" "READ 9"
[ $fails = 0 ] || { echo "RESULT: ABORT label=$LABEL arm=$ARM stage=publish evidence=$OUT"; exit 2; }

# ── 2. V's open EFI: the 8 files removed inside an EFD hold, V destroyed in it
value_now_into vh "$V" 15 "$OUT/vhold.txt" '^HOLD [0-9]+$' "the EFD hold on $V" "echo 60000 > $P/dbg_efd_hold_ms && echo HOLD \$(cat $P/dbg_efd_hold_ms)"
rs 15 "$V" "setsid nohup sh -c 'for f in $DIR/frag*; do rm -f \$f & done; wait' >/dev/null 2>&1 < /dev/null & echo started" | grep -q started || { echo "RESULT: ABORT label=$LABEL arm=$ARM stage=unlink evidence=$OUT"; exit 2; }
waitf t "$V" 30 "P-EFD-HOLD start"
[ "$t" != timeout ] || { echo "RESULT: ABORT label=$LABEL arm=$ARM stage=hold (no P-EFD-HOLD on $V) evidence=$OUT"; exit 2; }
win "$OUT/kmsg_${V}_prekill.txt" "$V"
$VIRSH destroy "$V" > /dev/null 2>&1; r1=$?
echo "  INFO virsh destroy $V rc=$r1 at +$(el)s (inside its EFD hold)"

# ── 3. W replays V's slice; its engine holds before the proof, the freeze on
S=${SLOT[$V]}
waitf t "$W" 200 "P226-FR-INTENTS-RECOVERABLE slot $S"
[ "$t" != timeout ] || { win "$OUT/kmsg_${W}_norecov.txt" "$W"; echo "RESULT: ABORT label=$LABEL arm=$ARM stage=open-case (no OPEN case for slot $S on $W) evidence=$OUT"; exit 2; }
waitf t "$W" 120 "P-OBL-DBG-PROOF-HOLD slot=$S "
[ "$t" != timeout ] || { win "$OUT/kmsg_${W}_nohold.txt" "$W"; echo "RESULT: ABORT label=$LABEL arm=$ARM stage=proof-hold (the engine never held for slot $S) evidence=$OUT"; exit 2; }
win "$OUT/kmsg_${W}_held.txt" "$W"
mask=$(grep -a "P-OBL-OPEN slot=$S " "$OUT/kmsg_${W}_held.txt" | head -1 | grep -ao 'ag_mask=0x[0-9a-f]*' | cut -d= -f2)
echo "  MEASURED OPEN case on $W: slot $S ag_mask=${mask:-?}; the engine holds before its proof (+$(el)s)"

# ── 4. W punches the whole of K while the case is frozen
rs 15 "$W" "setsid nohup sh -c 'echo ORS-PUNCH-START > /dev/kmsg; s=\$(date +%s%N); fallocate -p -o 0 -l $KSIZE $K; rc=\$?; e=\$(date +%s%N); echo \"ORS-PUNCH-END rc=\$rc wall_ms=\$(( (e - s) / 1000000 ))\" > /dev/kmsg' > /dev/null 2>&1 < /dev/null & echo started" | grep -q started || { echo "RESULT: ABORT label=$LABEL arm=$ARM stage=punch-start evidence=$OUT"; exit 2; }
waitf park "$W" 20 "P-OBLF-AG-WAIT .*comm=fallocate"
win "$OUT/kmsg_${W}_park.txt" "$W"
if [ "$park" = timeout ]; then
    pend=$(grep -ac 'ORS-PUNCH-END' "$OUT/kmsg_${W}_park.txt")
    echo "  RESULT obl_retry_stall INCONCLUSIVE: the punch did not park on the freeze within 20 s (punch ended: $pend; K's blocks outside ag_mask=${mask:-?}, or the free did not block)"
    rs 15 "$W" "echo 1 > $P/dbg_obl_proof_release" > /dev/null 2>&1
    echo "RESULT: INCONCLUSIVE label=$LABEL arm=$ARM stage=park fails=$fails wall=$(el)s evidence=$OUT"
    exit 2
fi
echo "  INFO the punch parked on the freeze: $(grep -a 'P-OBLF-AG-WAIT .*comm=fallocate' "$OUT/kmsg_${W}_park.txt" | head -1 | sed 's/.*P-OBLF/P-OBLF/' | cut -c1-120)"

# ── 5. the hold released: one failed run, the worker's wait, the re-run
value_now_into rel "$W" 15 "$OUT/release.txt" '^RELEASED$' "the proof hold's release on $W" "echo 1 > $P/dbg_obl_proof_release && echo RELEASED"
waitf t "$W" 30 "P-OBL-DBG-RERUN slot=$S "
[ "$t" != timeout ] || { win "$OUT/kmsg_${W}_norerun.txt" "$W"; echo "RESULT: ABORT label=$LABEL arm=$ARM stage=failed-run (no P-OBL-DBG-RERUN for slot $S) evidence=$OUT"; exit 2; }
waitf t "$W" "$([ "$ARM" = hfctl ] && echo 130 || echo 90)" "P-OBL-COMPLETE slot=$S "
ck "the case completed (P-OBL-COMPLETE slot=$S)" "$([ "$t" != timeout ] && echo yes || echo no)" "yes"
waitf t "$W" 60 "ORS-PUNCH-END"
ck "the punch returned" "$([ "$t" != timeout ] && echo yes || echo no)" "yes"
win "$OUT/kmsg_${W}_final.txt" "$W"
F=$OUT/kmsg_${W}_final.txt
grep -a 'P-OBL-CLAIM\|P-OBL-ENGINE-\|P-OBL-PROGRESS-\|P-OBL-DBG-\|P-OBL-COMPLETE\|obligation completion did not finish\|P-OBLF-AG-\|ORS-PUNCH' "$F" | sed 's/^\[ *\([0-9.]*\)\] *\(MXFS\|mxfs\|XFS ([^)]*):\)*[: ]*/    W \1 /' | cut -c1-230 | head -40
t_park=$(kts "$F" 'P-OBLF-AG-WAIT .*comm=fallocate')
t_fail=$(kts "$F" "P-OBL-DBG-RERUN slot=$S ")
t_done=$(kts "$F" "P-OBL-COMPLETE slot=$S ")
t_pend=$(kts "$F" 'ORS-PUNCH-END')
wait_line=$(grep -a "obligation completion did not finish" "$F" | head -1)
wait_ms=$(echo "$wait_line" | grep -ao 'retrying in [0-9]* ms' | grep -ao '[0-9][0-9]*')
punch_rc=$(grep -a 'ORS-PUNCH-END' "$F" | head -1 | grep -ao 'rc=[0-9]*' | cut -d= -f2)
punch_wall=$(grep -a 'ORS-PUNCH-END' "$F" | head -1 | grep -ao 'wall_ms=[0-9]*' | cut -d= -f2)
gap=$( [ -n "$t_fail" ] && [ -n "$t_done" ] && dms "$t_fail" "$t_done")
stall=$( [ -n "$t_fail" ] && [ -n "$t_pend" ] && dms "$t_fail" "$t_pend")
order=$( [ -n "$t_park" ] && [ -n "$t_fail" ] && [ -n "$t_done" ] && [ -n "$t_pend" ] && awk -v p="$t_park" -v f="$t_fail" -v d="$t_done" -v e="$t_pend" 'BEGIN { print (p < f && f < d && d <= e) ? "park<fail<done<=end" : "other" }')
tmo=$(grep -ac 'P-OBLF-AG-TIMEOUT' "$F")
hw=$(grep -ac "P-OBL-HOMEWRITE slot=$S " "$F")
hwail=$(grep -ac "P-OBL-HOMEWRITE-AIL slot=$S " "$F")
ailstuck=$(grep -ac 'P128-AILSTUCK iter=' "$F")
efihead=$(grep -ac 'P128-AILSTUCK  \[0\] type=0x1236 ' "$F")
shut=$(grep -ac 'Shutting down filesystem' "$F")
pf=$( [ -n "$t_park" ] && [ -n "$t_fail" ] && awk -v p="$t_park" -v f="$t_fail" 'BEGIN { print (p < f) ? "park<fail" : "other" }')
echo "  MEASURED park=${t_park:-?} fail=${t_fail:-?} done=${t_done:-?} punch_end=${t_pend:-?} (W's clock, s): retry_wait=${wait_ms:-?} ms, failure->completion ${gap:-?} ms, failure->punch return ${stall:-?} ms; punch rc=${punch_rc:-?} wall=${punch_wall:-?} ms (it includes the lap's proof hold); order ${order:-?}"
echo "  MEASURED home write on $W: P-OBL-HOMEWRITE=$hw P-OBL-HOMEWRITE-AIL=$hwail; P128-AILSTUCK dumps=$ailstuck (EFI at [0]: $efihead); P-OBLF-AG-TIMEOUT=$tmo; shutdown lines=$shut"
ck "the worker's wait after the failed run is the arm's" "${wait_ms:-?}" "$RETRY"
if [ "$ARM" = hfctl ]; then
    ck "(control) the punch parked on the freeze before the failure" "${pf:-?}" "park<fail"
    ckge "(control) the home write was the whole-AIL destage (P-OBL-HOMEWRITE-AIL)" "$hwail" 1
    ckge "(control) an EFI sat at the AIL head while the home write waited (P128-AILSTUCK [0] type=0x1236)" "$efihead" 1
    ckge "(control) the re-run completed the case at least 60 s after the failure (ms)" "${gap:-}" 60000
    ckge "(control) the parked acquire outlived the freeze budget (P-OBLF-AG-TIMEOUT)" "$tmo" 1
    ckge "(control) $W shut its filesystem down" "$shut" 1
else
    ck "the punch parked before the failure and returned after the completion" "${order:-?}" "park<fail<done<=end"
    ck "the punch succeeded (rc=0)" "${punch_rc:-?}" "0"
    ck "no blocking acquire outlived the freeze budget (ZERO P-OBLF-AG-TIMEOUT)" "$tmo" "0"
    ckge "the home write drained the case's AGs (P-OBL-HOMEWRITE slot=$S)" "$hw" 1
    ck "the home write never waited for the whole AIL (ZERO P-OBL-HOMEWRITE-AIL)" "$hwail" "0"
    ck "nothing pinned W's AIL past a dump (ZERO P128-AILSTUCK)" "$ailstuck" "0"
fi
if [ "$ARM" = ctl ]; then
    ckge "(control) the re-run completed the case at least 30 s after the failure (ms)" "${gap:-}" 30000
    ckge "(control) the punch was parked more than 30 s past the failure (ms)" "${stall:-}" 30001
elif [ "$ARM" = fix ]; then
    ck "the re-run completed the case within 10 s of the failure" "$([ "${gap:-99999}" -le 10000 ] 2>/dev/null && echo yes || echo no)" "yes"
    ck "the punch returned within 10 s of the failure" "$([ "${stall:-99999}" -le 10000 ] 2>/dev/null && echo yes || echo no)" "yes"
fi

# ── 6. the platter, cold
measure "$W" 60 "$OUT/umount_$W.txt" '^umount_rc=' "the unmount of $W" "timeout 45 umount $MNT; echo umount_rc=\$? mounted=\$(grep -c ' $MNT mxfs ' /proc/mounts)"
ck "$W unmounted for the cold check" "$(grep -ao 'mounted=[0-9]*' "$OUT/umount_$W.txt" | cut -d= -f2)" "0"
measure "$W" 200 "$OUT/chk_cold.txt" '^chk_rc=' "the cold chk_mxfs -n on $W" "timeout 170 /src/mxfs/tools/chk_mxfs -n $MXFS_DEV > /tmp/chk_cold_$LABEL.txt 2>&1; echo chk_rc=\$?; grep -a 'AGFL aliasing\|ERROR' /tmp/chk_cold_$LABEL.txt | head -24; tail -3 /tmp/chk_cold_$LABEL.txt"
sed 's/^/    /' "$OUT/chk_cold.txt" | head -30
if [ "$ARM" = hfctl ]; then
    echo "  INFO (control) cold check recorded, not graded: chk_rc=$(grep -ao '^chk_rc=[0-9]*' "$OUT/chk_cold.txt" | cut -d= -f2) (the control's shutdown leaves $W's journal slice unreplayed)"
    bug=$(grep -ac '\bBUG: \|Oops' "$F")
    ck "$W: no BUG/Oops (the control's shutdown is its expected end)" "$bug" "0"
else
    ck "chk_mxfs -n is clean (rc=0)" "$(grep -ao '^chk_rc=[0-9]*' "$OUT/chk_cold.txt" | cut -d= -f2)" "0"
    bug=$(grep -ac '\bBUG: \|Oops\|WARNING: \|Shutting down filesystem' "$F")
    ck "$W: no BUG/Oops/WARNING/shutdown" "$bug" "0"
fi
echo "=== obl_retry_stall $LABEL arm=$ARM: fails=$fails wall=$(el)s out=$OUT -- the LUN must be re-prepared before any other test ==="
echo "RESULT: $([ "$fails" = 0 ] && echo PASS || echo FAIL) label=$LABEL arm=$ARM expect=$(case "$ARM" in ctl) echo stall ;; hfctl) echo homeflush-deadlock ;; *) echo prompt ;; esac) retry_ms=$RETRY home_flush_ag=$HOMEAG gap_ms=${gap:-?} stall_ms=${stall:-?} fails=$fails wall=$(el)s evidence=$OUT"
[ "$fails" = 0 ]
