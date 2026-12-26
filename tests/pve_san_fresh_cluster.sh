#!/bin/bash
# tests/pve_san_fresh_cluster.sh <label> <setup-log> — the Proxmox VE 9 SAN
# cluster (role pvesan: pve9-5/6/7, taken from the pool) started over for one lap: every host powered off and on
# (a new boot), the module it already has installed loaded fresh and checked to
# be the build <setup-log> installed, the LU's registrations cleared, the
# volume formatted and mounted on all three at once.
#
# WHY.  A path_fabric row whose forcing takes the whole cluster down leaves no
# host able to mount again on the same boot.  Each withdrawn mount keeps its PR
# key registered as the fence target, and a remount on the same boot derives
# the same key and is refused as a same-boot dirty remount
# (P302-PR-KEY-RETAINED-ON-REFUSAL, P-BOOT-KEY-UNCLASSIFIED: a same-boot
# predecessor cannot be preempted by its successor).  lapq_pvb6 relogged in
# and joined after every row, so after its lap 4 took all three hosts down
# every join failed and laps 6-26 measured nothing.  A new boot gives every
# host a new boot identity and a module with no state; the format gives the
# volume a new identity, so every key is new; and scripts/pve_mxfs_san_disk.sh
# up clears the registrations the dead incarnations left before it formats, so
# no key that nothing on the new volume explains is left on the LU.
#
# It never builds.  The module is the one the batch's setup installed
# (scripts/pve_suite_on_kernel.sh, whose tree install runs `make install`, so
# a power-cycled host loads it again); <setup-log> is that step's log, and its
# per-host srcversion lines must agree.  A host that loads anything else is
# refused, not measured, so every lap of a batch runs one build however the
# tree changes while the batch waits or runs.
#
# Bounds: lab_power.sh down 150 s (lapq_pvb6 line 27's; measured 18 s), up
# 240 s (the VMs answer ssh ~20 s after a start, scripts/pve_suite_on_kernel.sh),
# the module check 30 s per host, `up` 400 s (as scripts/pve_suite_on_kernel.sh
# runs it; measured 18 s) = 880 s.
#
# MOUNT PARAMS.  A parameter the mount reads once (dl_hb_beat_thread decides the
# beat thread when the heartbeat starts) cannot be set by a row's own
# tests/fleet_set_params.sh, which runs after this script has mounted.
# MXFS_MOUNT_PARAMS="name=val ..." writes each one on every host after the fresh
# module load and before the mount, reads each back (a mismatch is a FAIL), and,
# when it asks for dl_hb_beat_thread=1, requires each host's kernel log after the
# mount to show P-HB-BEAT-THREAD and no P-HB-BEAT-THREAD-REFUSED/-FAILED/-NOMEM (the
# arm's witness: the line prints once at mount, before any row's window opens).
# The power cycle puts every parameter back to its default, so a row without it
# runs the defaults.  Adds 20 s per host to the bound when given.
#
# Usage:  tests/pve_san_fresh_cluster.sh pvb7 /mxfs/evidence/pve_suite_on_kernel_pvb7.log
# Env:    KERNEL  the kernel every host must run (default 6.17.2-1-pve)
#         MXFS_MOUNT_PARAMS  integer module parameters set before the mount (above)
# Output: the last line is FRESH_OK label=<label> srcversion=<s>, or FAIL: <why>;
#         /mxfs/evidence/pve_san_fresh_cluster_<label>.log keeps every step.
set -u
LABEL=${1:?usage: $0 <label> <setup-log>}
SETUP=${2:?usage: $0 <label> <setup-log>}
K=${KERNEL:-6.17.2-1-pve}
REPO=$(cd "$(dirname "$0")/.." && pwd)
cd "$REPO" || exit 1
. tests/lib/runlock.sh
# the three hosts: the pool's, from the lap queue's '#@pool 3 pvesan' (tests/lib/pvesan_hosts.sh)
. tests/lib/pvesan_hosts.sh
pvesan_hosts pve_san_fresh_cluster || exit 2
HOSTRE=$(sed 's/\./\\./g; s/ /|/g' <<<"$HOSTS")
SAN_DEV=/dev/disk/by-id/dm-uuid-mpath-23335366365663866
L=/mxfs/evidence/pve_san_fresh_cluster_$LABEL.log
SSH=tools/mxfs_sshpass.sh

say() { echo "$(date -u +%FT%TZ) $*" | tee -a "$L"; }
fail() { say "FAIL: $*"; exit 1; }
on() { timeout "$2" "$SSH" "$1" "$3" < /dev/null 2>&1 | grep -av -E 'Warning: Permanently|Unauthorized access|authorized user'; }

# the build: every host line of the setup's last run names one srcversion
[ -r "$SETUP" ] || fail "no setup log $SETUP"
WANT=$(grep -a -E "^[^ ]+ ($HOSTRE) kernel=$K version=[^ ]+ srcversion=[0-9A-F]+ " "$SETUP" \
    | tail -3 | grep -o -E 'srcversion=[0-9A-F]+' | sort -u)
