#!/bin/bash
# tests/obl_join_proof_lap.sh — a node that joins while an obligation case's
# freeze proof runs (D-OBLIGATION-COMPLETION-RERUN-CAN-FREE-A-REUSED-EXTENT-A-SECOND-TIME,
# part c: the proof's interlock with the admission barrier;
# docs/rulings/obligation-freeze-scan-acknowledgment.md) on three nodes of the
# network lock manager.
#
# THE HAZARD.  Before it frees anything of a dead node's OPEN obligation case,
# the custodian C waits until every other ACTIVE heartbeat slot's freeze
# acknowledgment count has moved on by two.  A node's monitor pass earns a count
# only when every OPEN case it read is installed on that node, and a mounting
# node's obligation consumer is registered only after xfs_mountfs returns
# (mxfs_dlm_cache_init): until then the v5 observer reports nothing installed,
# for every slot, and the count cannot move.  Inside xfs_mountfs the admission
# barrier holds the mount while any slot's recovery descriptor is below
# GRANTS_RELEASED, which an OPEN case is until it completes.  So a node that
# joins while a case is OPEN waits in its barrier for the case, and the case's
# proof waits for the joiner's count: neither moves until the joiner's barrier
# bound fails its mount.
#
# THE SCHEDULE.  The group's three nodes mount; their roles follow the slots
# they claimed (a dead slot is replayed by the lowest live slot): V the lowest,
# C the next, P the third.  C arms a hold before its next run's freeze proof
# (dbg_obl_proof_hold_ms).  V writes 8 fragmented files, C and P read them
# (published), V removes them under dbg_efd_hold_ms and is destroyed inside the
# hold, so its slice carries open EFIs and C owns the OPEN case.  Once C's run
# is held, V is started again and mounts as a new incarnation in another slot;
# its barrier finds V's old slot owned by C below GRANTS_RELEASED and waits
# ("being recovered by another survivor").  The lap then releases C's hold, so
# the proof runs with the joiner inside its barrier.  P is an ordinary admitted
# peer throughout.
#   ARM=ctl  the joiner loads mxfs with ADMIT_PARAM=0 (a build without the
#            parameter loads as it is): C's proof names the joiner's slot alone
#            as unproven (P-OBL-FREEZE-PROOF rc=-11, P-OBL-FREEZE-UNPROVEN
#            slot=<joiner>), the joiner's barrier ends at its bound
#            (P-BARRIER-CLOCK result=bound) and its mount fails, and the case
#            completes only after that.
#   ARM=fix  the joiner loads mxfs as shipped: C's proof passes with the joiner
#            inside its barrier (P-OBL-FREEZE-PROOF rc=0), the case completes,
#            and the joiner is admitted (P-BARRIER-CLOCK result=admitted) and
#            mounted.
# Both arms end with C, P and (fix) the joiner unmounted and a cold chk_mxfs -n
# on C, which must be clean: the hazard here is liveness, and the platter must
# show the freeze held either way.
#
# Derived time budget: prep (run.sh's own prep_cluster budget, 300 s, which
# includes host lock and VM boot waits; ~35 s measured for three nodes without
# them) + V's build and the reads ~10 s + the EFD hold <=30 s + death detection
# and the election <=110 s (the 2-node lap's bound) + fence, replay and the OPEN
# case ~25 s + V's boot and ssh <=120 s + the joiner's prep up to its barrier
# <=90 s + the proof after the release (fix: two monitor passes, ~6 s; ctl: the
# 20 s budget) + the joiner's barrier bound (30 s, MXFS_BARRIER_ADMISSION_WAIT_MS)
# + C's retry after the joiner leaves (30 s, MXFS_REAP_RETRY_MS) and a second
# proof ~6 s + three unmounts (<=45 s each) + the cold check (170 s, as the
# 2-node lap) + captures ~30 s => ~1000 s worst case with no lock or boot waits;
# caller bound 1200 s (the prep's own 300 s budget is part of it).  A timeout
# IS a failure.
#
# Usage: ARM=ctl|fix [PREP=1] tests/obl_join_proof_lap.sh <label> [group=g3c]
# Exit 0 = the arm's expectation met, 1 = not met, 2 = ABORT (precondition).
set -u
LABEL=${1:?label}; GROUP=${2:-g3c}
ARM=${ARM:-}
case "$ARM" in ctl|fix) ;; *) echo "ABORT: ARM must be ctl or fix (got '$ARM')"; exit 2 ;; esac
PREP=${PREP:-1}
# the joiner-side switch of the admission hold's credit (dlm/disklock.c
# dl_obl_admit_credit; 0 = the control)
ADMIT_PARAM=dl_obl_admit_credit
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
vmhold_take "obl_join_proof $LABEL" "$N1" "$N2" "$N3" || { echo "ABORT: could not hold the VMs $N1 $N2 $N3"; exit 2; }
( setsid tools/vm_pool.sh release --after $$ "$N1" "$N2" "$N3" </dev/null >/dev/null 2>&1 & )
OUT=/mxfs/evidence/$(date -u +%Y%m%dT%H%M%SZ)_obljoin_$LABEL
mkdir -p "$OUT"
t0=$(date +%s); el() { echo $(( $(date +%s) - t0 )); }
SV=$(modinfo -F srcversion mxfs.ko 2>/dev/null)
KO_MD5=$(md5sum mxfs.ko | cut -c1-32)
HAS_ADMIT=$(modinfo -p mxfs.ko 2>/dev/null | grep -c "^$ADMIT_PARAM:")
JOIN_MODARGS=""
[ "$ARM" = ctl ] && [ "$HAS_ADMIT" -ge 1 ] && JOIN_MODARGS="$ADMIT_PARAM=0"
[ "$ARM" = fix ] && [ "$HAS_ADMIT" -lt 1 ] && { echo "RESULT: ABORT label=$LABEL arm=$ARM stage=build (mxfs.ko has no $ADMIT_PARAM; the fix arm needs it) evidence=$OUT"; exit 2; }
echo "=== obl_join_proof label=$LABEL arm=$ARM group=$GROUP nodes=$N1,$N2,$N3 sv=$SV join_modargs=[$JOIN_MODARGS] out=$OUT $(date -u +%FT%TZ) ==="
if [ "$PREP" = 1 ]; then
    # No outer timeout: run.sh grades prep_cluster against its own budget.
    MXFS_FORCE_PREP=1 ./run.sh 3/net/mesh/direct --group "$GROUP" prep_cluster > "$OUT/prep.log" 2>&1; prc=$?
    echo "  MEASURED prep: rc=$prc $(grep -a 'prep_cluster OK' "$OUT/prep.log" | tail -1 | cut -c1-160)"
    [ "$prc" = 0 ] && grep -aq 'prep_cluster OK' "$OUT/prep.log" || { echo "RESULT: ABORT label=$LABEL arm=$ARM stage=prep rc=$prc evidence=$OUT"; exit 2; }
