#!/bin/bash
# vsw1_kill_lap.sh <D|C> <A|B> <label> — one kill lap of the vSphere shared attachment, as the vsw1 window's READ
# (/mxfs/evidence/lapq_vsw1.queue header) and its amendments (/mxfs/evidence/vsphere/vsw1-READ-amend.txt) run it:
#
#   arm    D = the module defaults (dead_timeout_ms=0: 62 s on the shared attachment), C = dead_timeout_ms=34000,
#          F = dead_timeout_ms=12000 (the candidate: the SCSI attachment's 6-check window)
#   method A = fence=vcenter, kill panic (sysrq-c: the VM stays powered on and silent)
#          B = fence=manual,  kill poweroff (the harness confirms the operator step)
#
# Around tests/vsphere_shared_fence.sh: power the victim (vstest2) on if it is off, `up` with the arm's module
# arguments, read the arm back on both nodes (the harness checks only a requested dead_timeout_ms, so D's 0 is
# checked here), set kernel.panic=0 on the victim (a guest that reboots after sysrq-c could rejoin) and record its
# kdump state, read /proc/stat's cpu line (steal is field 9 counting the 'cpu' label) on both guests before and after,
# run `kill`, then `down` and `chk`.  Every step's output lands in OUT=/mxfs/evidence/vsphere/vsw1-<label>, and the
# last line is 'RESULT vsw1 <label> ...' carrying the harness's kill RESULT fields plus the arm and steal deltas.
#
# Needs: the nested lab up, the guests vstest1 (survivor) and vstest2 (victim) on esxhost1, NODE_REPO (the node-local
# build tree each guest runs, e.g. /root/mxfs-local from scripts/platform_build.sh with PLATFORM_TREE) and
# SHARED_WWID (the multi-writer VMDK's wwid as the guests print it) exported.
#
# Bounds: victim power-on and ssh 240 s; up (format + two mounts) 360 s; kill (KILL_AFTER 6 + the harness's
# RECOVERY_BOUND 140 + the post-recovery probe wait 40 + read-back 120 + its ssh steps) 420 s; down 120 s; chk 300 s.
set -u
ARM=${1:?arm D|C}; METH=${2:?method A|B}; LABEL=${3:?label}
cd "$(dirname "$0")/.." || exit 2
: "${NODE_REPO:?export NODE_REPO, the build tree on the guests}"
: "${SHARED_WWID:?export SHARED_WWID}"
VM1=${VM1:-vstest1}; VM2=${VM2:-vstest2}
# F = the candidate shared window: 6 checks (12 s), the SCSI attachment's; on the shared attachment the lease is then
# the window less one interval (10 s), dlm/disklock.c disklock_auth_lease_update
# R0 / R1 = the defaults with vcenter_fence_reset_only=0 (control: any later boot's tag ends the victim's boot) / 1
# (a later boot counts only after a reset vCenter observed; dlm/v5_mount.c) -- the warm-reboot arm, method W
case $ARM in D) MODARGS="" ; WANT="dead_timeout_ms=0" ;; C) MODARGS="dead_timeout_ms=34000"; WANT="dead_timeout_ms=34000" ;;
             F) MODARGS="dead_timeout_ms=12000"; WANT="dead_timeout_ms=12000" ;;
             R0) MODARGS="vcenter_fence_reset_only=0"; WANT="dead_timeout_ms=0 vcenter_fence_reset_only=0" ;;
             R1) MODARGS="vcenter_fence_reset_only=1"; WANT="dead_timeout_ms=0 vcenter_fence_reset_only=1" ;;
             *) echo "RESULT vsw1 $LABEL ABORT arm"; exit 2 ;; esac
# VSW_EXTRA_MODARGS: module arguments added to every arm's and read back like the arm's own ("k=v k=v").  The
# warm-reboot arm sets tcp_death_grace_ms=40000 (the shipped value at three or more members): at two members the
# survivor declared a kexec'd victim dead ~12 s after the kill (keepalive/user timeout ~5-10 s + the two-node 2000 ms
# grace) and fenced it before its new boot could tag its VM, so neither R0 nor R1 met its READ (lapq_vsw2, every W
# lap INVALID, 2026-11-15).
if [ -n "${VSW_EXTRA_MODARGS:-}" ]; then MODARGS="${MODARGS:+$MODARGS }$VSW_EXTRA_MODARGS"; WANT="$WANT $VSW_EXTRA_MODARGS"; fi
# W = fence=vcenter, kill kexec: a warm reboot (no shutdown, no virtual-hardware reset)
# X = fence=vcenter, kill reboot: a cold reboot (sysrq-b, a firmware reset vCenter records): the positive control
case $METH in A) FENCE=vcenter; HOW=panic ;; B) FENCE=manual; HOW=poweroff ;; W) FENCE=vcenter; HOW=kexec ;;
              X) FENCE=vcenter; HOW=reboot ;;
              *) echo "RESULT vsw1 $LABEL ABORT method"; exit 2 ;; esac
OUT=/mxfs/evidence/vsphere/vsw1-$LABEL
mkdir -p "$OUT" || exit 2
export OUT NODE_REPO SHARED_WWID VM1 VM2
SSH=tools/mxfs_sshpass.sh
g() { local t=$1 n=$2; shift 2; timeout "$t" "$SSH" "$n.vm.localdomain" "$@" 2>&1 | grep -avE '^Warning: Permanently|^Unauthorized access|^If you are not|^$'; }
say() { echo "[$(date -u +%T)] $*" | tee -a "$OUT/driver.txt"; }
say "VSW1 lap $LABEL arm=$ARM method=$METH fence=$FENCE kill=$HOW modargs=[$MODARGS] extra=[${VSW_EXTRA_MODARGS:-}] cut_locknet=${CUT_LOCKNET:-0} node_repo=$NODE_REPO wwid=$SHARED_WWID"

