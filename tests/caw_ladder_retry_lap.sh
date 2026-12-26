#!/bin/bash
# tests/caw_ladder_retry_lap.sh — a CAW recovery ladder that stops after its
# irreversible purge must not read that purge as a post-seal mutation on its
# next pass (D-CAW-LADDER-RETRY-AFTER-THE-PURGE-READS-ITS-OWN-PURGE-AS-
# AUTHORITY-MUTATED, switch rman_purge_auth).
#
# THE HAZARD.  The completion ladder (dlm/v5_mount.c v5_recovery_complete_ladder)
# checks the dead node's sealed manifest against the live CAW table (step 0b),
# purges the dead slot's CAW bits (step 1), flushes (step 2) and advances the
# descriptor to GRANTS_RELEASED (step 2b).  Any HELD failure after step 1 re-runs
# the ladder from the top with the descriptor still at IMAGES_REPLAYED, and step
# 0b then finds every entry the purge cleared not held: P-RMAN-POSTSEAL-MUTATION,
# a terminal filesystem-wide AUTHORITY_MUTATED quarantine
# (P-RMAN-MUTATED-TERMINAL), and every operation EIO until operator repair, over
# a recovery that had done everything but its last step.
#
# THE SCHEDULE.  Roles by claimed slot.  V writes 32 files in its own directory
# and reads them back, so its CAW grants are in the manifest sealed when it is
# fenced; V is destroyed with no unmount.
#   KIND=postpurge  two nodes (2/disk/caw/direct): R the lowest slot (the
#                   elected replayer), V the other.  R carries
#                   recov_complete_inject=4: the flush after its purge fails
#                   once, and R's ladder retries.  Graded on R.
#   KIND=successor  three nodes (3/disk/caw/direct): R the lowest, S the next, V
#                   the highest.  R carries recov_complete_inject=14: it holds
#                   right after its purge, and the lap destroys it there.  S
#                   takes V's recovery over and resumes its ladder over the
#                   cleared bits.  Graded on S.
#   Exposure (both arms): R's first pass checked a manifest of one entry or more
#   (P-RMAN-PREPURGE-VERIFY entries>=1 checked=entries) and the injection fired
#   after its purge.  A manifest of no entry cannot read as mutated: INCONCLUSIVE.
#   ARM=ctl  rman_purge_auth=0 on the replayers: the next pass re-checks the
#            manifest over the cleared bits: P-RMAN-MUTATED-TERMINAL for V's
#            slot and no P163-RECOVERY-COMPLETE for it (the record's failure).
#   ARM=fix  the default 1: the next pass finds the purge authorized
#            (P-RMAN-PURGE-RESUME for V's slot), zero P-RMAN-MUTATED-TERMINAL,
#            P163-RECOVERY-COMPLETE for V's slot, a create on the grading node
#            rc=0, no BUG/Oops/WARNING/shutdown there, and a clean cold
#            chk_mxfs -n after its unmount.
#
# Derived time budget: prep (run.sh's own prep_cluster budget, 300 s, which
# counts its host-lock and VM boot waits; ~60 s measured for a CAW pair without
# them) + V's files ~15 s + V's death detection, fence, seal and slice replay up
# to the injection <=200 s (the dead-slot lap's bound for the same chain) + the
# outcome <=60 s (one retry backoff of 5 s +-20% plus a ladder pass; 2x) + the
# create and unmount <=60 s + the cold check 170 s + captures ~40 s => ~845 s
# for postpurge; successor adds R's death detection and the abandoned-owner
# takeover (6 s) to the outcome bound, <=240 s in all => ~1025 s.  Caller bound
# 900 s for postpurge, 1080 s for successor.  A timeout IS a failure.
#
# Usage: ARM=ctl|fix KIND=postpurge|successor [PREP=1] \
#            tests/caw_ladder_retry_lap.sh <label> [group]
# Exit 0 = the arm's expectation met, 1 = not met, 2 = ABORT or INCONCLUSIVE.
set -u
LABEL=${1:?label}
ARM=${ARM:-}
KIND=${KIND:-postpurge}
case "$ARM" in ctl|fix) ;; *) echo "ABORT: ARM must be ctl or fix (got '$ARM')"; exit 2 ;; esac
case "$KIND" in
postpurge) NEED=2; INJ=4; GROUP=${2:-g2c} ;;
successor) NEED=3; INJ=14; GROUP=${2:-g3c} ;;
*) echo "ABORT: KIND must be postpurge or successor (got '$KIND')"; exit 2 ;;
esac
PREP=${PREP:-1}
cd "$(dirname "$0")/.." || exit 2
SSH=tools/mxfs_sshpass.sh
VIRSH="sudo virsh -c qemu:///system"
MNT=${MXFS_MNT:-/mnt/shared}
P=/sys/module/mxfs/parameters
read -r -a NODES <<< "$(tools/mxfs_lab.sh group "$GROUP")"
[ "${#NODES[@]}" -ge "$NEED" ] || { echo "ABORT: group $GROUP has fewer than $NEED nodes"; exit 2; }
NODES=("${NODES[@]:0:$NEED}")
export MXFS_NODE_LIST="$(IFS=,; echo "${NODES[*]}")"
. "$(dirname "$0")/lib/runlock.sh"
vmhold_take "caw_ladder_retry $LABEL" "${NODES[@]}" || { echo "ABORT: could not hold the VMs ${NODES[*]}"; exit 2; }
( setsid tools/vm_pool.sh release --after $$ "${NODES[@]}" </dev/null >/dev/null 2>&1 & )
OUT=/mxfs/evidence/$(date -u +%Y%m%dT%H%M%SZ)_ladderretry_$LABEL
mkdir -p "$OUT"
t0=$(date +%s); el() { echo $(( $(date +%s) - t0 )); }
SV=$(modinfo -F srcversion mxfs.ko 2>/dev/null)
echo "=== caw_ladder_retry label=$LABEL arm=$ARM kind=$KIND group=$GROUP nodes=${NODES[*]} sv=$SV out=$OUT $(date -u +%FT%TZ) ==="
if [ "$PREP" = 1 ]; then
    # No outer timeout: run.sh grades prep_cluster against its own budget.
    MXFS_FORCE_PREP=1 ./run.sh "$NEED/disk/caw/direct" --group "$GROUP" prep_cluster > "$OUT/prep.log" 2>&1; prc=$?
    echo "  MEASURED prep: rc=$prc $(grep -a 'prep_cluster OK' "$OUT/prep.log" | tail -1 | cut -c1-160)"
    [ "$prc" = 0 ] && grep -aq 'prep_cluster OK' "$OUT/prep.log" || { echo "RESULT: ABORT label=$LABEL arm=$ARM kind=$KIND stage=prep rc=$prc evidence=$OUT"; exit 2; }