fi
. "$(dirname "$0")/lib/rig.sh"
fails=0
ge1() { [ "${1:-0}" -ge 1 ] 2>/dev/null && echo yes || echo no; }
MARK="OJP-$LABEL-$$"
KF=/root/obljoin.$LABEL.kmsg

# every node: this tree's build, the switches this lap needs, mounted, its slot
declare -A SLOT
for n in $N1 $N2 $N3; do
    value_now_into info "$n" 20 "$OUT/info_$n.txt" '^INFO ' "the build, switches and slot on $n" \
        "echo INFO sv=\$(cat /sys/module/mxfs/srcversion) m=\$(grep -c ' $MNT mxfs ' /proc/mounts) hold=\$(test -w $P/dbg_efd_hold_ms && echo 1 || echo 0) phold=\$(test -w $P/dbg_obl_proof_hold_ms && echo 1 || echo 0) proof=\$(cat $P/obl_freeze_proof 2>/dev/null) comp=\$(cat $P/obl_complete_enable 2>/dev/null) slot=\$(dmesg | grep -ao 'claimed heartbeat slot [0-9]*' | tail -1 | awk '{print \$NF}')"
    echo "  $info ($n)"
    [[ "$info" == *"sv=$SV "* ]] || { echo "RESULT: ABORT label=$LABEL arm=$ARM stage=build ($n srcversion is not the tree's $SV) evidence=$OUT"; exit 2; }
    [[ "$info" == *"m=1 hold=1 phold=1 proof=1 comp=1 "* ]] || { echo "RESULT: ABORT label=$LABEL arm=$ARM stage=switches ($n: not mounted, the proof off, or a switch is missing) evidence=$OUT"; exit 2; }
    s=$(echo "$info" | grep -ao 'slot=[0-9]*' | cut -d= -f2)
    [ -n "$s" ] || { echo "RESULT: ABORT label=$LABEL arm=$ARM stage=slot ($n logged no slot claim) evidence=$OUT"; exit 2; }
    SLOT[$n]=$s