# 1 the victim up
if [ "$(g 15 "$VM2" 'echo alive')" != alive ]; then
    say "victim $VM2 not answering: powering on"
    timeout 60 tools/node_power.sh start "$VM2" > "$OUT/power_on.txt" 2>&1
    up=""; for i in $(seq 1 36); do [ "$(g 10 "$VM2" "test -d $NODE_REPO && echo UP")" = UP ] && { up=1; break; }; sleep 5; done
    [ -n "$up" ] || { say "RESULT vsw1 $LABEL ABORT stage=victim-power-on"; exit 2; }
fi
for n in "$VM1" "$VM2"; do
    say "$n $(g 15 "$n" 'echo uptime_s=$(cut -d. -f1 /proc/uptime) clocksource=$(cat /sys/devices/system/clocksource/clocksource0/current_clocksource) lockups_boot=$(dmesg | grep -ciE "soft lockup|rcu.*detected stall|clocksource.*unstable|hung_task|blocked for more than")')"
done

# 2 up, the arm read back
MXFS_EXTRA_MODARGS="$MODARGS" timeout 360 tests/vsphere_shared_fence.sh up "$FENCE" > "$OUT/up.txt" 2>&1
up_rc=$?
grep -a 'UP fence=\|PARAMS\|FAIL\|refus' "$OUT/up.txt" | sed 's/^/  up: /' | tee -a "$OUT/driver.txt"
[ "$up_rc" = 0 ] && grep -aq '^UP fence=' "$OUT/up.txt" || { say "RESULT vsw1 $LABEL ABORT stage=up rc=$up_rc"; exit 2; }
for n in "$VM1" "$VM2"; do
    for kv in $WANT; do
        k=${kv%%=*}; want=${kv#*=}
        got=$(g 15 "$n" "cat /sys/module/mxfs/parameters/$k 2>/dev/null || echo absent" | tail -1)
        say "$n $k=$got (arm wants $want)"
        [ "$got" = "$want" ] || { say "RESULT vsw1 $LABEL INVALID arm-not-landed $n $k=$got want=$want"; exit 4; }
    done
done

# 3 the victim stays silent after sysrq-c; steal before
# kdump intercepts the panic before kernel.panic does: in lap l1-DA it booted the crash kernel, saved a vmcore and
# rebooted the guest, whose new boot re-tagged its VM, so fence=vcenter certified 'obs=host-booted-again' instead of
# powering the VM off.  So kdump is stopped (the crash kernel unloaded) for the lap, and its state recorded.
say "victim $(g 30 "$VM2" 'sysctl -w kernel.panic=0 >/dev/null; systemctl stop kdump >/dev/null 2>&1; echo panic=$(cat /proc/sys/kernel/panic) kdump=$(systemctl is-active kdump 2>/dev/null) kexec_crash_loaded=$(cat /sys/kernel/kexec_crash_loaded)')"
for n in "$VM1" "$VM2"; do g 15 "$n" 'grep "^cpu " /proc/stat' > "$OUT/steal_${n}_pre.txt"; done

# 4 the kill
timeout 420 tests/vsphere_shared_fence.sh kill "$HOW" > "$OUT/kill.txt" 2>&1
kill_rc=$?
kr=$(grep -a '^RESULT kill' "$OUT/kill.txt" | tail -1)
grep -a 'PASS\|FAIL\|SURVIVOR\|recovery wall\|acknowledged\|request posted\|VERIFY' "$OUT/kill.txt" | sed 's/^/  kill: /' | tee -a "$OUT/driver.txt"
g 15 "$VM1" 'grep "^cpu " /proc/stat' > "$OUT/steal_${VM1}_post.txt"
steal() { awk '{print $9}' "$1" 2>/dev/null | tail -1; }
s0=$(steal "$OUT/steal_${VM1}_pre.txt"); s1=$(steal "$OUT/steal_${VM1}_post.txt")
sd=$([ -n "$s0" ] && [ -n "$s1" ] && echo $((s1 - s0)) || echo unread)

# 5 down, chk
timeout 120 tests/vsphere_shared_fence.sh down > "$OUT/down.txt" 2>&1
timeout 300 tests/vsphere_shared_fence.sh chk > "$OUT/chk.txt" 2>&1
chk=$(grep -ao 'chk_rc=[0-9]*' "$OUT/chk.txt" | tail -1)
# the certificate the survivor took: obs= of its death certificate, and the strict mode's own line
cert=$(grep -ao 'P238-SHARED-FENCE-ENDED .* obs=[a-z-]*' "$OUT/dmesg_survivor.txt" 2>/dev/null | grep -o 'obs=[a-z-]*' | tail -1)
ro=$(grep -ac 'P-VCENTER-RESET-ONLY' "$OUT/dmesg_survivor.txt" 2>/dev/null)
say "RESULT vsw1 $LABEL arm=$ARM method=$METH kill_rc=$kill_rc ${kr#RESULT } survivor_steal_ticks=$sd ${chk:-chk_rc=unread} cert_${cert:-obs=none} reset_only_lines=${ro:-0} evidence=$OUT"
