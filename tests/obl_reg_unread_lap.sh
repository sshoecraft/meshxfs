#!/bin/bash
# tests/obl_reg_unread_lap.sh — the obligation registration scan's read of a
# slot fails (D-OBLIGATION-COMPLETION-RERUN-CAN-FREE-A-REUSED-EXTENT-A-SECOND-TIME,
# part c3: dlm/disklock.c mxfs_disklock_set_recov_obl_cb, switch
# dl_obl_reg_failclosed) on two nodes of the network lock manager.
#
# THE HAZARD.  A mount registers its obligation consumer after xfs_mountfs
# with one synchronous scan of every heartbeat slot, the only thing that
# stands between that mount and its first allocation.  A slot whose read fails
# there may hold an OPEN obligation case whose AGs this node must not allocate
# in.  dl_obl_reg_failclosed=1 reports the unreadable slot INVALID: the
# filesystem layer freezes the whole filesystem for that slot
# (P-OBLF-INSTALL-INVALID ... fswide=1) until a monitor pass reads the slot,
# whose report is newer and replaces it (P-OBLF-LIFT).  With 0 the slot is
# skipped: nothing is frozen for a slot this node could not read.
#
# THE SCHEDULE.  Both nodes formed fresh.  A (the node on the higher slot) is
# unmounted; on A, dbg_obl_reg_read_fail_slot names B's slot (TEST: the
# registration scan treats that slot's read as failed, P-OBL-DBG-REG-READ-FAIL)
# and dl_obl_reg_failclosed is the arm's; A mounts again.
#   ARM=ctl  dl_obl_reg_failclosed=0: the injection takes and A installs
#            nothing for B's slot (no P-OBL-REG-UNREAD, no
#            P-OBLF-INSTALL-INVALID): the record's failure.
#   ARM=fix  dl_obl_reg_failclosed=1: P-OBL-REG-UNREAD slot=B rc=-5, then
#            P-OBLF-INSTALL-INVALID slot=B fswide=1, then P-OBLF-LIFT slot=B
#            within 10 s (a monitor pass every 2 s), and a 1 MiB write with
#            fsync on A completes after the lift.
# Both arms put the test switch back (-1) and the fail-closed switch back (1).
#
# Derived time budget: prep (run.sh's own prep_cluster budget, 300 s, which
# includes host lock and VM boot waits; 33 s measured for this pair) + A's
# unmount (<=60 s) + A's mount (<=150 s; ~5 s measured) + the waits (the
# injection 30 s, the lift 20 s) + the write (<=30 s) + captures ~40 s =>
# ~630 s worst case; caller bound 660 s.  A timeout IS a failure.
#
# Usage: ARM=ctl|fix [PREP=1] tests/obl_reg_unread_lap.sh <label> [group=g2]
# Exit 0 = the arm's expectation met, 1 = not met, 2 = ABORT.
set -u
LABEL=${1:?label}; GROUP=${2:-g2}
ARM=${ARM:-}
case "$ARM" in ctl|fix) ;; *) echo "ABORT: ARM must be ctl or fix (got '$ARM')"; exit 2 ;; esac
PREP=${PREP:-1}
cd "$(dirname "$0")/.." || exit 2
SSH=tools/mxfs_sshpass.sh
MNT=${MXFS_MNT:-/mnt/shared}
P=/sys/module/mxfs/parameters
read -r -a NODES <<< "$(tools/mxfs_lab.sh group "$GROUP")"
[ "${#NODES[@]}" -eq 2 ] || { echo "ABORT: group $GROUP is not two nodes"; exit 2; }
CFG=2/net/mesh/direct
export MXFS_NODE_LIST="$(echo "${NODES[*]}" | tr -s ' ' ',')"
. "$(dirname "$0")/lib/runlock.sh"
vmhold_take "obl_reg_unread $LABEL" "${NODES[@]}" || { echo "ABORT: could not hold the VMs ${NODES[*]}"; exit 2; }
( setsid tools/vm_pool.sh release --after $$ "${NODES[@]}" </dev/null >/dev/null 2>&1 & )
OUT=/mxfs/evidence/$(date -u +%Y%m%dT%H%M%SZ)_oblregunread_$LABEL
mkdir -p "$OUT"
SV=$(modinfo -F srcversion mxfs.ko 2>/dev/null)
echo "=== obl_reg_unread label=$LABEL arm=$ARM group=$GROUP config=$CFG nodes=${NODES[*]} sv=$SV out=$OUT $(date -u +%FT%TZ) ==="
if [ "$PREP" = 1 ]; then
    # No outer timeout: run.sh grades prep_cluster against its own budget.
    MXFS_FORCE_PREP=1 ./run.sh "$CFG" --group "$GROUP" prep_cluster > "$OUT/prep.log" 2>&1; prc=$?
    echo "  MEASURED prep: rc=$prc $(grep -a 'prep_cluster OK' "$OUT/prep.log" | tail -1 | cut -c1-160)"
    [ "$prc" = 0 ] && grep -aq 'prep_cluster OK' "$OUT/prep.log" || { echo "RESULT: ABORT label=$LABEL arm=$ARM stage=prep rc=$prc evidence=$OUT"; exit 2; }
