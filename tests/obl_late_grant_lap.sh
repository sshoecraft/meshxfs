#!/bin/bash
# tests/obl_late_grant_lap.sh — the positive control for the obligation freeze's
# late-grant re-check (oblf_admit_recheck;
# D-OBLIGATION-COMPLETION-RERUN-CAN-FREE-A-REUSED-EXTENT-A-SECOND-TIME, part c2;
# docs/rulings/obligation-freeze-scan-acknowledgment.md, "An acquire that passed
# the freeze check before it landed") on three nodes of the network lock manager.
#
# THE HAZARD.  The obligation freeze is checked when an AG acquire begins.  An
# acquire that passed that check before the freeze landed on its node, and then
# waited before it asked for the grant while the freeze landed, the custodian's
# proof passed and the custodian freed an extent X and gave the AG back, is
# granted into the freeze.  It can allocate X, and a re-run that finds X's
# progress record missing reads X EMPTY and frees it a second time: one block
# with two owners.
#
# THE SCHEDULE.  V, C and P follow the heartbeat slots the group's nodes
# claimed, as in tests/obl_freeze_proof_lap.sh: V holds the lowest, C the next,
# P the third, and a dead slot is replayed by the lowest live slot, so C replays
# V's slice and owns the case (the lap checks C's "elected" line and P's "not
# elected" line).  V writes 8 fragmented files, C and P read them (published),
# V removes them under dbg_efd_hold_ms and is destroyed inside the hold, so its
# slice carries open EFIs.  C's proof is ON in both arms (obl_freeze_proof=1)
# and C's progress record of entry 0 fails once (dbg_obl_prog_fail_after=1).
# P's observer is held back (dbg_obl_observe_suppress=1) until C's first run
# has failed to prove P.  P then starts a take of the case's entry 0
# (dbg_obl_peer_take=slot:<V's slot>:hold): it reads X from the durable list,
# passes the freeze check (P holds no freeze yet) and is held before it asks
# for the grant (P-DBG-AG-POSTCHECK-HOLD frozen=0).  P's observer is let go: P
# installs the freeze, C's next run proves P, frees X, and X's record fails.
# Only then is P's acquire released (dbg_ag_postcheck_release=1), and it asks
# for the grant C has given back.
#   ARM=ctl  (P oblf_admit_recheck=0): the grant is used.  Expected: P's take of
#            X rc=0 before the case completes, entry 0 decided EMPTY->freed in
#            both of C's runs, and the cold check finds X both on the AGFL and
#            free in the BNO btree.
#   ARM=fix  (P oblf_admit_recheck=1): the grant is given back (P-OBLF-AG-LATE)
#            and the acquire waits on the freeze (P-OBLF-AG-WAIT); the re-run
#            finds X FULL, the case completes, and only then does P's take of X
#            go through.  The cold check is clean.
#            "Only then" is read on P's own clock, as line order in P's log:
#            AG-WAIT, then P-OBLF-LIFT of V's slot, then the take rc=0.  P
#            lifts the freeze only from a NONE read of the slot, which C's
#            durable OBLIGATIONS_DONE is, so a take after the lift is a take
#            after the completion.  A poll of P's log after C's completion is
#            seen cannot tell "just after" from "before": P takes X within one
#            heartbeat read of the completion, inside the poll's 2 s step
#            (olgf1d: lift 3174.744, take 3174.752, both on P).
# The oracle is the platter: after the case completes C and P unmount (V stays
# destroyed) and a cold chk_mxfs -n runs on C.  X's AG is also dumped O_DIRECT
# (tools/mxfs_logslice.py --ag: the AGFL in order, the by-block btree walked,
# and whether X is listed and free), and the dump must agree with chk_mxfs's
# verdict on X: olgc2e (lapq_obl3 lap 9, C56F9D3D) logged both of its frees of X
# with P's take between them and still checked clean, and nothing on the
# platter was kept to say which half of the alias was missing.  P's log is
# windowed again at the end (kmsg_<P>_final.txt) for its shutdown check.
#
# Derived time budget: prep (run.sh's own prep_cluster budget, 300 s, which
# includes host lock and VM boot waits; ~60 s measured for three nodes without
# them) + V's build and the reads ~10 s + the hold <=30 s + death detection and
# the election <=110 s (the 2-node lap's bound) + fence and replay ~25 s + C's
# first run (the proof's 20 s budget) + two worker retries (30 s each,
# MXFS_REAP_RETRY_MS) + two proofs (~6 s each: three heartbeat intervals) + the
# engine (<=5 s measured) + P's held take and its release <=10 s + two unmounts
# (<=45 s each) + the cold check (170 s, as the 2-node lap) + captures ~30 s
# => ~600 s without lock or boot waits; caller bound 900 s (the prep's own
# 300 s budget is part of it).  A timeout IS a failure.
#
# Usage: ARM=ctl|fix [PREP=1] tests/obl_late_grant_lap.sh <label> [group=g3b]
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
vmhold_take "obl_late_grant $LABEL" "$N1" "$N2" "$N3" || { echo "ABORT: could not hold the VMs $N1 $N2 $N3"; exit 2; }
( setsid tools/vm_pool.sh release --after $$ "$N1" "$N2" "$N3" </dev/null >/dev/null 2>&1 & )
OUT=/mxfs/evidence/$(date -u +%Y%m%dT%H%M%SZ)_obllate_$LABEL
mkdir -p "$OUT"
t0=$(date +%s); el() { echo $(( $(date +%s) - t0 )); }
SV=$(modinfo -F srcversion mxfs.ko 2>/dev/null)
echo "=== obl_late_grant label=$LABEL arm=$ARM group=$GROUP nodes=$N1,$N2,$N3 sv=$SV out=$OUT $(date -u +%FT%TZ) ==="
if [ "$PREP" = 1 ]; then
    # No outer timeout: run.sh grades prep_cluster against its own budget.
    MXFS_FORCE_PREP=1 ./run.sh 3/net/mesh/direct --group "$GROUP" prep_cluster > "$OUT/prep.log" 2>&1; prc=$?
    echo "  MEASURED prep: rc=$prc $(grep -a 'prep_cluster OK' "$OUT/prep.log" | tail -1 | cut -c1-160)"
    [ "$prc" = 0 ] && grep -aq 'prep_cluster OK' "$OUT/prep.log" || { echo "RESULT: ABORT label=$LABEL arm=$ARM stage=prep rc=$prc evidence=$OUT"; exit 2; }
