#!/bin/bash
# drbd_shutdown_order_lap.sh — D-DRBD-RIG-NODE-OOPS-IN-DRBD-CHANGE-SYNC-ON-AN-LVM-READ-WHOSE-BACKING-BIO-FAILED:
# a rig node powered down with DRBD still attached to its pool LUN.
#
# HYPOTHESIS (written before the fix).  scripts/drbd_rig.sh brings DRBD up by
# hand (drbdadm up), so the guest's systemd orders nothing about it.  At an
# ACPI shutdown (scripts/lab_power.sh down) open-iscsi.service logs out the
# pool LUN under DRBD while DRBD is still attached, and lvm2's shutdown scan
# then reads /dev/drbd0 (an O_DIRECT aio read) with its backing disk gone; DRBD
# 8.4 completes that read inside its own submission and dereferences NULL in
# __drbd_change_sync, and the node panics instead of powering off.  The field
# instance it is read from: on 2026-10-21 test1's initiator logged out of
# pool-04 (DRBD's backing target) at 04:23:47Z in the same second as its NFS
# client detached (the host journal), after a promoter test that left DRBD up
# (Primary/Primary) and MXFS unmounted, and test1's console shows the oops in
# lvm at uptime 620.7 s of the QEMU process started 04:13:08Z; lab_power.sh
# destroyed both nodes at its 90 s bound (04:25:16Z).  test18's oops of
# 2026-10-20 also ends a boot where every other boot of its console ends
# 'reboot: Power down'.
#
# The lap: DRBD up on the group's pair (scripts/drbd_rig.sh up, no baseline, no
# initial sync), its node fence set to dont-care for the lap (a Primary that
# loses its peer would otherwise freeze and power the other node off through
# the host, which is not the order under test), then scripts/lab_power.sh down
# of both nodes at once, as the field instance, and each node's console read
# from the host's copy (/var/log/libvirt/qemu/<node>-serial.log) from before.
#   LAB_POWER_DRBD_DOWN=0 (the control: shut down with DRBD attached):
#     REPRODUCED when a console shows an oops (counted per event from any of its
#     lines by tests/lib/oops_count.sh: a console can lose the 'BUG:' line) and
#     __drbd_change_sync; NOT-REPRODUCED when neither does.
#   LAB_POWER_DRBD_DOWN=1 (the fix, lab_power.sh's default): PASS when
#     lab_power.sh took DRBD down on both before their shutdown, neither console
#     shows the oops, both print 'reboot: Power down', and neither was destroyed
#     at the bound; FAIL otherwise.
#   NO_MXFS=1 (with LAB_POWER_DRBD_DOWN=0: the exclusion): scripts/drbd_rig.sh
#     up leaves mxfs.ko unloaded (DRBD_RIG_NO_MXFS=1), both nodes must show no
#     /sys/module/mxfs and no mxfs line in their kernel log before the
#     power-down, so the lap is to be started on a pair freshly booted (power it
#     down first) and no MXFS code ran in that boot.  REPRODUCED-WITHOUT-MXFS when a console shows the oops and its
#     'Modules linked in' names no mxfs and no 'last unloaded: mxfs';
#     NOT-REPRODUCED when no console shows the oops; ABORT stage=exclusion when
#     an oopsing node's module list does name mxfs.
#   ABORT when a precondition failed (DRBD not up and attached, the fence not
#   relaxed, a console unreadable).  The fence is read with 'drbdsetup show
#   <resource>' before and after the change: the read before must show the
#   resource file's 'fencing resource-and-stonith' (an empty read proves
#   nothing: 'drbdsetup show' with no resource prints only its usage, to
#   stderr, on DRBD 8.4), the read after nothing or dont-care.
# Every lap ends by powering the pair up again and scripts/drbd_rig.sh down
# (frees both LUNs).
#
# Derived bounds: drbd_rig.sh up without the sync, 404 s (the guard lap's
# derivation, tests/lun_pool_drbd_guard_lap.sh); each state read or option
# change 20 s; lab_power.sh down: the host power lock (at most one power-up,
# BOOT_S 240 s) plus its own unmount 75 s, DRBD down 40 s and the 90 s bound
# with a 60 s destroy, so 400 s; each console read 20 s; the cleanup: a
# power-up (lock 240 s + boot 240 s) 480 s and drbd_rig.sh down 160 s.  A caller
# bound of 1564 s.
#
# Usage: tests/drbd_shutdown_order_lap.sh <label>
# Env:   MXFS_GROUP (g2) LAB_POWER_DRBD_DOWN (1) NO_MXFS (0)
#        REGRADE=<evidence dir>: grade a finished lap's saved evidence again (step 4
#        and the verdict only; the arm and pair come from its run.log), e.g.
#        REGRADE=/mxfs/evidence/20261105T035735Z_drbdshut_dslc1 tests/drbd_shutdown_order_lap.sh dslc1-regrade
# Exit 0 PASS, REPRODUCED or REPRODUCED-WITHOUT-MXFS, 1 FAIL or NOT-REPRODUCED, 2 ABORT.
set -u
LABEL=${1:?label}
GROUP=${MXFS_GROUP:-g2}
ARM=${LAB_POWER_DRBD_DOWN:-1}
NO_MXFS=${NO_MXFS:-0}
case "$ARM" in 0|1) ;; *) echo "RESULT: ABORT label=$LABEL stage=args (LAB_POWER_DRBD_DOWN is 0 or 1)"; exit 2 ;; esac
case "$NO_MXFS" in 0|1) ;; *) echo "RESULT: ABORT label=$LABEL stage=args (NO_MXFS is 0 or 1)"; exit 2 ;; esac
cd "$(dirname "$0")/.." || exit 2
. tools/mxfs_lab.sh
. tests/lib/oops_count.sh
SSH=tools/mxfs_sshpass.sh
RES=mxfs
REGRADE=${REGRADE:-}
if [ -n "$REGRADE" ]; then
    # REGRADE=<evidence dir>: grade a finished lap's saved consoles and power-down
    # output again with this tree's step 4 and verdict, and nothing else; no node
    # is touched and nothing in the directory is written.  The arm, the pair and
    # lab_power.sh's rc are read from the lap's own run.log.
    OUT=${REGRADE%/}
    hdr=$(grep -a -m1 '=== drbd_shutdown_order_lap ' "$OUT/run.log" 2>/dev/null) \
        || { echo "RESULT: ABORT label=$LABEL stage=regrade (no lap header in $OUT/run.log)"; exit 2; }
    NO_MXFS=0; N1=""; N2=""
    for kv in $hdr; do
        case $kv in
            arm=LAB_POWER_DRBD_DOWN=*) ARM=${kv##*=} ;;
            no_mxfs=*) NO_MXFS=${kv#no_mxfs=} ;;
            N1=*) N1=${kv#N1=} ;;
            N2=*) N2=${kv#N2=} ;;
        esac
    done
    prc=$(grep -a -m1 -o 'lab_power.sh down rc=[0-9]*' "$OUT/run.log" | cut -d= -f2)
    [ -n "$N1" ] && [ -n "$N2" ] && [ -n "$prc" ] \
        || { echo "RESULT: ABORT label=$LABEL stage=regrade (run.log names no pair or no power-down rc)"; exit 2; }
    echo "=== drbd_shutdown_order_lap REGRADE label=$LABEL of $OUT arm=LAB_POWER_DRBD_DOWN=$ARM no_mxfs=$NO_MXFS N1=$N1 N2=$N2 down_rc=$prc ==="
else
    read -r -a NODES <<<"$(tools/mxfs_lab.sh group "$GROUP")"
    [ "${#NODES[@]}" = 2 ] || { echo "RESULT: ABORT label=$LABEL stage=args (group $GROUP has ${#NODES[@]} nodes, not 2)"; exit 2; }
    N1=${NODES[0]}; N2=${NODES[1]}
    OUT=/mxfs/evidence/$(date -u +%Y%m%dT%H%M%SZ)_drbdshut_$LABEL
    mkdir -p "$OUT"
    exec > >(tee -a "$OUT/run.log") 2>&1
fi
T0=$(date +%s)
el() { echo $(( $(date +%s) - T0 )); }
say() { echo "$(date -u +%FT%TZ) +$(el)s $*"; }
on() { timeout "$3" "$SSH" "$(lab_addr "$1")" "$2" </dev/null 2>&1 | grep -avE '^Warning:|^Unauthorized|^If you|^$'; }
STAGE=start
cleanup() {
    local rc=$?
    STAGE=cleanup
    timeout 480 scripts/lab_power.sh up "$N1" "$N2" > "$OUT/cleanup_up.txt" 2>&1 < /dev/null
    say "cleanup: lab_power.sh up rc=$? $(tail -1 "$OUT/cleanup_up.txt")"
    MXFS_GROUP=$GROUP timeout 160 scripts/drbd_rig.sh down > "$OUT/cleanup_down.txt" 2>&1 < /dev/null
    say "cleanup: drbd_rig.sh down rc=$? $(tail -1 "$OUT/cleanup_down.txt" | cut -c1-200)"
    exit $rc
}
[ -n "$REGRADE" ] || trap cleanup EXIT
abort() { say "ABORT $*"; echo "RESULT: ABORT label=$LABEL arm=$ARM stage=$STAGE wall=$(el)s evidence=$OUT"; exit 2; }

if [ -z "$REGRADE" ]; then
say "=== drbd_shutdown_order_lap label=$LABEL arm=LAB_POWER_DRBD_DOWN=$ARM no_mxfs=$NO_MXFS group=$GROUP N1=$N1 N2=$N2 out=$OUT ==="
grep -q 'LAB_POWER_DRBD_DOWN' scripts/lab_power.sh || abort "scripts/lab_power.sh has no LAB_POWER_DRBD_DOWN (a tree without the fix)"

# ---- 1. DRBD up on the pair, no baseline, no initial sync
STAGE=up
MXFS_GROUP=$GROUP DRBD_RIG_NO_BASELINE=1 DRBD_RIG_SKIP_SYNC=1 DRBD_RIG_NO_MXFS=$NO_MXFS timeout 404 scripts/drbd_rig.sh up > "$OUT/up.log" 2>&1 < /dev/null
urc=$?
say "drbd_rig.sh up rc=$urc: $(grep -a -E 'FAIL|DRBD: ' "$OUT/up.log" | tail -1 | cut -c1-200)"
[ "$urc" = 0 ] || abort "scripts/drbd_rig.sh up rc=$urc ($OUT/up.log)"

# ---- 2. both attached, Primary, on their pool LUNs; the node fence relaxed for the lap
STAGE=before
for n in "$N1" "$N2"; do
    # 'drbdsetup show' pads each option name into a column ('fencing', spaces
    # and a tab, the value), so the value is the line's second field, read
    # with awk's whitespace split as scripts/pve_pair_from_guide.sh reads
    # ping-int; a one-space pattern read every value as empty (lapq_dnx1,
    # 2026-11-05: both laps aborted here with fencing configured).  The
    # module's own lines are those whose message starts with mxfs or MXFS:
    # the DRBD resource is named mxfs too, and its 'drbd mxfs: ...' lines
    # matched a bare 'mxfs: ' (10 of them on a node with no /sys/module/mxfs).
    on "$n" "echo FENCING_WAS=\$(drbdsetup show $RES 2>/dev/null | awk '\$1 == \"fencing\" {gsub(\";\", \"\"); print \$2; exit}'); drbdadm disk-options --fencing=dont-care $RES 2>&1 | tail -1; echo ROLE=\$(drbdadm role $RES); echo DSTATE=\$(drbdadm dstate $RES); echo SHOW_LINES=\$(drbdsetup show $RES 2>/dev/null | wc -l); echo FENCING=\$(drbdsetup show $RES 2>/dev/null | awk '\$1 == \"fencing\" {gsub(\";\", \"\"); print \$2; exit}'); echo SESS=\$(iscsiadm -m session 2>/dev/null | grep -c -F 'pool-'); echo MXFS_MOD=\$([ -d /sys/module/mxfs ] && echo loaded || echo absent); echo MXFS_KMSG=\$(dmesg 2>/dev/null | grep -a -c -E '^\\[[ 0-9.]+\\] (mxfs|MXFS)(: | \\()'); grep -E '^ *[0-9]+: cs:' /proc/drbd | sed 's/^/PROC /'" 20 > "$OUT/state_before_$n.txt"
    say "before $n: $(tr '\n' ' ' < "$OUT/state_before_$n.txt" | cut -c1-300)"
    grep -q '^ROLE=Primary/Primary$' "$OUT/state_before_$n.txt" || abort "$n is not Primary/Primary: $(tr '\n' ' ' < "$OUT/state_before_$n.txt")"
    grep -q '^DSTATE=UpToDate/UpToDate$' "$OUT/state_before_$n.txt" || abort "$n is not UpToDate/UpToDate"
    grep -q '^SESS=[1-9]' "$OUT/state_before_$n.txt" || abort "$n has no pool session under its DRBD"
    STAGE=fencing
    # The read before the change must see the resource file's fencing, which
    # proves 'drbdsetup show <resource>' reads this resource; after it,
    # 'drbdsetup show' prints only options that differ from their defaults,
    # and dont-care is fencing's default: a resource listing with no fencing
    # line, or dont-care, is the relaxed fence.
    grep -q '^FENCING_WAS=resource-and-stonith$' "$OUT/state_before_$n.txt" || abort "$n: drbdsetup show $RES did not show the configured fencing before the change: $(grep '^FENCING_WAS' "$OUT/state_before_$n.txt")"
    grep -q '^SHOW_LINES=[1-9]' "$OUT/state_before_$n.txt" || abort "$n: drbdsetup show $RES printed nothing after the change"
    grep -q -E '^FENCING=(dont-care)?$' "$OUT/state_before_$n.txt" || abort "$n's fencing is not dont-care after the change: $(grep '^FENCING' "$OUT/state_before_$n.txt")"
    if [ "$NO_MXFS" = 1 ]; then
        STAGE=exclusion
        grep -q '^MXFS_MOD=absent$' "$OUT/state_before_$n.txt" || abort "$n has mxfs.ko loaded in a NO_MXFS lap"
        # 'last unloaded' names only the most recent unload: the boot's own
        # kernel log must hold no line of the module or of a mount of it
        grep -q '^MXFS_KMSG=0$' "$OUT/state_before_$n.txt" || abort "$n's kernel log of this boot has mxfs lines ($(grep '^MXFS_KMSG' "$OUT/state_before_$n.txt")): the pair was not freshly booted"
    fi
    STAGE=before
done
echo "EXPOSED: $RES Primary/Primary UpToDate/UpToDate on both, each on its pool LUN, the node fence read as resource-and-stonith then relaxed, mxfs.ko $([ "$NO_MXFS" = 1 ] && echo 'absent on both' || echo 'as the rig loads it'), before the power-down"

# ---- 3. both consoles' sizes, then the power-down of both at once
STAGE=console
declare -A OFF
for n in "$N1" "$N2"; do
    OFF[$n]=$(sudo -n stat -c %s "/var/log/libvirt/qemu/$n-serial.log" 2>/dev/null) || abort "cannot read the size of $n's serial log"
done
STAGE=down
LAB_POWER_DRBD_DOWN=$ARM timeout 400 scripts/lab_power.sh down "$N1" "$N2" > "$OUT/power_down.txt" 2>&1 < /dev/null
prc=$?
say "lab_power.sh down rc=$prc: $(tr '\n' ' ' < "$OUT/power_down.txt" | cut -c1-500)"

# ---- 4. each console since the offset
STAGE=read
for n in "$N1" "$N2"; do
    sudo -n tail -c +"$(( ${OFF[$n]} + 1 ))" "/var/log/libvirt/qemu/$n-serial.log" | tr -d '\r' > "$OUT/console_$n.txt" || abort "cannot read $n's serial log"
done
fi   # REGRADE starts here, on the saved consoles
for n in "$N1" "$N2"; do
    [ -r "$OUT/console_$n.txt" ] || abort "no console capture of $n in $OUT"
done
oops=0
declare -A BUG CHG PDOWN DESTR DDOWN MODS
mxfs_oops=0
for n in "$N1" "$N2"; do
    # an oops's 'BUG:' header can be lost on a console that is printing a boot
    # or shutdown beside it (dslc1's test2 kept no 'BUG:' line: this count read
    # 0 for a node that crashed), so no single line is required: oopses are
    # counted per event from any of their lines, with __drbd_change_sync in the trace
    BUG[$n]=$(oops_events "$OUT/console_$n.txt")
    CHG[$n]=$(grep -a -c '__drbd_change_sync' "$OUT/console_$n.txt")
    PDOWN[$n]=$(grep -a -c 'reboot: Power down' "$OUT/console_$n.txt")
    DESTR[$n]=$(grep -a -c "$n: still up after .* destroying" "$OUT/power_down.txt")
    DDOWN[$n]=$(grep -a -c "$n: DRBD taken down before its shutdown" "$OUT/power_down.txt")
    # mxfs in the oops's module list, loaded or unloaded earlier in this boot
    MODS[$n]=$(grep -a -c -E 'Modules linked in:.*\bmxfs\b|last unloaded: mxfs' "$OUT/console_$n.txt")
    if [ "${BUG[$n]}" -ge 1 ] && [ "${CHG[$n]}" -ge 1 ]; then
        oops=$((oops + 1))
        [ "${MODS[$n]}" -ge 1 ] && mxfs_oops=$((mxfs_oops + 1))
    fi
    say "$n: oops=${BUG[$n]} drbd_change_sync=${CHG[$n]} power_down=${PDOWN[$n]} destroyed=${DESTR[$n]} drbd_down=${DDOWN[$n]} mxfs_in_modules=${MODS[$n]} $(grep -a -m1 -E 'Comm: ' "$OUT/console_$n.txt" | cut -c1-120)"
done
per="$N1:oops=${BUG[$N1]}/chg=${CHG[$N1]}/pd=${PDOWN[$N1]}/destr=${DESTR[$N1]}/dd=${DDOWN[$N1]}/mxfsmod=${MODS[$N1]} $N2:oops=${BUG[$N2]}/chg=${CHG[$N2]}/pd=${PDOWN[$N2]}/destr=${DESTR[$N2]}/dd=${DDOWN[$N2]}/mxfsmod=${MODS[$N2]}"

# ---- verdict
STAGE=verdict
if [ "$ARM" = 0 ]; then
    if [ "$NO_MXFS" = 1 ]; then
        if [ "$mxfs_oops" -ge 1 ]; then
            STAGE=exclusion
            abort "an oopsing node's module list names mxfs in a NO_MXFS lap: $per"
        fi
        if [ "$oops" -ge 1 ]; then
            echo "RESULT: REPRODUCED-WITHOUT-MXFS label=$LABEL arm=control-no-mxfs nodes_oopsed=$oops $per wall=$(el)s evidence=$OUT"
            exit 0
        fi
        echo "RESULT: NOT-REPRODUCED label=$LABEL arm=control-no-mxfs nodes_oopsed=0 $per wall=$(el)s evidence=$OUT"
        exit 1
    fi
    if [ "$oops" -ge 1 ]; then
        echo "RESULT: REPRODUCED label=$LABEL arm=control nodes_oopsed=$oops $per wall=$(el)s evidence=$OUT"
        exit 0
    fi
    echo "RESULT: NOT-REPRODUCED label=$LABEL arm=control nodes_oopsed=0 $per wall=$(el)s evidence=$OUT"
    exit 1
fi
if [ "$oops" = 0 ] && [ "${DDOWN[$N1]}" = 1 ] && [ "${DDOWN[$N2]}" = 1 ] && [ "${PDOWN[$N1]}" -ge 1 ] && [ "${PDOWN[$N2]}" -ge 1 ] && [ "${DESTR[$N1]}" = 0 ] && [ "${DESTR[$N2]}" = 0 ] && [ "$prc" = 0 ]; then
    echo "RESULT: PASS label=$LABEL arm=fix nodes_oopsed=0 $per wall=$(el)s evidence=$OUT"
    exit 0
fi
echo "RESULT: FAIL label=$LABEL arm=fix nodes_oopsed=$oops down_rc=$prc $per wall=$(el)s evidence=$OUT"
exit 1