[ "$(printf '%s\n' "$WANT" | grep -c .)" = 1 ] \
    || fail "the setup log $SETUP does not name one srcversion for the three hosts on $K: [${WANT//$'\n'/ }]"
WANT=${WANT#srcversion=}

say "=== pve_san_fresh_cluster label=$LABEL kernel=$K srcversion=$WANT ==="
runlock_take "$RUNLOCK" shared "pve_san_fresh_cluster $LABEL" 0 \
    || fail "the rig's run lock is held exclusively: $(runlock_holder "$RUNLOCK")"
scripts/clyde_preflight.sh >> "$L" 2>&1 || { say "FAIL: the host-safety preflight failed (scripts/clyde_preflight.sh; the lines above)"; exit 3; }
vmhold_take "pve_san_fresh_cluster $LABEL" $VMS || fail "could not hold [$VMS] in the VM pool"

s=$SECONDS
timeout 150 scripts/lab_power.sh down $VMS >> "$L" 2>&1
rc=$?; say "DOWN_RC=$rc wall=$((SECONDS - s))s"
[ "$rc" = 0 ] || fail "lab_power.sh down $VMS"
s=$SECONDS
timeout 240 scripts/lab_power.sh up $VMS >> "$L" 2>&1
rc=$?; say "UP_RC=$rc wall=$((SECONDS - s))s"
[ "$rc" = 0 ] || fail "lab_power.sh up $VMS"

for h in $HOSTS; do
    r=$(on "$h" 30 "modprobe mxfs; echo kernel=\$(uname -r) srcversion=\$(cat /sys/module/mxfs/srcversion 2>/dev/null) mounted=\$(grep -c ' /mnt/mxfssan mxfs ' /proc/mounts) boot=\$(cat /proc/sys/kernel/random/boot_id)" | tail -1)
    say "$h $r"
    case "$r" in
        *"kernel=$K srcversion=$WANT mounted=0 "*) ;;
        *) fail "$h is not freshly booted on $K with srcversion $WANT and nothing mounted" ;;
    esac
done

MP=${MXFS_MOUNT_PARAMS:-}
case $MP in *[!A-Za-z0-9_=\ ]*) fail "MXFS_MOUNT_PARAMS=[$MP]: name=value pairs with integer values" ;; esac
if [ -n "$MP" ]; then
    set_cmd=""; want=""
    for kv in $MP; do
        k=${kv%%=*}; v=${kv#*=}
        [ "$k" != "$kv" ] && [ -n "$v" ] || fail "MXFS_MOUNT_PARAMS: [$kv] is not name=value"
        set_cmd="$set_cmd echo $v > /sys/module/mxfs/parameters/$k;"
        want="$want $k=$v"
    done
    for h in $HOSTS; do
        r=$(on "$h" 20 "$set_cmd echo PARAMS\$(for kv in $MP; do k=\${kv%%=*}; echo -n \" \$k=\$(cat /sys/module/mxfs/parameters/\$k)\"; done)" | tail -1)
        say "$h mount params: $r"
        [ "$r" = "PARAMS$want" ] || fail "$h: the mount params read back [$r], not [PARAMS$want]"
    done
fi

s=$SECONDS
PVE_PAIR="$HOSTS" SAN_DEV=$SAN_DEV timeout 400 scripts/pve_mxfs_san_disk.sh up >> "$L" 2>&1
rc=$?; say "SAN_UP_RC=$rc wall=$((SECONDS - s))s"
[ "$rc" = 0 ] || fail "scripts/pve_mxfs_san_disk.sh up (the lines above in $L)"
for h in $HOSTS; do
    r=$(on "$h" 20 "echo srcversion=\$(cat /sys/module/mxfs/srcversion) mounted=\$(grep -c ' /mnt/mxfssan mxfs ' /proc/mounts)" | tail -1)
    say "$h $r"
    [ "$r" = "srcversion=$WANT mounted=1" ] || fail "$h is not mounted on srcversion $WANT after up"
    case " $MP " in *" dl_hb_beat_thread=1 "*)
        r=$(on "$h" 20 "echo BEAT_THREAD_WITNESS lines=\$(dmesg | grep -ac 'P-HB-BEAT-THREAD node') refused=\$(dmesg | grep -ac 'P-HB-BEAT-THREAD-REFUSED\|P-HB-BEAT-THREAD-FAILED\|P-HB-BEAT-THREAD-NOMEM')" | tail -1)
        say "$h $r"
        case "$r" in
            "BEAT_THREAD_WITNESS lines="[1-9]*" refused=0") ;;
            *) fail "$h: dl_hb_beat_thread=1 was asked for, but the mount's log shows [$r]" ;;
        esac ;;
    esac
done
say "FRESH_OK label=$LABEL srcversion=$WANT"