fi
. "$(dirname "$0")/lib/rig.sh"
fails=0
ge1() { [ "${1:-0}" -ge 1 ] 2>/dev/null && echo yes || echo no; }
MARK="OLG-$LABEL-$$"
KF=/root/obllate.$LABEL.kmsg

# every node: this tree's build, the switches this lap needs, mounted, and the
# heartbeat slot it claimed.  The roles follow the slots, not the node list:
# the prep mounts the nodes concurrently, so which node claims which slot is
# not fixed, and a dead slot is replayed by the lowest live slot.
declare -A SLOT
for n in $N1 $N2 $N3; do
    value_now_into info "$n" 20 "$OUT/info_$n.txt" '^INFO ' "the build, switches and slot on $n" \
        "echo INFO sv=\$(cat /sys/module/mxfs/srcversion) m=\$(grep -c ' $MNT mxfs ' /proc/mounts) hold=\$(test -w $P/dbg_efd_hold_ms && echo 1 || echo 0) proof=\$(test -w $P/obl_freeze_proof && echo 1 || echo 0) sup=\$(test -w $P/dbg_obl_observe_suppress && echo 1 || echo 0) pfail=\$(test -w $P/dbg_obl_prog_fail_after && echo 1 || echo 0) take=\$(test -w $P/dbg_obl_peer_take && echo 1 || echo 0) rel=\$(test -w $P/dbg_ag_postcheck_release && echo 1 || echo 0) recheck=\$(test -w $P/oblf_admit_recheck && echo 1 || echo 0) comp=\$(cat $P/obl_complete_enable 2>/dev/null) slot=\$(dmesg | grep -ao 'claimed heartbeat slot [0-9]*' | tail -1 | awk '{print \$NF}')"
    echo "  $info ($n)"
    [[ "$info" == *"sv=$SV "* ]] || { echo "RESULT: ABORT label=$LABEL arm=$ARM stage=build ($n srcversion is not the tree's $SV) evidence=$OUT"; exit 2; }
    [[ "$info" == *"m=1 "* && "$info" == *"hold=1 proof=1 sup=1 pfail=1 take=1 rel=1 recheck=1 comp=1 "* ]] || { echo "RESULT: ABORT label=$LABEL arm=$ARM stage=switches ($n: not mounted or a switch is missing) evidence=$OUT"; exit 2; }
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
for n in $V $C $PN; do rs 15 "$n" "for p in /root/obllate.*.kmsg.pid; do [ -f \"\$p\" ] && kill \$(cat \"\$p\") 2>/dev/null; done; rm -f /root/obllate.*.kmsg /root/obllate.*.kmsg.pid" > /dev/null 2>&1; done
for n in $V $C $PN; do kmsg_follow_start "$n" "$MARK" "$KF"; done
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
restore() {
    rs 15 "$C" "echo 0 > $P/dbg_obl_prog_fail_after" > /dev/null 2>&1
    rs 15 "$PN" "echo 0 > $P/dbg_obl_observe_suppress; echo 1 > $P/dbg_ag_postcheck_release; echo 1 > $P/oblf_admit_recheck" > /dev/null 2>&1
    # the followers are duplicates of what the windows already copied here:
    # stopped and deleted, never left to fill the nodes' roots.  V's copy is
    # on a destroyed VM's disk; the next lap's start removes it.
    for n in $C $PN; do rs 15 "$n" "kill \$(cat $KF.pid 2>/dev/null) 2>/dev/null; rm -f $KF $KF.pid" > /dev/null 2>&1; done
}
trap restore EXIT