fi
. "$(dirname "$0")/lib/rig.sh"
fails=0
MARK="ORU-$LABEL-$$"
KF=/root/oblregunread.$LABEL.kmsg

declare -A SLOT
for n in "${NODES[@]}"; do
    value_now_into info "$n" 20 "$OUT/info_$n.txt" '^INFO ' "the build, switches and slot on $n" \
        "echo INFO sv=\$(cat /sys/module/mxfs/srcversion) m=\$(grep -c ' $MNT mxfs ' /proc/mounts) fc=\$(cat $P/dl_obl_reg_failclosed 2>/dev/null) inj=\$(cat $P/dbg_obl_reg_read_fail_slot 2>/dev/null) slot=\$(dmesg | grep -ao 'claimed heartbeat slot [0-9]*' | tail -1 | awk '{print \$NF}')"
    echo "  $info ($n)"
    [[ "$info" == *"sv=$SV "* ]] || { echo "RESULT: ABORT label=$LABEL arm=$ARM stage=build ($n srcversion is not the tree's $SV) evidence=$OUT"; exit 2; }
    [[ "$info" == *"m=1 fc=1 inj=-1 "* ]] || { echo "RESULT: ABORT label=$LABEL arm=$ARM stage=switches ($n: not mounted, or a switch is not at its default) evidence=$OUT"; exit 2; }
    s=$(echo "$info" | grep -ao 'slot=[0-9]*' | cut -d= -f2)
    [ -n "$s" ] || { echo "RESULT: ABORT label=$LABEL arm=$ARM stage=slot ($n logged no slot claim) evidence=$OUT"; exit 2; }
    SLOT[$n]=$s
done
read -r B A <<< "$(for n in "${NODES[@]}"; do echo "${SLOT[$n]} $n"; done | sort -n | awk '{printf "%s ", $2}')"
BS=${SLOT[$B]}
echo "  INFO roles by slot: A=$A (slot ${SLOT[$A]}, remounted) B=$B (slot $BS, the slot A's scan fails to read)"
mxfs_dev_resolve "$A"; MXFS_DEV=$MXFS_DEV_RESOLVED
rs 15 "$A" "for p in /root/oblregunread.*.kmsg.pid; do [ -f \"\$p\" ] && kill \$(cat \"\$p\") 2>/dev/null; done; rm -f /root/oblregunread.*.kmsg /root/oblregunread.*.kmsg.pid" > /dev/null 2>&1
kmsg_follow_start "$A" "$MARK" "$KF"
win() { window_into "$1" "$A" 25 "$MARK" "$KF"; }
# waitf <var> <bound-s> <pattern>: wait over A's followed log
waitf() {
    local wv=$1 wb=$2 wp=$3 wi=0 wc wfile
    while [ "$wi" -lt "$wb" ]; do
        wc=$(rs 20 "$A" "sed -n \"/$MARK/,\\\$p\" $KF | grep -ac -- '$wp'" | tr -dc '0-9')
        if [ "${wc:-0}" -ge 1 ] 2>/dev/null; then printf -v "$wv" '%s' "$wi"; return 0; fi
        sleep 2; wi=$((wi + 2))
    done
    WIN_SEQ=$((WIN_SEQ + 1)); wfile=$OUT/wait_${wv}_${WIN_SEQ}.txt
    win "$wfile"
    if grep -qa -- "$wp" "$wfile"; then printf -v "$wv" '%s' "$wb"; else printf -v "$wv" '%s' timeout; fi
}
restore() {
    rs 15 "$A" "echo -1 > $P/dbg_obl_reg_read_fail_slot; echo 1 > $P/dl_obl_reg_failclosed; kill \$(cat $KF.pid 2>/dev/null) 2>/dev/null; rm -f $KF $KF.pid" > /dev/null 2>&1
}
trap restore EXIT

# ── 1. A unmounted
measure "$A" 70 "$OUT/umount_A.txt" '^UMOUNT_RC=' "the unmount of $A" "timeout 60 umount $MNT; echo UMOUNT_RC=\$?"
ck "$A unmounted" "$(grep -ao 'UMOUNT_RC=[0-9]*' "$OUT/umount_A.txt")" "UMOUNT_RC=0"
[ "$fails" = 0 ] || { echo "RESULT: ABORT label=$LABEL arm=$ARM stage=umount evidence=$OUT"; exit 2; }

# ── 2. the arm's fail-closed switch and the injection naming B's slot, on A
FC=$([ "$ARM" = fix ] && echo 1 || echo 0)
value_now_into arm "$A" 15 "$OUT/arm_A.txt" '^ARMED ' "the switches on $A" \
    "echo $FC > $P/dl_obl_reg_failclosed && echo $BS > $P/dbg_obl_reg_read_fail_slot && echo ARMED fc=\$(cat $P/dl_obl_reg_failclosed) inj=\$(cat $P/dbg_obl_reg_read_fail_slot)"
ck "A's switches are the arm's ($ARM) and name B's slot" "$arm" "ARMED fc=$FC inj=$BS"

