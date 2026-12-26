#!/bin/bash
#
# pve_suite_on_kernel.sh <kernel> <label> — the Proxmox VE 9 SAN suite on the
# nested hosts pve9-5/6/7, booted into one claimed kernel, with this tree's
# module: what tools/release_status.py needs for each "Proxmox VE 9 hosts on a
# multipath SAN, kernel <k>" row, one run per kernel.
#
#   1. hold the three VMs in the VM pool for the whole run and start the ones
#      that are off
#   2. on every host not already running <kernel>: install it (with its
#      headers, which DKMS and the tree build need), pin it with
#      proxmox-boot-tool and reboot into it
#   3. every MXFS mount on every host recorded and unmounted (one an earlier run
#      or the boot left), then scripts/pve_tree_install.sh (the tree built and
#      loaded on every host)
#   4. scripts/pve_mxfs_san_disk.sh join (mount the existing LUN), or `up`
#      (format it, then mount it) with FORMAT=1
#   5. scripts/pve_full_suite.sh <label>, whose last line is SUITE: PASS|FAIL
#
# Usage: scripts/pve_suite_on_kernel.sh 7.0.14-24-pve v130k70
#        scripts/pve_suite_on_kernel.sh 6.17.2-1-pve v130k617
# Env:   SHUTDOWN=1  power the three VMs off at the end (default 1; 0 leaves
#                    them up for a second kernel's run)
#        SUITE=0     steps 1-4 only: the hosts are left on <kernel>, running
#                    the tree's module and mounted, for a caller that runs its
#                    own rows on them (a lap queue holding the VMs itself); no
#                    suite is run and SHUTDOWN does not apply
#        FORMAT=1    step 4 formats the SAN volume (`up`) instead of joining
#                    it.  Needed when the tree's module speaks a newer cluster
#                    protocol generation than the volume was formatted with:
#                    the mount is then refused by the C7 gate ("fsconfig()
#                    failed: Protocol not supported"; lapq_pvb2, a 0.90.134
#                    volume under 0.90.138's generation 23).  Nothing the suite
#                    needs is lost: the source VM 9000 lives on each host's own
#                    storage (scripts/pve_guest_src.sh), never on this volume.
#
# Bounds, measured on the 0.90.129 runs: the VMs answer ssh ~20 s after a
# start and a reboot takes ~60 s (bound 240 s each); the kernel install is an
# apt download of ~150 MB (bound 600 s); the tree install measured under 7 min
# per host (its own BUILD_BUDGET, 960 s here as then); join 400 s as then.  The
# suite enforces its own per-step budgets and is not wrapped.
#
# Output: /mxfs/evidence/pve_suite_on_kernel_<label>.log (this script's steps)
# and /mxfs/evidence/pve_full_suite_<label>.out (the suite).  Exit status is
# the suite's.

set -u
K=${1:?usage: $0 <kernel> <label>}
LABEL=${2:?usage: $0 <kernel> <label>}
SHUTDOWN=${SHUTDOWN:-1}
REPO=$(cd "$(dirname "$0")/.." && pwd)
cd "$REPO" || exit 1
. tests/lib/runlock.sh
# the three hosts: the pool's VMs, from the lap queue's '#@pool 3 pvesan', with each one's address
# (tests/lib/pvesan_hosts.sh)
. tests/lib/pvesan_hosts.sh
pvesan_hosts pve_suite_on_kernel || exit 2
SAN_DEV=/dev/disk/by-id/dm-uuid-mpath-23335366365663866
VIRSH="sudo virsh -c qemu:///system"
L=/mxfs/evidence/pve_suite_on_kernel_$LABEL.log
SSH=tools/mxfs_sshpass.sh

say() { echo "$(date -u +%FT%TZ) $*" | tee -a "$L"; }
on() { timeout "$2" "$SSH" "$1" "$3" < /dev/null 2>&1 | grep -av -E 'Warning: Permanently|Unauthorized access|authorized user'; }
krel() {	# <host>: the host's running kernel release, or nothing (an ssh error
	# line is not an answer: `on` carries ssh's own stderr)
    on "$1" 8 'uname -r' | grep -E '^[0-9]+\.[0-9]+\.[0-9]+-' | tail -1
}
wait_ssh() {	# <host> <bound-s> [<kernel>] -> 0 once it answers (on <kernel>)
    local s=$SECONDS r
    while [ $((SECONDS - s)) -lt "$2" ]; do
        r=$(krel "$1")
        if [ -n "$r" ] && { [ -z "${3:-}" ] || [ "$r" = "$3" ]; }; then return 0; fi
        sleep 5
    done
    return 1
}