fi
. "$(dirname "$0")/lib/rig.sh"
fails=0
ge1() { [ "${1:-0}" -ge 1 ] 2>/dev/null && echo yes || echo no; }
MARK="CLR-$LABEL-$$"
KF=/root/ladderretry.$LABEL.kmsg

declare -A SLOT NID
for n in "${NODES[@]}"; do
    value_now_into info "$n" 20 "$OUT/info_$n.txt" '^INFO ' "the build, switches and slot on $n" \
        "echo INFO sv=\$(cat /sys/module/mxfs/srcversion) m=\$(grep -c ' $MNT mxfs ' /proc/mounts) inj=\$(cat $P/recov_complete_inject 2>/dev/null) auth=\$(cat $P/rman_purge_auth 2>/dev/null) slot=\$(dmesg | grep -ao 'claimed heartbeat slot [0-9]* for node [0-9]*' | tail -1 | awk '{print \$4\"/\"\$NF}')"
    echo "  $info ($n)"
    [[ "$info" == *"sv=$SV "* ]] || { echo "RESULT: ABORT label=$LABEL arm=$ARM kind=$KIND stage=build ($n srcversion is not the tree's $SV) evidence=$OUT"; exit 2; }
    [[ "$info" == *"m=1 inj=0 auth=1 "* ]] || { echo "RESULT: ABORT label=$LABEL arm=$ARM kind=$KIND stage=switches ($n: not mounted, a switch missing, or a default changed) evidence=$OUT"; exit 2; }
    s=$(echo "$info" | grep -ao 'slot=[0-9]*/[0-9]*' | cut -d= -f2)
    [ -n "$s" ] || { echo "RESULT: ABORT label=$LABEL arm=$ARM kind=$KIND stage=slot ($n logged no slot claim) evidence=$OUT"; exit 2; }
    SLOT[$n]=${s%/*}; NID[$n]=${s#*/}