# ── 0. the switches: C's proof on and its entry-0 record set to fail, P's
#       observer held back and its late-grant re-check per the arm
RECHECK=$([ "$ARM" = fix ] && echo 1 || echo 0)
value_now_into armc "$C" 15 "$OUT/arm_C.txt" '^ARMED ' "the custodian's switches on $C" \
    "echo 1 > $P/obl_freeze_proof && echo 1 > $P/dbg_obl_prog_fail_after && echo ARMED proof=\$(cat $P/obl_freeze_proof) pfail=\$(cat $P/dbg_obl_prog_fail_after) budget=\$(cat $P/obl_freeze_proof_ms)"
value_now_into armp "$PN" 15 "$OUT/arm_P.txt" '^ARMED ' "the peer's switches on $PN" \
    "echo 1 > $P/dbg_obl_observe_suppress && echo $RECHECK > $P/oblf_admit_recheck && echo 0 > $P/dbg_ag_postcheck_release && echo ARMED suppress=\$(cat $P/dbg_obl_observe_suppress) recheck=\$(cat $P/oblf_admit_recheck)"
echo "  C $armc; P $armp"
ck "C's proof is on (both arms)" "$(echo "$armc" | grep -ao 'proof=[0-9]*')" "proof=1"
ck "P's observer is held back" "$(echo "$armp" | grep -ao 'suppress=[0-9]*')" "suppress=1"
ck "P's late-grant re-check is the arm's ($ARM)" "$(echo "$armp" | grep -ao 'recheck=[0-9]*')" "recheck=$RECHECK"

# ── 1. V's fragmented files, published to C and P
DIR=$MNT/.obllate_$LABEL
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

# ── 4. C's first run cannot prove P (P's observer is held back) and frees nothing
waitf t "$C" 120 "P-OBL-ENGINE-UNPROVEN slot=$vslot"
win "$OUT/kmsg_${C}_admission.txt" "$C"
[ "$t" != timeout ] || { echo "RESULT: ABORT label=$LABEL arm=$ARM stage=unproven (C's first run did not stop at the proof) evidence=$OUT"; exit 2; }
ck "C freed nothing before the proof (ZERO P-OBL-ENGINE-EXTENT)" "$(grep -ac "P-OBL-ENGINE-EXTENT slot=$vslot " "$OUT/kmsg_${C}_admission.txt")" "0"

