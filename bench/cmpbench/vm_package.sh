#!/bin/bash
# Install a MeshXFS package on lab VMs the way a user upgrades: apt installs
# the .deb, DKMS builds the module for the running kernel, nothing is loaded.
# Then both the package and the module on disk must report the version.  The
# VMs are powered up for it and down again after.
#
# A bench guest set up by harness/node/kaslr.sh loads mxfs from its initramfs
# at boot (the modules-first hook), so that image must carry the module just
# installed.  Neither apt nor DKMS rebuilds it: after a 0.90.138 install a node
# whose power was cut booted the 0.90.135 module the image had held since the
# guest's KASLR setup, and its rejoin was refused for the version
# (integrity integ-powercut, 2026-11-04, rejoin.test12.kmsg).  So on a guest
# with the hook the image is rebuilt and its mxfs must be the installed file,
# byte for byte; a guest without the hook keeps mxfs out of its initramfs and
# is left alone.
#
#   bench/cmpbench/vm_package.sh <package.deb> <version> <vm>...
#
# VM_PACKAGE_UP=1: the VMs are already up and stay up (a row that holds them running,
# harness/row.sh CMPBENCH_PLATFORM=rig): no power up before, no power down after.
#
# The package is installed with --reinstall.  A plain apt-get install of a .deb
# whose version the guest already has does nothing ('mxfs is already the newest
# version'): DKMS rebuilds nothing, the version checks below still pass, and
# the guest keeps its previous build of that version (2026-11-05, apt.test11 of
# vm_package/20261105T051954Z, an install that took 2 s).  So the verdict also
# requires the module on disk to be newer than the install's start (MODNEW).
#
# Exit 0 iff every VM reports <version> for both, its module was written by
# this install, and its initramfs either carries the installed mxfs or has no
# bench hook.  Each VM's output is under $CMPBENCH_RESULTS/vm_package/<stamp>/.
#
# Bounds (measured 2026-10-29 on test3..test8, 0.90.132 -> 0.90.134): boot to
# ssh 48 s for six at once; the install 254-503 s (twice that on a VM with a
# second kernel, which DKMS builds for too).  APT_S is twice the longest.  The
# initramfs rebuild and its check took 17.7 s on test12 (7.3 s update-initramfs,
# 10.4 s unpacking and comparing; 2026-11-04, 0.90.138): INITRD_S is twice it.

set -u
CB="$(cd "$(dirname "$(readlink -f "$0")")" && pwd)"
REPO="$(cd "$CB/../.." && pwd)"
DEB="${1:?usage: vm_package.sh <package.deb> <version> <vm>...}"; VER="${2:?version}"; shift 2
[ "$#" -gt 0 ] || { echo "vm_package: no VMs named"; exit 2; }
[ -f "$DEB" ] || { echo "vm_package: no package $DEB"; exit 2; }
SSH="$REPO/tools/mxfs_sshpass.sh"
. "$REPO/harness/state.sh"
OUT="${CMPBENCH_RESULTS:-$BENCH_STATE/results}/vm_package/$(date -u +%Y%m%dT%H%M%SZ)"
mkdir -p "$OUT" || exit 1
APT_S=1010
INITRD_S=36
SUM=$(sha256sum "$DEB" | cut -d' ' -f1)
# run on the guest: rebuild the initramfs when the bench hook is there, and
# check its mxfs is the installed module.  Prints one INITRD= line.
INITRD_CMD='h=/etc/initramfs-tools/hooks/cmpbench_modules_first
[ -e "$h" ] || { echo INITRD=none; exit 0; }
k=$(uname -r)
m=$(modinfo -n mxfs) || { echo "INITRD=FAIL no installed mxfs module"; exit 0; }
update-initramfs -u -k "$k" > /tmp/vm_package_initrd.log 2>&1 ||
    { echo "INITRD=FAIL update-initramfs: $(tail -1 /tmp/vm_package_initrd.log)"; exit 0; }
d=$(mktemp -d) || { echo "INITRD=FAIL mktemp"; exit 0; }
unmkinitramfs /boot/initrd.img-"$k" "$d" > /dev/null 2>&1
f=$(find "$d" -path "*/updates/dkms/mxfs.ko*" | head -1)
if [ -n "$f" ] && cmp -s "$f" "$m"; then echo INITRD=ok
else echo "INITRD=FAIL the rebuilt initramfs does not carry the installed $m"; fi
rm -rf -- "$d"'

if [ "${VM_PACKAGE_UP:-0}" != 1 ]; then
    "$REPO/scripts/lab_power.sh" up "$@" > "$OUT/power_up.log" 2>&1 || { echo "vm_package: power up failed: $(tail -3 "$OUT/power_up.log")"; exit 1; }
fi
one() {  # <vm>: copy, check, install, check
    local n=$1 t0
    timeout 60 "$SSH" "$n" SCP "$DEB" /root/cmpbench_mxfs.deb < /dev/null > /dev/null 2>&1 || { echo "COPY_FAIL"; return 1; }
    timeout 30 "$SSH" "$n" "sha256sum /root/cmpbench_mxfs.deb" < /dev/null 2>&1 | grep -q "^$SUM " || { echo "SHA_MISMATCH"; return 1; }
    t0=$SECONDS
    # the headers in their own call, so --reinstall does not fetch them again
    timeout "$APT_S" "$SSH" "$n" 'export DEBIAN_FRONTEND=noninteractive; date +%s > /root/cmpbench_mxfs.t0 && apt-get install -y linux-headers-$(uname -r) && apt-get install --reinstall -y /root/cmpbench_mxfs.deb' < /dev/null > "$OUT/apt.$n" 2>&1
    echo "APT_RC=$? wall=$((SECONDS - t0))s"
    timeout 30 "$SSH" "$n" "echo PKG=\$(dpkg-query -W -f='\${Version}' mxfs) MOD=\$(modinfo -F version mxfs)" < /dev/null 2>&1 | grep -a '^PKG='
    # the package's postinst rebuilds the module through DKMS, so the file on
    # disk is newer than the install's start, or this install did not put it there
    timeout 30 "$SSH" "$n" 'm=$(modinfo -n mxfs) && t=$(cat /root/cmpbench_mxfs.t0) && [ "$(stat -c %Y "$m")" -ge "$t" ] && echo MODNEW=yes || echo MODNEW=no' < /dev/null 2>&1 | grep -a '^MODNEW='
    timeout "$INITRD_S" "$SSH" "$n" "$INITRD_CMD" < /dev/null 2>&1 | grep -a '^INITRD=' || echo "INITRD=FAIL no answer within ${INITRD_S}s"
}
pids=()
for n in "$@"; do ( one "$n" > "$OUT/$n" 2>&1 ) & pids+=($!); done
for p in "${pids[@]}"; do wait "$p"; done
[ "${VM_PACKAGE_UP:-0}" = 1 ] || "$REPO/scripts/lab_power.sh" down "$@" > "$OUT/power_down.log" 2>&1

rc=0
for n in "$@"; do
    line="$(tr '\n' ' ' < "$OUT/$n")"
    if grep -q "^PKG=$VER MOD=$VER\$" "$OUT/$n" && grep -q '^MODNEW=yes$' "$OUT/$n" &&
       grep -q -E '^INITRD=(ok|none)$' "$OUT/$n"; then
        echo "  $n: ok ($line)"
    else
        echo "  $n: FAILED ($line)"; rc=1
    fi
done
echo "vm_package: $VER on $*: $([ $rc = 0 ] && echo ok || echo FAILED)"
exit $rc