done
read -r -a BYSLOT <<< "$(for n in "${NODES[@]}"; do echo "${SLOT[$n]} $n"; done | sort -n | awk '{printf "%s ", $2}')"
R=${BYSLOT[0]}
V=${BYSLOT[$((NEED - 1))]}
S=""
[ "$KIND" = successor ] && S=${BYSLOT[1]}
G=$R
[ "$KIND" = successor ] && G=$S
VS=${SLOT[$V]}; VN=${NID[$V]}
echo "  INFO roles by slot: R=$R (slot ${SLOT[$R]}) ${S:+S=$S (slot ${SLOT[$S]}) }V=$V (slot $VS node $VN); graded on $G"
mxfs_dev_resolve "$G"; MXFS_DEV=$MXFS_DEV_RESOLVED
for n in "${NODES[@]}"; do rs 15 "$n" "for p in /root/ladderretry.*.kmsg.pid; do [ -f \"\$p\" ] && kill \$(cat \"\$p\") 2>/dev/null; done; rm -f /root/ladderretry.*.kmsg /root/ladderretry.*.kmsg.pid" > /dev/null 2>&1; done
for n in "${NODES[@]}"; do kmsg_follow_start "$n" "$MARK" "$KF"; done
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
# Every restore inside the one EXIT trap: a later trap would replace it.
restore() {
    for n in "${NODES[@]}"; do
        rs 15 "$n" "echo 0 > $P/recov_complete_inject; echo 1 > $P/rman_purge_auth; kill \$(cat $KF.pid 2>/dev/null) 2>/dev/null; rm -f $KF $KF.pid" > /dev/null 2>&1
    done
}
trap restore EXIT

# ── 0. the replayers' switch, and the injection on R
SW=$([ "$ARM" = fix ] && echo 1 || echo 0)
for n in $R $S; do
    value_now_into arm "$n" 15 "$OUT/arm_$n.txt" '^ARMED ' "rman_purge_auth on $n" \
        "echo $SW > $P/rman_purge_auth && echo ARMED auth=\$(cat $P/rman_purge_auth)"
    ck "$n's rman_purge_auth is the arm's ($ARM)" "$arm" "ARMED auth=$SW"
done

# ── 1. V's files, read back, so its grants are in the sealed manifest
DIRV=$MNT/.ladderretry_${LABEL}
measure "$V" 120 "$OUT/build.txt" '^ok files=32$' "the victim's files on $V" "mkdir -p $DIRV && python3 - <<'EOF'
import os
d='$DIRV'
for f in range(32):
    p=os.path.join(d,'f%02d'%f)
    fd=os.open(p, os.O_CREAT|os.O_WRONLY|os.O_TRUNC, 0o644)
    os.pwrite(fd, b'\\x5a'*65536, 0)
    os.fsync(fd); os.close(fd)
dfd=os.open(d, os.O_RDONLY); os.fsync(dfd); os.close(dfd)
n=0
for f in range(32):
    with open(os.path.join(d,'f%02d'%f),'rb') as fh:
        n+=1 if len(fh.read())==65536 else 0
print('ok files=%d'%n)
EOF"
[ $fails = 0 ] || { echo "RESULT: ABORT label=$LABEL arm=$ARM kind=$KIND stage=switches evidence=$OUT"; exit 2; }