: > "$L"
# The rig's run lock, taken shared as a group run takes it: a whole-rig run.sh
# then waits for this suite, and this suite does not start under one.  It used
# to take nothing, and its SCST target changes landed beside running boards.
runlock_take "$RUNLOCK" shared "pve_suite_on_kernel $LABEL" 0 \
    || { say "FAIL: the rig's run lock is held exclusively: $(runlock_holder "$RUNLOCK")"; exit 1; }
scripts/clyde_preflight.sh >> "$L" 2>&1 || { say "FAIL: the host-safety preflight failed (scripts/clyde_preflight.sh; the lines above)"; exit 3; }
vmhold_take "pve_suite_on_kernel $LABEL" $VMS || { say "FAIL: could not hold [$VMS] in the VM pool"; exit 1; }
say "=== pve_suite_on_kernel kernel=$K label=$LABEL tree=$(cat VERSION) ==="
for v in $VMS; do
    [ "$($VIRSH domstate "$v" 2>/dev/null)" = running ] || $VIRSH start "$v" >> "$L" 2>&1
done
for h in $HOSTS; do
    wait_ssh "$h" 240 || { say "FAIL: $h does not answer ssh within 240 s of its start"; exit 1; }
done
for h in $HOSTS; do
    cur=$(krel "$h")
    if [ "$cur" = "$K" ]; then say "$h already runs $K"; continue; fi
    say "$h runs $cur: installing, pinning and booting $K"
    on "$h" 600 "DEBIAN_FRONTEND=noninteractive apt-get install -y proxmox-kernel-$K-signed proxmox-headers-$K > /root/pve_kernel_$K.log 2>&1; echo APT_RC=\$?; proxmox-boot-tool kernel pin $K 2>&1 | tail -2; echo PIN_RC=\${PIPESTATUS[0]}" | tee -a "$L"
    on "$h" 10 'systemctl reboot' > /dev/null
    sleep 10
    wait_ssh "$h" 240 "$K" || { say "FAIL: $h is not up on $K within 240 s of its reboot"; exit 1; }
    say "$h up on $K"
done
# The rows' harness (tests/mpath/lib.sh) writes each node's load output and the copy of its kernel log into
# /mxfs/evidence FROM the node: the rig nodes mount the store there at prep (tools/node_evidence_mount.sh, called
# by tests/setup/prep_node.sh), and these hosts were never given it.  Since the evidence store moved out of the
# tree, every path_fabric row on them failed at stage=load with 'no ops.log after 20s' and no kernel log copied
# (lapq_pvb8, lapq_pvb9: the load's redirect into /mxfs/evidence/board_*/load_<host>/run.out failed on the host,
# so pathload.py never started).  The mount goes into the host's fstab as an automount, so it survives the
# fresh-cluster lines' power cycles; EVIDENCE_OK means the host wrote to the store.  Bound: the tool's own three
# 30 s steps plus the ssh.
# They do not mount /src either (lapq_pvd1, 2026-11-10: '/src/mxfs/tools/node_evidence_mount.sh: No such file or
# directory'), and the rows run their load as python3 /src/mxfs/tests/mpath/pathload.py on the host.  So /src goes
# first, the same way node_evidence_mount.sh mounts the store: an fstab automount (it survives the power cycles),
# from 192.168.120.1, the rig host's address on the lab subnet (/src is exported to 192.168.120.0/24).  SRC_OK means
# the host can read this tree's harness.
SRCOPTS="rw,vers=4.1,hard,timeo=600,retrans=2,tcp,_netdev,nofail,x-systemd.automount,x-systemd.mount-timeout=30"
for h in $HOSTS; do
    r=$(on "$h" 100 "mkdir -p /src; grep -qE '^[^#]*[[:space:]]/src[[:space:]]' /etc/fstab || { echo '192.168.120.1:/src /src nfs $SRCOPTS 0 0' >> /etc/fstab && systemctl daemon-reload; }; timeout 30 systemctl start src.automount; timeout 30 test -r /src/mxfs/tests/mpath/pathload.py && echo SRC_OK || echo SRC_FAIL \$(findmnt -n -o SOURCE,FSTYPE /src)" | tail -1)
    say "$h ${r:-no answer}"
    grep -q '^SRC_OK' <<<"$r" || { say "FAIL: $h cannot read this tree at /src (the line above)"; exit 1; }
done
for h in $HOSTS; do
    r=$(on "$h" 100 "/src/mxfs/tools/node_evidence_mount.sh 2>&1 | tail -1")
    say "$h ${r:-no answer}"
    grep -q '^EVIDENCE_OK' <<<"$r" || { say "FAIL: $h cannot write the evidence store at /mxfs/evidence (the line above)"; exit 1; }