# ── 3. A mounts again; its registration scan fails B's slot
measure "$A" 160 "$OUT/mount_A.txt" '^MOUNT_RC=' "the mount of $A" "t0=\$(date +%s%N); timeout 150 mount -t mxfs $MXFS_DEV $MNT; echo MOUNT_RC=\$? ms=\$(( (\$(date +%s%N) - t0) / 1000000 ))"
echo "  MEASURED A's mount: $(grep -a 'MOUNT_RC=' "$OUT/mount_A.txt")"
ck "$A mounted" "$(grep -ao 'MOUNT_RC=[0-9]*' "$OUT/mount_A.txt")" "MOUNT_RC=0"
waitf t 30 "P-OBL-DBG-REG-READ-FAIL slot=$BS "
[ "$t" != timeout ] || { win "$OUT/kmsg_A_noinject.txt"; echo "RESULT: ABORT label=$LABEL arm=$ARM stage=inject (A's registration scan never took the injection for slot $BS) evidence=$OUT"; exit 2; }
echo "EXPOSED: A's registration scan treated slot $BS's read as failed (P-OBL-DBG-REG-READ-FAIL)"

if [ "$ARM" = fix ]; then
    waitf t 20 "P-OBLF-LIFT slot=$BS "
    win "$OUT/kmsg_A_after.txt"
    unread=$(grep -a "P-OBL-REG-UNREAD slot=$BS " "$OUT/kmsg_A_after.txt" | head -1)
    inst=$(grep -a "P-OBLF-INSTALL-INVALID slot=$BS " "$OUT/kmsg_A_after.txt" | head -1)
    lift=$(grep -a "P-OBLF-LIFT slot=$BS " "$OUT/kmsg_A_after.txt" | head -1)
    echo "  MEASURED unread: $(echo "$unread" | sed 's/.*disklock: //' | cut -c1-120)"
    echo "  MEASURED install: $(echo "$inst" | sed 's/.*mxfs: //' | cut -c1-160)"
    echo "  MEASURED lift: $(echo "$lift" | sed 's/.*mxfs: //' | cut -c1-160)"
    ck "the scan reported B's slot unreadable (P-OBL-REG-UNREAD rc=-5)" "$(echo "$unread" | grep -ao ' rc=-*[0-9]*' | head -1)" " rc=-5"
    ck "A froze the whole filesystem for B's slot (P-OBLF-INSTALL-INVALID fswide=1)" "$(echo "$inst" | grep -ao 'fswide=[0-9]' | head -1)" "fswide=1"
    ck "a monitor pass lifted it (P-OBLF-LIFT for B's slot)" "$([ -n "$lift" ] && echo yes || echo no)" "yes"
    ti=$(echo "$inst" | grep -ao '^\[ *[0-9]*\.[0-9]*\]' | tr -dc '0-9.')
    tl=$(echo "$lift" | grep -ao '^\[ *[0-9]*\.[0-9]*\]' | tr -dc '0-9.')
    if [ -n "$ti" ] && [ -n "$tl" ]; then
        held=$(awk -v a="$ti" -v b="$tl" 'BEGIN{printf "%d", (b - a) * 1000}')
        echo "  MEASURED the fail-closed freeze held ${held} ms"
        ck "the freeze lifted within 10 s of its install" "$([ "$held" -le 10000 ] && echo yes || echo no)" "yes"
    fi
    measure "$A" 40 "$OUT/write_A.txt" '^WRITE_RC=' "a write on $A after the lift" "t0=\$(date +%s%N); timeout 30 dd if=/dev/zero of=$MNT/.oblregunread_$LABEL bs=1M count=1 conv=fsync status=none; rc=\$?; echo WRITE_RC=\$rc ms=\$(( (\$(date +%s%N) - t0) / 1000000 )); rm -f $MNT/.oblregunread_$LABEL"
    echo "  MEASURED $(grep -a 'WRITE_RC=' "$OUT/write_A.txt")"
    ck "a 1 MiB write with fsync on A completed" "$(grep -ao 'WRITE_RC=[0-9]*' "$OUT/write_A.txt")" "WRITE_RC=0"
else
    sleep 6
    win "$OUT/kmsg_A_after.txt"
    ck "(control) no P-OBL-REG-UNREAD for B's slot" "$(grep -ac "P-OBL-REG-UNREAD slot=$BS " "$OUT/kmsg_A_after.txt")" "0"
    ck "(control) nothing installed for B's slot: the unreadable slot left no freeze (ZERO P-OBLF-INSTALL-INVALID)" "$(grep -ac "P-OBLF-INSTALL-INVALID slot=$BS " "$OUT/kmsg_A_after.txt")" "0"
fi
ck "A: zero BUG / Oops" "$(grep -ac 'BUG:\|Oops' "$OUT/kmsg_A_after.txt")" "0"
res=PASS; [ "$fails" = 0 ] || res=FAIL
echo "RESULT: $res label=$LABEL arm=$ARM fails=$fails evidence=$OUT"
[ "$fails" = 0 ]