done
read -r V C PN <<< "$(for n in $N1 $N2 $N3; do echo "${SLOT[$n]} $n"; done | sort -n | awk '{printf "%s ", $2}')"
echo "  INFO roles by slot: V=$V (slot ${SLOT[$V]}) C=$C (slot ${SLOT[$C]}) P=$PN (slot ${SLOT[$PN]})"
mxfs_dev_resolve "$C"; MXFS_DEV=$MXFS_DEV_RESOLVED

# each node's kernel log followed into a file from the mark: the lap runs for
# minutes of debug output, more than the ring holds.  Followers an earlier lap
# of this harness left go first.
for n in $V $C $PN; do rs 15 "$n" "for p in /root/obljoin.*.kmsg.pid; do [ -f \"\$p\" ] && kill \$(cat \"\$p\") 2>/dev/null; done; rm -f /root/obljoin.*.kmsg /root/obljoin.*.kmsg.pid" > /dev/null 2>&1; done
for n in $V $C $PN; do kmsg_follow_start "$n" "$MARK" "$KF"; done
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
    rs 15 "$C" "echo 0 > $P/dbg_obl_proof_hold_ms; echo 1 > $P/dbg_obl_proof_release" > /dev/null 2>&1
    # the followers are duplicates of what the windows already copied here:
    # stopped and deleted, never left to fill the nodes' roots
    for n in $V $C $PN; do rs 15 "$n" "kill \$(cat $KF.pid 2>/dev/null) 2>/dev/null; rm -f $KF $KF.pid" > /dev/null 2>&1; done
}
trap restore EXIT

# ── 0. C's run will hold before its freeze proof until this lap releases it.
# The hold's own bound covers what the lap does inside it: V's boot and ssh
# (<=120 s), the follower and the launch (~20 s) and the joiner's prep up to its
# barrier (<=120 s), so 300 s; the lap releases it the moment the joiner waits.
PHOLD_MS=300000
value_now_into armc "$C" 15 "$OUT/arm_C.txt" '^ARMED ' "the custodian's proof hold on $C" \
    "echo 0 > $P/dbg_obl_proof_release && echo $PHOLD_MS > $P/dbg_obl_proof_hold_ms && echo ARMED phold=\$(cat $P/dbg_obl_proof_hold_ms) proof=\$(cat $P/obl_freeze_proof) budget=\$(cat $P/obl_freeze_proof_ms)"
echo "  C $armc"
ck "C's proof hold is armed" "$(echo "$armc" | grep -ao 'phold=[0-9]*')" "phold=$PHOLD_MS"

# ── 1. V's fragmented files, published to C and P
DIR=$MNT/.obljoin_$LABEL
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

# ── 3. the election: C replays V's slice and owns the case; its run holds
waitf t "$C" 110 "elected (slot"
[ "$t" != timeout ] || { win "$OUT/kmsg_${C}_noelect.txt" "$C"; echo "RESULT: ABORT label=$LABEL arm=$ARM stage=election ($C was not elected) evidence=$OUT"; exit 2; }
win "$OUT/kmsg_${C}_elect.txt" "$C"
vslot=$(grep -a 'lease expired/died' "$OUT/kmsg_${C}_elect.txt" | head -1 | grep -ao '(slot [0-9]*' | tr -dc '0-9')
[ "$vslot" = "${SLOT[$V]}" ] || { echo "RESULT: ABORT label=$LABEL arm=$ARM stage=victim-slot (C names slot '${vslot:-none}', V claimed ${SLOT[$V]}) evidence=$OUT"; exit 2; }
waitf t "$C" 90 "P226-FR-INTENTS-RECOVERABLE slot $vslot"
[ "$t" != timeout ] || { win "$OUT/kmsg_${C}_norecov.txt" "$C"; echo "RESULT: ABORT label=$LABEL arm=$ARM stage=open-case (no OPEN obligation case on $C) evidence=$OUT"; exit 2; }
waitf t "$C" 60 "P-OBL-DBG-PROOF-HOLD slot=$vslot "
[ "$t" != timeout ] || { win "$OUT/kmsg_${C}_nohold.txt" "$C"; echo "RESULT: ABORT label=$LABEL arm=$ARM stage=proof-hold (C's run never held before its proof) evidence=$OUT"; exit 2; }
echo "  INFO V's slot=$vslot; $C owns the OPEN case and its run is held before the proof (+$(el)s)"