done
# The SAN LUN's SCST target is runtime-only and is gone after the target is
# reset (0.90.130: pve-caw-02 was missing, the hosts booted with no session and
# every mount failed "Can't lookup blockdev"); setup reuses the image and the
# same names, so the WWID the suite names comes back.  Idempotent.
s=$SECONDS
# The target is reconfigured under the LUN pool's SCST lock, as every pool
# reconfiguration is (tools/lun_pool.sh): an injector cutting a path for a board
# must not land in the middle of it.  Bound 90 s: the longest a fault injector
# holds it shared, as lun_pool.sh's own waits.
. tools/mxfs_lab.sh
SCSTLOCK="$(lab_need paths pool)/.scst.lock"
IMG=/home/steve/disks/pve/pvecaw02.img SIZE=30G DEV=pvecaw02 TGT=iqn.2026-05.local.mxfs:pve-caw-02 \
    PORTALS="192.168.121.1 192.168.123.1" PVE_PAIR="$HOSTS" \
    flock -w 90 "$SCSTLOCK" timeout 900 scripts/pve_caw_lun.sh setup >> "$L" 2>&1
rc=$?; say "LUN_RC=$rc wall=$((SECONDS - s))s"
grep -q "PVE_CAW_LUN_OK .* dev=$SAN_DEV" "$L" || { say "FAIL: the SAN LUN is not $SAN_DEV on every host"; exit 1; }
# A host can reach the install with MXFS mounted: SUITE=0 leaves the hosts mounted by
# design, and lapq_pvb8 (2026-11-09 23:03Z) found all three mounted after a power-up
# nothing else had used.  scripts/pve_tree_install.sh then refused every host
# (STILL_MOUNTED: it may not unload the module under a mount), and every row after it
# measured nothing.  Each mount is recorded with what could have made it (an fstab line,
# a systemd mount unit), then unmounted, bounded at 120 s.  One that does not unmount
# is a defect to report, never forced.
s=$SECONDS
for h in $HOSTS; do
    r=$(on "$h" 400 "grep ' mxfs ' /proc/mounts | sed 's/^/PREMOUNT /'
        grep -n mxfs /etc/fstab 2>/dev/null | sed 's/^/FSTAB /'
        systemctl list-units --all --type=mount --no-legend 2>/dev/null | grep -i mxfs | sed 's/^/UNIT /'
        for m in \$(awk '\$3 == \"mxfs\" {print \$2}' /proc/mounts); do timeout 120 umount \"\$m\"; echo \"UMOUNT \$m rc=\$?\"; done
        echo REMAINING=\$(grep -c ' mxfs ' /proc/mounts)")
    printf '%s\n' "$r" | sed "s/^/$(date -u +%FT%TZ) $h: /" | tee -a "$L"
    grep -q '^REMAINING=0$' <<<"$r" || { say "FAIL: $h still has an MXFS mount after its unmount (the lines above)"; exit 1; }
done
say "UNMOUNT_OK wall=$((SECONDS - s))s"
s=$SECONDS
timeout 960 env PVE_HOSTS="$HOSTS" scripts/pve_tree_install.sh >> "$L" 2>&1
rc=$?; say "TREE_RC=$rc wall=$((SECONDS - s))s"
[ "$rc" = 0 ] || exit 1
s=$SECONDS
SANOP=join
[ "${FORMAT:-0}" = 1 ] && SANOP=up
PVE_PAIR="$HOSTS" SAN_DEV=$SAN_DEV timeout 400 scripts/pve_mxfs_san_disk.sh $SANOP >> "$L" 2>&1
rc=$?; say "JOIN_RC=$rc op=$SANOP wall=$((SECONDS - s))s"
[ "$rc" = 0 ] || exit 1
if [ "${SUITE:-1}" = 0 ]; then
    for h in $HOSTS; do
        say "$h $(on "$h" 20 'echo kernel=$(uname -r) version=$(cat /sys/module/mxfs/version) srcversion=$(cat /sys/module/mxfs/srcversion) mounted=$(grep -c " /mnt/mxfssan mxfs " /proc/mounts)' | tail -1)"
    done
    say "SETUP_DONE kernel=$K label=$LABEL (SUITE=0: no suite run, the VMs left up)"
    exit 0
fi
scripts/pve_full_suite.sh "$LABEL" > "/mxfs/evidence/pve_full_suite_$LABEL.out" 2>&1
src=$?
say "SUITE_RC=$src $(grep -a '^SUITE: ' "/mxfs/evidence/pve_full_suite_$LABEL.out" | tail -1)"
if [ "$SHUTDOWN" = 1 ]; then
    for h in $HOSTS; do on "$h" 10 'shutdown -P now' > /dev/null; done
    say "VMs shut down"
fi
exit "$src"