# ── 5. P's take of entry 0: admitted past the freeze check unfrozen, then held
rs 15 "$PN" "setsid nohup sh -c 'echo slot:$vslot:hold > $P/dbg_obl_peer_take' > /dev/null 2>&1 < /dev/null & echo started" | grep -q started || { echo "RESULT: ABORT label=$LABEL arm=$ARM stage=take evidence=$OUT"; exit 2; }
waitf t "$PN" 20 "P-DBG-AG-POSTCHECK-HOLD agno="
win "$OUT/kmsg_${PN}_held.txt" "$PN"
res=$(grep -a "P-OBL-DBG-PEER-TAKE-RESOLVE slot=$vslot entry 0 " "$OUT/kmsg_${PN}_held.txt" | head -1)
xag=$(echo "$res" | grep -ao 'agno=[0-9]*' | cut -d= -f2); xbno=$(echo "$res" | grep -ao 'agbno=[0-9]*' | cut -d= -f2); xlen=$(echo "$res" | grep -ao 'len=[0-9]*' | cut -d= -f2)
echo "  MEASURED P's take resolves entry 0: agno=${xag:-?} agbno=${xbno:-?} len=${xlen:-?} (+$(el)s)"
[ -n "$xag" ] && [ -n "$xbno" ] && [ -n "$xlen" ] || { echo "RESULT: ABORT label=$LABEL arm=$ARM stage=resolve (P read no entry 0 from the case's list) evidence=$OUT"; exit 2; }
held=$(grep -a "P-DBG-AG-POSTCHECK-HOLD agno=$xag " "$OUT/kmsg_${PN}_held.txt" | head -1)
[ -n "$held" ] || { echo "RESULT: ABORT label=$LABEL arm=$ARM stage=held (P's acquire of AG $xag was not held after its freeze check) evidence=$OUT"; exit 2; }
ck "P's acquire passed the freeze check unfrozen (P-DBG-AG-POSTCHECK-HOLD frozen=0)" "$(echo "$held" | grep -ao 'frozen=[0-9]*')" "frozen=0"

# ── 6. P's observer let go: P installs the freeze while its acquire is held
value_now_into rel "$PN" 15 "$OUT/release_P.txt" '^RELEASED ' "P's observer let go" "echo 0 > $P/dbg_obl_observe_suppress && echo RELEASED suppress=\$(cat $P/dbg_obl_observe_suppress)"
waitf t "$PN" 20 "P-OBLF-INSTALL slot=$vslot"
ck "P installed the case's freeze while its acquire was held (P-OBLF-INSTALL)" "$([ "$t" != timeout ] && echo yes || echo no)" "yes"

# ── 7. C proves P, frees X, and X's record fails
waitf t "$C" 150 "P-OBL-DBG-PROG-FAIL slot=$vslot entry 0 "
[ "$t" != timeout ] || { win "$OUT/kmsg_${C}_noprogfail.txt" "$C"; echo "RESULT: ABORT label=$LABEL arm=$ARM stage=prog-fail (C never reached entry 0's record) evidence=$OUT"; exit 2; }
win "$OUT/kmsg_${C}_entry0.txt" "$C"
x=$(grep -a "P-OBL-ENGINE-EXTENT slot=$vslot entry 0 .*EMPTY->freed" "$OUT/kmsg_${C}_entry0.txt" | head -1)
echo "  MEASURED C's entry 0: $(echo "$x" | sed 's/.*MXFS: //' | cut -c1-160)"
ck "C freed exactly the extent P's take holds (agno=$xag agbno=$xbno len=$xlen)" "$(echo "$x" | grep -ao 'agno=[0-9]* agbno=[0-9]* len=[0-9]*')" "agno=$xag agbno=$xbno len=$xlen"
ck "C proved P before freeing (P-OBL-FREEZE-PROOF rc=0)" "$(ge1 "$(grep -ac "P-OBL-FREEZE-PROOF victim_slot=$vslot rc=0 " "$OUT/kmsg_${C}_entry0.txt")")" "yes"
win "$OUT/kmsg_${PN}_prerelease.txt" "$PN"
ck "P's take had not gone through before the release" "$(grep -ac "P-OBL-DBG-PEER-TAKE agno=$xag agbno=$xbno len=$xlen rc=" "$OUT/kmsg_${PN}_prerelease.txt")" "0"