# ── 4. V comes back as a new incarnation and waits in its admission barrier
$VIRSH start "$V" > /dev/null 2>&1; echo "  INFO virsh start $V rc=$? (+$(el)s)"
i=0; while [ $i -lt 120 ]; do rs 8 "$V" "echo up" 2>/dev/null | grep -q up && break; sleep 5; i=$((i+5)); done
[ $i -lt 120 ] || { echo "RESULT: ABORT label=$LABEL arm=$ARM stage=boot ($V did not come back within 120 s) evidence=$OUT"; exit 2; }
echo "  INFO $V ssh back after ${i}s"
rs 15 "$V" "for p in /root/obljoin.*.kmsg.pid; do [ -f \"\$p\" ] && kill \$(cat \"\$p\") 2>/dev/null; done; rm -f /root/obljoin.*.kmsg /root/obljoin.*.kmsg.pid /tmp/obljoin_prep_$LABEL.*" > /dev/null 2>&1
# The prep kills every 'dmesg --follow' on the node after it loads the module
# (tests/setup/prep_node.sh, its own stream capture), so a follower started
# before it dies there and carries nothing of the mount: ojpc1..ojpc3 and
# ojpf1..ojpf2 aborted at the barrier with V's window ending at the module
# load while V's ring showed the barrier wait.  The mark goes into the ring
# first; the follower starts once the prep is past that kill, and dmesg
# --follow replays the ring from boot, so the window from the mark loses
# nothing the mount logged in between.
rs 15 "$V" "echo $MARK > /dev/kmsg" > /dev/null 2>&1
# the join is what the fleet prep does per node (NFS-mount the tree, copy and
# insmod its mxfs.ko, mount); detached, so this lap can release C meanwhile
value_now_into jl "$V" 30 "$OUT/join_launch.txt" '^JOIN_LAUNCHED$' "the joiner's prep launch on $V" \
    "mountpoint -q /src || { mkdir -p /src; mount -t nfs 192.168.120.1:/src /src -o rw,vers=4.1,hard,timeo=600,retrans=2,tcp; }; setsid nohup sh -c 't=\$(date +%s%N); MXFS_DEV=$MXFS_DEV MXFS_KO_MD5=$KO_MD5 MXFS_EXTRA_MODARGS=\"$JOIN_MODARGS\" timeout 180 bash /src/mxfs/tests/setup/prep_node.sh tcp > /tmp/obljoin_prep_$LABEL.log 2>&1; rc=\$?; echo prep_rc=\$rc prep_ms=\$(( (\$(date +%s%N)-t)/1000000 )) mounted=\$(grep -c \" $MNT mxfs \" /proc/mounts) > /tmp/obljoin_prep_$LABEL.rc' > /dev/null 2>&1 < /dev/null & echo JOIN_LAUNCHED"
# past the prep's follower kill: ADMIT_OK is printed after it, just before the
# mount (bounded by the prep's own module copy and load, ~10 s measured)
i=0; while [ $i -lt 60 ]; do rs 10 "$V" "grep -ac '^ADMIT_OK' /tmp/obljoin_prep_$LABEL.log" 2>/dev/null | grep -q '^[1-9]' && break; sleep 2; i=$((i+2)); done
[ $i -lt 60 ] || { rs 15 "$V" "cat /tmp/obljoin_prep_$LABEL.log" > "$OUT/join_prep_noadmit.txt" 2>&1; echo "RESULT: ABORT label=$LABEL arm=$ARM stage=join-prep (the joiner's prep printed no ADMIT_OK within 60 s) evidence=$OUT"; exit 2; }
kmsg_follow_start "$V" "$MARK" "$KF"
waitf t "$V" 120 "slice slot=$vslot is being recovered by another survivor"
win "$OUT/kmsg_${V}_barrier.txt" "$V"
jslot=$(grep -ao 'claimed heartbeat slot [0-9]*' "$OUT/kmsg_${V}_barrier.txt" | tail -1 | awk '{print $NF}')
grep -a 'claimed heartbeat slot\|mount barrier\|being recovered by another survivor\|mxfs: loading\|insmod' "$OUT/kmsg_${V}_barrier.txt" | sed 's/^\(\[ *[0-9.]*\]\).*\(MXFS\|mxfs\|disklock\): /\1 /' | cut -c1-200 | head -8 | sed 's/^/    V: /'
[ "$t" != timeout ] && [ -n "$jslot" ] || { echo "RESULT: ABORT label=$LABEL arm=$ARM stage=barrier (the joiner never waited on slot $vslot in its barrier; slot=${jslot:-none}) evidence=$OUT"; exit 2; }
ck "the joiner is a new incarnation in another slot" "$([ "$jslot" != "$vslot" ] && echo yes || echo no)" "yes"
echo "  INFO the joiner claimed slot $jslot and waits in its barrier for C's case (+$(el)s)"

