#!/bin/bash
#
# vsphere_window.sh — an attended window in the lap chain for the vSphere lab
# (nested ESXi esxhost/esxhost2 and vCenter, VMware Workstation VMs on clyde):
# the pool is idled, a memory gate decides whether the nested lab may start,
# the rig is held while a worker drives the lab by hand, and on every exit path
# the nested guests are stopped again.
#
# WHY.  The shared attachment (docs/shared-disk-attachment.md) exists only on
# the vSphere lab, whose three VMs take 46 GiB (memsize 16384 + 16384 + 14336
# MiB) of a 94 GiB host that has run out of memory with the nested labs up
# beside the pool.  Its rebuild (guests, VMFS datastore, multi-writer VMDK,
# platform builds) cannot be queued unattended: it has never run as a script.
# So the chain holds a slot for it, with nothing else on the rig: no pool VM
# up that nobody holds, and the host's memory measured before any nested guest
# starts.
#
# Usage (one lap-queue line each, in this order):
#   tests/vsphere_window.sh idle    <dir>
#       shut off every running pool VM nobody holds (tools/vm_pool.sh idle),
#       recording which ones in <dir>/idled; resets <dir>/gate and <dir>/done
#   tests/vsphere_window.sh gate    <dir> <GiB>
#       scripts/clyde_preflight.sh, mxfs-clyde-guard.service active, no rig
#       halt, no nested VM already running, MemAvailable >= <GiB>: writes PASS
#       or FAIL <why> to <dir>/gate.  A FAIL means no nested guest may start:
#       the window is VOID, not a verdict on anything
#   tests/vsphere_window.sh hold    <dir> <bound-s>
#       refuses at once (VOID) unless <dir>/gate reads PASS; otherwise prints
#       'HOLD STARTING' and waits until <dir>/done exists (the worker drops it
#       when the window's work is done or must end), the guard stops or halts
#       the rig, or <bound-s> passes
#   tests/vsphere_window.sh restore <dir>
#       stops the vstest guests (ssh poweroff), the two nested ESXi hosts
#       (vmrun soft, then hard: they are disposable test infrastructure) and
#       vCenter (vmrun soft only, never hard: a hard power-off of vCenter is a
#       state discard, which is the owner's call), then reports MemAvailable
#       and the pool's free VMs.  It does NOT boot the VMs `idle` shut off:
#       they were held by nothing, the next queue's '#@pool' take starts the
#       ones it needs (tests/lap_queue.sh, tools/vm_pool.sh up), and booting
#       them all at once into that queue's first lap is the host starvation
#       tools/vm_pool.sh exists to prevent.  <dir>/idled names them.
#
# Every subcommand prints one 'RESULT vsw <sub>: ...' line for tests/lap_queue.sh.
#
# Bounds (derived): idle = scripts/lab_power.sh down's SHUTDOWN_S 90 per guest,
# all in parallel, + destroy + its 240 s power lock wait = 420 s at the queue;
# gate = the preflight's own kmsg sample (3 s) + its checks, 120 s; restore =
# guest poweroff 60 s + ESXi soft stop 180 s (+ hard 60 s) + vCenter appliance
# shutdown (5 min measured class: VCSA stops ~40 services) 360 s = 660 s, 900 s
# at the queue.  The hold's bound is the window's own, written in its queue.
set -u
REPO=$(cd "$(dirname "$0")/.." && pwd)
SSH="$REPO/tools/mxfs_sshpass.sh"
SUB=${1:?idle, gate, hold or restore}
DIR=${2:?the window state directory, e.g. /mxfs/evidence/lapq_vsw1.window}
ESX1=${ESX1_VMX:-/home/steve/vms/vmware/esxhost/esxhost.vmx}
ESX2=${ESX2_VMX:-/home/steve/vms/vmware/esxhost2/esxhost2.vmx}
VCSA=${VCSA_VMX:-/home/steve/vms/vmware/vcenter/vcenter.vmx}
GUESTS=${VSW_GUESTS:-vstest1 vstest2}
HALT="${MXFS_RIG_HALT:-$REPO/.rig_halt}"
mkdir -p "$DIR" || { echo "RESULT vsw $SUB: ABORT cannot create $DIR"; exit 2; }
now() { date -u +%FT%TZ; }
memavail_mib() { awk '$1 == "MemAvailable:" { printf "%d", $2 / 1024 }' /proc/meminfo; }
running_vmx() { timeout 30 vmrun -T ws list 2>/dev/null | grep -F '.vmx'; }
is_running() { running_vmx | grep -qxF "$1"; }
halted() { [ -e "$HALT" ] || [ -e /var/lib/mxfs/rig_halt ]; }