# ── 8. P's held acquire released: it asks for the grant C has given back
value_now_into relh "$PN" 15 "$OUT/release_hold.txt" '^RELEASED-HOLD ' "the release of P's held acquire" "echo 1 > $P/dbg_ag_postcheck_release && echo RELEASED-HOLD release=\$(cat $P/dbg_ag_postcheck_release)"
waitf t "$PN" 20 "P-DBG-AG-POSTCHECK-RELEASE agno=$xag "
ck "P's held acquire went on to ask for the grant (P-DBG-AG-POSTCHECK-RELEASE)" "$([ "$t" != timeout ] && echo yes || echo no)" "yes"
if [ "$ARM" = ctl ]; then
    waitf t "$PN" 30 "P-OBL-DBG-PEER-TAKE agno=$xag agbno=$xbno len=$xlen rc="
    win "$OUT/kmsg_${PN}_take.txt" "$PN"
    win "$OUT/kmsg_${C}_attake.txt" "$C"
    take=$(grep -a "P-OBL-DBG-PEER-TAKE agno=$xag agbno=$xbno len=$xlen rc=" "$OUT/kmsg_${PN}_take.txt" | head -1)
    echo "  MEASURED P: $(echo "$take" | sed 's/.*MXFS: //' | cut -c1-200)"
    ck "(control) P's late grant was used: P took X (rc=0)" "$(echo "$take" | grep -ao ' rc=-*[0-9]*' | head -1)" " rc=0"
    ck "(control) no grant was given back (ZERO P-OBLF-AG-LATE)" "$(grep -ac "P-OBLF-AG-LATE agno=$xag " "$OUT/kmsg_${PN}_take.txt")" "0"
    ck "(control) the case had not completed when P took X" "$(grep -ac "P-OBL-COMPLETE slot=$vslot" "$OUT/kmsg_${C}_attake.txt")" "0"
    waitf t "$C" 150 "P-OBL-COMPLETE slot=$vslot"
    ck "(control) the case completed after the re-run" "$([ "$t" != timeout ] && echo yes || echo no)" "yes"