# ── 5. C's proof runs with the joiner inside its barrier
value_now_into rel "$C" 15 "$OUT/release_C.txt" '^RELEASED ' "the release of C's hold" "echo 1 > $P/dbg_obl_proof_release && echo RELEASED \$(cat $P/dbg_obl_proof_release)"
REL_T=$(el)
waitf t "$C" 40 "P-OBL-FREEZE-PROOF victim_slot=$vslot "
win "$OUT/kmsg_${C}_proof1.txt" "$C"
p1=$(grep -a "P-OBL-FREEZE-PROOF victim_slot=$vslot " "$OUT/kmsg_${C}_proof1.txt" | head -1)
echo "  MEASURED C's first proof after the release: $(echo "$p1" | sed 's/.*disklock: //' | cut -c1-160)"
grep -a 'P-OBL-FREEZE-UNPROVEN' "$OUT/kmsg_${C}_proof1.txt" | sed 's/.*disklock: /    C: /' | cut -c1-200 | head -4
[ -n "$p1" ] || { echo "RESULT: ABORT label=$LABEL arm=$ARM stage=proof (C logged no proof within 40 s of the release) evidence=$OUT"; exit 2; }
p1rc=$(echo "$p1" | grep -ao ' rc=-*[0-9]*' | head -1 | cut -d= -f2)
p1un=$(echo "$p1" | grep -ao 'unproven=0x[0-9a-f]*' | cut -d= -f2)
jbit=$(printf '0x%x' $((1 << jslot)))

# ── 6. the joiner's mount, then the case's completion
JR=""
i=0; while [ $i -lt 200 ]; do
    JR=$(rs 10 "$V" "cat /tmp/obljoin_prep_$LABEL.rc 2>/dev/null" | grep -a '^prep_rc=')
    [ -n "$JR" ] && break; sleep 3; i=$((i+3))
done
win "$OUT/kmsg_${V}_join.txt" "$V"
rs 20 "$V" "tail -5 /tmp/obljoin_prep_$LABEL.log" > "$OUT/join_prep_tail.txt" 2>/dev/null
clock=$(grep -a 'P-BARRIER-CLOCK' "$OUT/kmsg_${V}_join.txt" | tail -1)
echo "  MEASURED joiner: ${JR:-no result within 200 s}; $(echo "$clock" | sed 's/.*mount barrier: //' | cut -c1-170)"
[ -n "$JR" ] || { echo "RESULT: ABORT label=$LABEL arm=$ARM stage=join-result (the joiner's prep left no result) evidence=$OUT"; exit 2; }
waitf t "$C" 150 "P-OBL-COMPLETE slot=$vslot "
ck "the case completed (P-OBL-COMPLETE on $C)" "$([ "$t" != timeout ] && echo yes || echo no)" "yes"
win "$OUT/kmsg_${C}_final.txt" "$C"
grep -a 'P-OBL-DBG-PROOF-HOLD\|P-OBL-FREEZE-PROOF\|P-OBL-FREEZE-UNPROVEN\|P-OBL-ENGINE-\|P-OBL-COMPLETE\|obligation completion did not finish' "$OUT/kmsg_${C}_final.txt" | sed 's/^\(\[ *[0-9.]*\]\).*\(MXFS\|mxfs\|disklock\): /    C: \1 /' | cut -c1-220 | head -30
# when each side ended, on each node's own clock (the uptime stamps): the
# joiner's barrier end, and C's completion, relative to the release
jclock_s=$(echo "$clock" | grep -ao '^\[ *[0-9]*' | tr -dc '0-9')
comp_s=$(grep -a "P-OBL-COMPLETE slot=$vslot " "$OUT/kmsg_${C}_final.txt" | head -1 | grep -ao '^\[ *[0-9]*' | tr -dc '0-9')
echo "  MEASURED joiner barrier result=$(echo "$clock" | grep -ao 'result=[a-z-]*' | cut -d= -f2) wait_ms=$(echo "$clock" | grep -ao 'wait_ms=[0-9]*' | cut -d= -f2) bound_ms=$(echo "$clock" | grep -ao 'bound_ms=[0-9]*' | cut -d= -f2); C complete at uptime ${comp_s:-?}s; release at lap +${REL_T}s"