case $SUB in
idle)
    echo "idle: before $(now): MemAvailable $(memavail_mib) MiB"
    timeout 30 "$REPO/tools/vm_pool.sh" status
    echo "pending $(now)" > "$DIR/gate"
    rm -f "$DIR/done"
    timeout 400 "$REPO/tools/vm_pool.sh" idle > "$DIR/idle.out" 2>&1
    rc=$?
    cat "$DIR/idle.out"
    sed -n 's/^vm_pool: idle: //p' "$DIR/idle.out" | tr ' ' '\n' | grep -v '^$' > "$DIR/idled"
    echo "idle: after $(now): MemAvailable $(memavail_mib) MiB"
    timeout 30 "$REPO/tools/vm_pool.sh" status
    echo "RESULT vsw idle: rc=$rc idled=[$(tr '\n' ' ' < "$DIR/idled")] memavail_mib=$(memavail_mib)"
    exit "$rc" ;;
gate)
    need_gib=${3:?the MemAvailable floor in GiB}
    why=""
    if ! timeout 100 "$REPO/scripts/clyde_preflight.sh"; then why="${why}preflight-failed "; fi
    [ "$(systemctl is-active mxfs-clyde-guard.service 2>/dev/null)" = active ] || why="${why}guard-not-active "
    halted && why="${why}rig-halted "
    nested=$(running_vmx | grep -cxF -e "$ESX1" -e "$ESX2" -e "$VCSA")
    [ "$nested" = 0 ] || why="${why}nested-vm-already-running($nested) "
    have=$(memavail_mib)
    [ "$have" -ge $(( need_gib * 1024 )) ] || why="${why}memavail-${have}MiB-below-$((need_gib * 1024))MiB "
    free -m
    if [ -z "$why" ]; then
        echo "PASS memavail_mib=$have need_mib=$((need_gib * 1024)) $(now)" > "$DIR/gate"
        echo "RESULT vsw gate: PASS memavail_mib=$have need_mib=$((need_gib * 1024))"
        exit 0
    fi
    echo "FAIL $why$(now)" > "$DIR/gate"
    echo "RESULT vsw gate: FAIL (window VOID, no nested guest may start) $why"
    exit 1 ;;
hold)
    bound=${3:?the hold bound in seconds}
    case $(cat "$DIR/gate" 2>/dev/null) in
        PASS*) ;;
        *) echo "RESULT vsw hold: VOID gate=[$(cat "$DIR/gate" 2>/dev/null)] nothing held"; exit 1 ;;
    esac
    t0=$(date +%s)
    echo "HOLD STARTING $(now) bound=${bound}s marker=$DIR/done"
    end=bound
    while [ $(( $(date +%s) - t0 )) -lt "$bound" ]; do
        [ -e "$DIR/done" ] && { end=marker; break; }
        [ "$(systemctl is-active mxfs-clyde-guard.service 2>/dev/null)" = active ] || { end=guard-not-active; break; }
        halted && { end=rig-halted; break; }
        sleep 30
    done
    wall=$(( $(date +%s) - t0 ))
    echo "HOLD ENDED $(now) end=$end wall=${wall}s"
    echo "RESULT vsw hold: end=$end wall=${wall}s bound=${bound}s marker=[$(head -c 200 "$DIR/done" 2>/dev/null)]"
    [ "$end" = marker ] ;;
restore)
    rc=0
    for g in $GUESTS; do
        if getent hosts "$g.vm.localdomain" >/dev/null; then
            timeout 20 "$SSH" "$g.vm.localdomain" 'umount -a -t mxfs; systemctl poweroff' >/dev/null 2>&1
            echo "restore: $g poweroff asked"
        fi
    done
    [ -n "$GUESTS" ] && sleep 30
    for vmx in "$ESX1" "$ESX2"; do
        is_running "$vmx" || { echo "restore: $vmx not running"; continue; }
        timeout 180 vmrun -T ws stop "$vmx" soft
        if is_running "$vmx"; then
            echo "restore: $vmx still running after a soft stop: hard stop (disposable nested host)"
            timeout 60 vmrun -T ws stop "$vmx" hard
        fi
        is_running "$vmx" && { echo "restore: $vmx STILL RUNNING"; rc=1; } || echo "restore: $vmx stopped"
    done
    if is_running "$VCSA"; then
        timeout 360 vmrun -T ws stop "$VCSA" soft
        if is_running "$VCSA"; then
            echo "restore: vCenter STILL RUNNING after a soft stop; not hard-stopped (a state discard is the owner's call)"
            rc=1
        else
            echo "restore: vCenter stopped"
        fi
    else
        echo "restore: vCenter not running"
    fi
    echo "restore: running Workstation VMs: $(running_vmx | tr '\n' ' ')"
    free -m
    nfree=$(timeout 30 "$REPO/tools/vm_pool.sh" free 2>/dev/null | grep -c .)
    echo "RESULT vsw restore: rc=$rc memavail_mib=$(memavail_mib) pool_free=$nfree idled_not_rebooted=[$(tr '\n' ' ' 2>/dev/null < "$DIR/idled")]"
    exit "$rc" ;;
*)
    sed -n '2,45p' "$0"; exit 2 ;;
esac