else
    waitf t "$PN" 20 "P-OBLF-AG-LATE agno=$xag "
    ck "P's late grant was given back (P-OBLF-AG-LATE agno=$xag)" "$([ "$t" != timeout ] && echo yes || echo no)" "yes"
    waitf t "$PN" 20 "P-OBLF-AG-WAIT agno=$xag "
    ck "P's acquire then waited on the freeze (P-OBLF-AG-WAIT agno=$xag)" "$([ "$t" != timeout ] && echo yes || echo no)" "yes"
    waitf t "$C" 150 "P-OBL-COMPLETE slot=$vslot"
    ck "the case completed (P-OBL-COMPLETE)" "$([ "$t" != timeout ] && echo yes || echo no)" "yes"
    waitf t "$PN" 40 "P-OBL-DBG-PEER-TAKE agno=$xag agbno=$xbno len=$xlen rc="
    win "$OUT/kmsg_${PN}_take.txt" "$PN"
    echo "  MEASURED P: $(grep -a "P-OBL-DBG-PEER-TAKE agno=$xag agbno=$xbno len=$xlen rc=" "$OUT/kmsg_${PN}_take.txt" | head -1 | sed 's/.*MXFS: //' | cut -c1-200)"
    # the order on P's own clock (see the header): line numbers in its log
    ord=$(awk -v w="P-OBLF-AG-WAIT agno=$xag " -v l="P-OBLF-LIFT slot=$vslot " \
              -v t="P-OBL-DBG-PEER-TAKE agno=$xag agbno=$xbno len=$xlen rc=0" '
        !wl && index($0, w) { wl = NR }
        wl && !ll && index($0, l) { ll = NR }
        !tl && index($0, t) { tl = NR }
        END { printf "wait=%d lift=%d take=%d", wl, ll, tl }' "$OUT/kmsg_${PN}_take.txt")
    echo "  MEASURED P's order (lines of its own log): $ord"
    ck "P's take went through only after its acquire met the freeze and the freeze lifted (AG-WAIT < LIFT < take rc=0, P's clock)" \
       "$(echo "$ord" | awk -F'[ =]' '{ print ($2 > 0 && $4 > $2 && $6 > $4) ? "yes" : "no" }')" "yes"
fi

# ── 9. what C did, then the platter, cold
win "$OUT/kmsg_${C}_final.txt" "$C"
# P's log through the end as well: its take window stops at the take, so a
# shutdown or an AG 6 operation of P's after it would otherwise go unseen
win "$OUT/kmsg_${PN}_final.txt" "$PN"
grep -a 'P-OBL-FREEZE-PROOF\|P-OBL-ENGINE-\|P-OBL-PROGRESS-\|P-OBL-DBG-\|P-OBL-COMPLETE\|obligation completion did not finish' "$OUT/kmsg_${C}_final.txt" | sed 's/.*\(MXFS\|mxfs\|disklock\): /    C: /' | cut -c1-240 | head -40
e0=$(grep -ac "P-OBL-ENGINE-EXTENT slot=$vslot entry 0 agno=$xag agbno=$xbno .*EMPTY->freed" "$OUT/kmsg_${C}_final.txt")
e0full=$(grep -ac "P-OBL-ENGINE-EXTENT slot=$vslot entry 0 agno=$xag agbno=$xbno .*FULL->already-free" "$OUT/kmsg_${C}_final.txt")
echo "  MEASURED entry 0 on C: EMPTY->freed x$e0, FULL->already-free x$e0full"
if [ "$ARM" = ctl ]; then
    ck "(control) C freed X twice (entry 0 EMPTY->freed in both runs)" "$e0" "2"
else
    ck "C freed X once" "$e0" "1"
    ck "the re-run found X already free (FULL)" "$e0full" "1"
fi
for n in $C $PN; do
    measure "$n" 60 "$OUT/umount_$n.txt" '^umount_rc=' "the unmount of $n" "timeout 45 umount $MNT; echo umount_rc=\$? mounted=\$(grep -c ' $MNT mxfs ' /proc/mounts)"
    ck "$n unmounted for the cold check" "$(grep -ao 'mounted=[0-9]*' "$OUT/umount_$n.txt" | cut -d= -f2)" "0"
done
measure "$C" 200 "$OUT/chk_cold.txt" '^chk_rc=' "the cold chk_mxfs -n on $C" "timeout 170 /src/mxfs/tools/chk_mxfs -n $MXFS_DEV > /tmp/chk_cold_$LABEL.txt 2>&1; echo chk_rc=\$?; grep -a 'AGFL aliasing\|Btree block owners\|ERROR' /tmp/chk_cold_$LABEL.txt | head -24; tail -3 /tmp/chk_cold_$LABEL.txt"
sed 's/^/    /' "$OUT/chk_cold.txt" | head -30
chk_rc=$(grep -ao '^chk_rc=[0-9]*' "$OUT/chk_cold.txt" | cut -d= -f2)
x_alias=$(grep -ac "AG $xag block $xbno is on the AGFL AND free in the BNO btree" "$OUT/chk_cold.txt")
alias_ok=$(grep -ac 'AGFL aliasing \.* OK' "$OUT/chk_cold.txt")
# the other shape a second free of X leaves: X left the AGFL to become a block
# of a free-space btree before it was freed again (olgc2e, olgc2f: the CNT
# root), so it is a tree block AND free -- found by chk_mxfs's btree-owner check
x_btalias=$(grep -ac "AG $xag block $xbno is a block of the \(BNO\|CNT\) btree AND free in the BNO btree" "$OUT/chk_cold.txt")
# and the third: X, freed a second time while still on the AGFL, was then taken
# from free space into a free-space btree, so it is a tree block AND still an
# AGFL entry (olgc5g: 'a block of the CNT btree AND on the AGFL')
x_btagfl=$(grep -ac "AG $xag block $xbno is a block of the \(BNO\|CNT\) btree AND on the AGFL" "$OUT/chk_cold.txt")
btown_ok=$(grep -ac 'Btree block owners \.* OK' "$OUT/chk_cold.txt")
# X's AG straight off the platter (O_DIRECT; chk_mxfs reads buffered): each
# half of the alias printed on its own, so a control whose verdict disagrees
# with what its log says happened can be read from the platter
measure "$C" 60 "$OUT/agx_cold.txt" '^BLOCK ag=' "the platter's view of X's AG on $C" "timeout 45 python3 /src/mxfs/tools/mxfs_logslice.py $MXFS_DEV --ag $xag --block $xbno"
sed 's/^/    /' "$OUT/agx_cold.txt" | cut -c1-300 | head -8
xb=$(grep -a '^BLOCK ag=' "$OUT/agx_cold.txt" | head -1)
echo "  MEASURED X on the platter: $(echo "$xb" | cut -c1-160); AG $(grep -ao 'BNO: .*' "$OUT/agx_cold.txt" | head -1 | cut -c1-120)"
dump_alias=$(echo "$xb" | grep -aq 'on_agfl=yes.* free_in_bno=yes' && echo yes || echo no)
dump_btalias=$(echo "$xb" | grep -aq 'free_in_bno=yes.* in_\(bno\|cnt\)_tree=yes' && echo yes || echo no)
dump_btagfl=$(echo "$xb" | grep -aq 'on_agfl=yes.* in_\(bno\|cnt\)_tree=yes' && echo yes || echo no)
ck "the platter dump and chk_mxfs agree on whether X is on the AGFL and free" "$dump_alias" "$(ge1 "$x_alias")"
ck "the platter dump and chk_mxfs agree on whether X is a free-space btree block and free" "$dump_btalias" "$(ge1 "$x_btalias")"
ck "the platter dump and chk_mxfs agree on whether X is a free-space btree block on the AGFL" "$dump_btagfl" "$(ge1 "$x_btagfl")"
if [ "$ARM" = ctl ]; then
    ck "(control) the cold check finds X with two owners (on the AGFL and free, a free-space btree block and free, or a free-space btree block on the AGFL)" "$([ "${x_alias:-0}" -ge 1 ] || [ "${x_btalias:-0}" -ge 1 ] || [ "${x_btagfl:-0}" -ge 1 ] && echo yes || echo no)" "yes"
    ck "(control) chk_mxfs -n reports errors" "$([ "${chk_rc:-0}" != 0 ] && echo yes || echo no)" "yes"
else
    ck "the cold check finds no AGFL block also free (AGFL aliasing OK)" "$(ge1 "$alias_ok")" "yes"
    ck "the cold check finds no btree block with a second owner (Btree block owners OK)" "$(ge1 "$btown_ok")" "yes"
    ck "X is not also free" "$x_alias" "0"
    ck "X is not a free-space btree block that is also free" "$x_btalias" "0"
    ck "X is not a free-space btree block that is also on the AGFL" "$x_btagfl" "0"
    ck "chk_mxfs -n is clean (rc=0)" "${chk_rc:-none}" "0"
fi
for n in $C $PN; do
    bug=$(grep -ac '\bBUG: \|Oops\|WARNING: \|Shutting down filesystem' "$OUT/kmsg_${n}_final.txt")
    ck "$n: no BUG/Oops/WARNING/shutdown" "$bug" "0"
done
echo "=== obl_late_grant $LABEL arm=$ARM: fails=$fails wall=$(el)s out=$OUT -- the LUN must be re-prepared before any other test ==="
echo "RESULT: $([ "$fails" = 0 ] && echo PASS || echo FAIL) label=$LABEL arm=$ARM expect=$([ "$ARM" = ctl ] && echo double-free || echo clean) fails=$fails wall=$(el)s evidence=$OUT"
[ "$fails" = 0 ]