if [ "$ARM" = ctl ]; then
    ck "(control) C's first proof failed (rc=-11)" "${p1rc:-none}" "-11"
    ck "(control) the one slot it could not prove is the joiner's ($jbit)" "${p1un:-none}" "$jbit"
    ck "(control) the joiner's barrier ended at its bound" "$(echo "$clock" | grep -ao 'result=[a-z-]*')" "result=bound"
    ck "(control) the joiner's mount failed" "$(echo "$JR" | grep -ao 'mounted=[0-9]*')" "mounted=0"
else
    ck "C's first proof passed with the joiner inside its barrier (rc=0)" "${p1rc:-none}" "0"
    ck "the joiner was admitted" "$(echo "$clock" | grep -ao 'result=[a-z-]*')" "result=admitted"
    ck "the joiner mounted" "$(echo "$JR" | grep -ao 'prep_rc=[0-9]* ')$(echo "$JR" | grep -ao 'mounted=[0-9]*')" "prep_rc=0 mounted=1"
fi

# ── 7. the platter, cold
for n in $C $PN $V; do
    measure "$n" 60 "$OUT/umount_$n.txt" '^umount_rc=' "the unmount of $n" "grep -q ' $MNT mxfs ' /proc/mounts || { echo umount_rc=none mounted=0; exit 0; }; timeout 45 umount $MNT; echo umount_rc=\$? mounted=\$(grep -c ' $MNT mxfs ' /proc/mounts)"
    ck "$n unmounted for the cold check" "$(grep -ao 'mounted=[0-9]*' "$OUT/umount_$n.txt" | cut -d= -f2)" "0"
done
measure "$C" 200 "$OUT/chk_cold.txt" '^chk_rc=' "the cold chk_mxfs -n on $C" "timeout 170 /src/mxfs/tools/chk_mxfs -n $MXFS_DEV > /tmp/chk_cold_$LABEL.txt 2>&1; echo chk_rc=\$?; grep -a 'AGFL aliasing\|ERROR' /tmp/chk_cold_$LABEL.txt | head -24; tail -3 /tmp/chk_cold_$LABEL.txt"
sed 's/^/    /' "$OUT/chk_cold.txt" | head -30
ck "chk_mxfs -n is clean (rc=0)" "$(grep -ao '^chk_rc=[0-9]*' "$OUT/chk_cold.txt" | cut -d= -f2)" "0"
win "$OUT/kmsg_${PN}_final.txt" "$PN"
for f in "$OUT/kmsg_${C}_final.txt" "$OUT/kmsg_${PN}_final.txt" "$OUT/kmsg_${V}_join.txt"; do
    ck "$(basename "$f" .txt): no BUG/Oops/WARNING/shutdown" "$(grep -ac '\bBUG: \|Oops\|WARNING: \|Shutting down filesystem' "$f")" "0"
done
echo "=== obl_join_proof $LABEL arm=$ARM: fails=$fails wall=$(el)s out=$OUT -- the LUN must be re-prepared before any other test ==="
echo "RESULT: $([ "$fails" = 0 ] && echo PASS || echo FAIL) label=$LABEL arm=$ARM expect=$([ "$ARM" = ctl ] && echo joiner-refused || echo joiner-admitted) proof_rc=${p1rc:-none} unproven=${p1un:-none} joiner_slot=$jslot fails=$fails wall=$(el)s evidence=$OUT"
[ "$fails" = 0 ]