# ── 2. the injection on R, then V destroyed with no unmount
value_now_into ia "$R" 15 "$OUT/inject_$R.txt" '^INJECT ' "recov_complete_inject on $R" \
    "echo $INJ > $P/recov_complete_inject && echo INJECT kind=\$(cat $P/recov_complete_inject)"
ck "R carries recov_complete_inject=$INJ" "$ia" "INJECT kind=$INJ"
win "$OUT/kmsg_${V}_prekill.txt" "$V"
$VIRSH destroy "$V" > /dev/null 2>&1; rv=$?
echo "  INFO virsh destroy $V rc=$rv at +$(el)s"

# ── 3. R's first pass reaches the injection after its purge
if [ "$KIND" = postpurge ]; then
    waitf t "$R" 200 "P234-COMPLETE-INJECT slot=$VS node=$VN kind=4"
else
    waitf t "$R" 200 "P234-COMPLETE-INJECT-HOLD slot=$VS node=$VN kind=14"
fi
if [ "$t" = timeout ]; then
    win "$OUT/kmsg_${R}_noinject.txt" "$R"
    echo "RESULT: ABORT label=$LABEL arm=$ARM kind=$KIND stage=inject (R's ladder never reached the point after its purge) evidence=$OUT"
    exit 2
fi
echo "  INFO the injection fired on $R at +$(el)s"
if [ "$KIND" = successor ]; then
    win "$OUT/kmsg_${R}_held.txt" "$R"
    $VIRSH destroy "$R" > /dev/null 2>&1; rr=$?
    echo "  INFO virsh destroy $R (held after its purge) rc=$rr at +$(el)s"
    obound=240
else
    obound=60
fi

# ── 4. the next pass on G: completion or the terminal quarantine
waitf t "$G" "$obound" "P163-RECOVERY-COMPLETE slot=$VS \|P-RMAN-MUTATED-TERMINAL slot=$VS "
echo "  INFO the next pass on $G ended at +$(el)s (waited ${t}s)"
win "$OUT/kmsg_${G}_final.txt" "$G"
F=$OUT/kmsg_${G}_final.txt
FR=$F
[ "$KIND" = successor ] && FR=$OUT/kmsg_${R}_held.txt
first=$(grep -a "P-RMAN-PREPURGE-VERIFY slot=$VS " "$FR" | head -1)
entries=$(echo "$first" | grep -ao 'entries=[0-9]*' | cut -d= -f2)
checked=$(echo "$first" | grep -ao 'checked=[0-9]*' | cut -d= -f2)
echo "  MEASURED R's first check: ${first:-none}" | cut -c1-260
if [ -z "$entries" ] || [ "$entries" -lt 1 ] || [ "$checked" != "$entries" ]; then
    echo "  RESULT caw_ladder_retry INCONCLUSIVE: R's first pass checked no manifest of one entry or more held as sealed (entries=${entries:-none} checked=${checked:-none}): nothing the purge clears can read as mutated, so neither arm is exposed"
    echo "RESULT: INCONCLUSIVE label=$LABEL arm=$ARM kind=$KIND fails=$fails wall=$(el)s evidence=$OUT"
    exit 2
fi
echo "  EXPOSED: R checked $entries manifest entries, then purged and stopped before GRANTS_RELEASED"
count_file_into term "$F" "P-RMAN-MUTATED-TERMINAL slot=$VS "
count_file_into resume "$F" "P-RMAN-PURGE-RESUME slot=$VS "
count_file_into done1 "$F" "P163-RECOVERY-COMPLETE slot=$VS "
count_file_into mut "$F" "P-RMAN-POSTSEAL-MUTATION site=prepurge slot=$VS "
echo "  MEASURED on $G: terminal=$term resumed=$resume completed=$done1 mutation_lines=$mut"
grep -a "P-RMAN-PREPURGE-VERIFY slot=$VS \|P-RMAN-PURGE-\|P-RMAN-MUTATED-TERMINAL\|P234-COMPLETE-RETRY slot=$VS \|P163-RECOVERY-COMPLETE slot=$VS " "$F" | sed 's/.*\(mxfs\|MXFS\)[^:]*: */    '"$G"': /' | cut -c1-220 | head -12

# ── 5. the grading node still serves operations (graded on the fix arm)
measure "$G" 60 "$OUT/create_$G.txt" '^create_rc=' "a create on $G after the recovery" \
    "mkdir -p $MNT/.ladderretry_${LABEL}_after && echo x > $MNT/.ladderretry_${LABEL}_after/f && sync; echo create_rc=\$?"
crc=$(grep -ao '^create_rc=[0-9]*' "$OUT/create_$G.txt" | cut -d= -f2)
echo "  MEASURED create on $G rc=${crc:-none}"
if [ "$ARM" = ctl ]; then
    ck "(control) the next pass quarantined the filesystem over its own purge (P-RMAN-MUTATED-TERMINAL)" "$(ge1 "$term")" "yes"
    ck "(control) no P163-RECOVERY-COMPLETE for V's slot" "$done1" "0"
    [ "${crc:-0}" != 0 ] && echo "  EXPOSED-EIO: the create on $G failed after the quarantine (rc=$crc)"
else
    ck "the next pass found the purge authorized (P-RMAN-PURGE-RESUME)" "$(ge1 "$resume")" "yes"
    ck "no terminal quarantine (ZERO P-RMAN-MUTATED-TERMINAL)" "$term" "0"
    ck "no post-seal mutation read over the purge (ZERO P-RMAN-POSTSEAL-MUTATION)" "$mut" "0"
    ck "P163-RECOVERY-COMPLETE for V's slot" "$(ge1 "$done1")" "yes"
    ck "a create on $G after the recovery" "${crc:-none}" "0"
fi

# ── 6. the platter, cold (graded on the fix arm; recorded on the control)
measure "$G" 60 "$OUT/umount_$G.txt" '^umount_rc=' "the unmount of $G" "timeout 45 umount $MNT; echo umount_rc=\$? mounted=\$(grep -c ' $MNT mxfs ' /proc/mounts)"
um=$(grep -ao 'mounted=[0-9]*' "$OUT/umount_$G.txt" | cut -d= -f2)
if [ "$um" = 0 ]; then
    measure "$G" 200 "$OUT/chk_cold.txt" '^chk_rc=' "the cold chk_mxfs -n on $G" "timeout 170 /src/mxfs/tools/chk_mxfs -n $MXFS_DEV > /tmp/chk_cold_$LABEL.txt 2>&1; echo chk_rc=\$?; grep -a 'ERROR\|not replayed\|NOT REPLAYED' /tmp/chk_cold_$LABEL.txt | head -24; tail -3 /tmp/chk_cold_$LABEL.txt"
    chk_rc=$(grep -ao '^chk_rc=[0-9]*' "$OUT/chk_cold.txt" | cut -d= -f2)
    echo "  MEASURED cold chk_mxfs -n rc=${chk_rc:-none}"
else
    chk_rc=unmount-failed
    echo "  MEASURED $G did not unmount (mounted=$um): no cold check"
fi
if [ "$ARM" = fix ]; then
    ck "$G unmounted for the cold check" "$um" "0"
    ck "chk_mxfs -n is clean (rc=0)" "${chk_rc:-none}" "0"
fi
bug=$(grep -ac '\bBUG: \|Oops\|WARNING: \|Shutting down filesystem' "$F")
if [ "$ARM" = fix ]; then
    ck "$G: no BUG/Oops/WARNING/shutdown" "$bug" "0"
else
    echo "  MEASURED $G: BUG/Oops/WARNING/shutdown lines=$bug"
fi
echo "=== caw_ladder_retry $LABEL arm=$ARM kind=$KIND: fails=$fails wall=$(el)s out=$OUT -- the LUN must be re-prepared before any other test ==="
echo "RESULT: $([ "$fails" = 0 ] && echo PASS || echo FAIL) label=$LABEL arm=$ARM kind=$KIND expect=$([ "$ARM" = ctl ] && echo quarantined || echo completed) fails=$fails wall=$(el)s evidence=$OUT"
[ "$fails" = 0 ]
